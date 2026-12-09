#include "display.h"
#include "recorder.h"
#include "screen_font.h"
#include "driver/gpio.h"
#include "driver/spi_master.h"
#include "esp_attr.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

enum { SIZE = 200, POWER = 6, BUSY = 8, RESET = 9, DC = 10, CS = 11 };
enum { COVER_VISIBLE_HEIGHT = 120, COVER_TOP = 22 };
enum { MAX_PARTIALS = 30, BATTERY_CELLS = 4, BATTERY_CELL_WIDTH = 5, BATTERY_WIDTH = BATTERY_CELLS * BATTERY_CELL_WIDTH };
typedef struct { Screen screen; unsigned value, marks; } Update;
typedef struct { uint32_t started; uint64_t total, used; } RecordingInfo;
static const char *TAG = "epaper";
static spi_device_handle_t spi;
static TaskHandle_t worker;
static portMUX_TYPE state_lock = portMUX_INITIALIZER_UNLOCKED;
static Update latest;
static RecordingInfo recording_info;
static bool syncing_card;
static int battery_fill = -1;
static bool usb_power;
static bool saving_power, refresh_pending;
static SemaphoreHandle_t off_done, refresh_lock;
static DMA_ATTR uint8_t frame[SIZE * SIZE / 8];
static DMA_ATTR uint8_t previous_frame[sizeof(frame)];
static const char cover_namespace[] = "epaper";
static const char cover_key[] = "cover_v1";
static SemaphoreHandle_t cover_lock;
static bool cover_supported;
static atomic_bool cover_installed;
static unsigned cover_revision;
static uint8_t standby_cover[STANDBY_COVER_BYTES];

// 1.54-inch V2 panel waveform from the Waveshare ESP-IDF 09_LVGL_V8_Test example.
static const uint8_t full_lut[159] = {
    [0] = 0x80, 0x48, 0x40, [12] = 0x40, 0x48, 0x80,
    [24] = 0x80, 0x48, 0x40, [36] = 0x40, 0x48, 0x80,
    [60] = 0x0a, [67] = 8, 1, 0, 8, 1, 0, 2, [74] = 0x0a,
    [144] = 0x22, 0x22, 0x22, 0x22, 0x22, 0x22,
    [153] = 0x22, 0x17, 0x41, 0, 0x32, 0x20,
};

static const uint8_t partial_lut[159] = {
    [1] = 0x40, [12] = 0x80, 0x80, [24] = 0x40, 0x40, [37] = 0x80,
    [60] = 0x0f, [67] = 1, 1,
    [144] = 0x22, 0x22, 0x22, 0x22, 0x22, 0x22,
    [153] = 0x02, 0x17, 0x41, 0xb0, 0x32, 0x28,
};

static esp_err_t send(bool data, const uint8_t *bytes, size_t length)
{
    gpio_set_level(DC, data);
    spi_transaction_t transaction = {.length = length * 8};
    if (length <= sizeof(transaction.tx_data)) {
        transaction.flags = SPI_TRANS_USE_TXDATA;
        memcpy(transaction.tx_data, bytes, length);
    } else {
        transaction.tx_buffer = bytes;
    }
    return spi_device_polling_transmit(spi, &transaction);
}

static esp_err_t command(uint8_t cmd, const uint8_t *bytes, size_t length)
{
    esp_err_t status = send(false, &cmd, 1);
    return status == ESP_OK && length ? send(true, bytes, length) : status;
}

static bool ready(void)
{
    TickType_t due = xTaskGetTickCount() + pdMS_TO_TICKS(4000);
    while (gpio_get_level(BUSY)) {
        if ((int32_t)(due - xTaskGetTickCount()) <= 0) return false;
        vTaskDelay(pdMS_TO_TICKS(10));
    }
    return true;
}

#define CMD(byte, ...) (command(byte, (const uint8_t[]){__VA_ARGS__}, sizeof((const uint8_t[]){__VA_ARGS__})) == ESP_OK)
static bool activate(uint8_t control)
{
    if (!CMD(0x22, control) || !CMD(0x20)) return false;
    vTaskDelay(pdMS_TO_TICKS(20));
    return ready();
}

static bool write_plane(uint8_t plane, const uint8_t *image)
{
    return CMD(0x4e, 0) && CMD(0x4f, 199, 0) && command(plane, image, sizeof(frame)) == ESP_OK;
}

static bool refresh(bool partial)
{
    const uint8_t *lut = partial ? partial_lut : full_lut;
    gpio_set_level(POWER, 0);
    gpio_set_level(RESET, 1);
    vTaskDelay(pdMS_TO_TICKS(50));
    gpio_set_level(RESET, 0);
    vTaskDelay(pdMS_TO_TICKS(20));
    gpio_set_level(RESET, 1);
    vTaskDelay(pdMS_TO_TICKS(50));
    bool ok = ready() && CMD(0x12) && ready()
        && CMD(0x01, 199, 0, 1) && CMD(0x11, 1)
        && CMD(0x44, 0, 24) && CMD(0x45, 199, 0, 0, 0)
        && CMD(0x3c, partial ? 0x80 : 1) && CMD(0x18, 0x80) && activate(0xb1)
        && command(0x32, lut, 153) == ESP_OK && ready()
        && CMD(0x3f, lut[153]) && CMD(0x03, lut[154])
        && CMD(0x04, lut[155], lut[156], lut[157]) && CMD(0x2c, lut[158]);
    if (partial && ok) {
        ok = CMD(0x37, 0, 0, 0, 0, 0, 0x40, 0, 0, 0, 0) && activate(0xc0);
    }
    // The controller RAM loses its baseline when the panel is powered off.
    ok = ok && write_plane(0x26, partial ? previous_frame : frame) && write_plane(0x24, frame)
        && activate(partial ? 0xcf : 0xc7) && CMD(0x10, 1);
    gpio_set_level(RESET, 0);
    gpio_set_level(DC, 0);
    gpio_set_level(POWER, 1);
    return ok;
}
#undef CMD

static void pixel(unsigned x, unsigned y)
{
    if (x >= SIZE || y >= SIZE) return;
    // PCB 横向像素坐标顺时针转 90°，对应 USB-C 在右的竖握方向。
    unsigned column = SIZE - 1 - y;
    frame[x * (SIZE / 8) + column / 8] &= ~(0x80U >> (column % 8));
}

static void label_at(const char16_t *text, unsigned x, unsigned y, unsigned scale)
{
    for (; *text; ++text, x += 16 * scale) {
        for (unsigned i = 0; i < sizeof(screen_font) / sizeof(screen_font[0]); ++i) {
            if (screen_font[i].code != *text) continue;
            for (unsigned row = 0; row < 16; ++row) {
                for (unsigned col = 0; col < 16; ++col) {
                    if (!(screen_font[i].rows[row] & (0x8000U >> col))) continue;
                    for (unsigned dy = 0; dy < scale; ++dy)
                        for (unsigned dx = 0; dx < scale; ++dx)
                            pixel(x + col * scale + dx, y + row * scale + dy);
                }
            }
            break;
        }
    }
}

static void label(const char16_t *text, unsigned y, unsigned scale)
{
    unsigned length = 0;
    while (text[length]) ++length;
    if (length * 16 * scale > SIZE) scale = 1;
    if (length * 16 > SIZE) return;
    label_at(text, (SIZE - length * 16 * scale) / 2, y, scale);
}

static void number_in(const char *ascii, unsigned left, unsigned span, unsigned y, unsigned scale)
{
    static const char alphabet[] = "0123456789:ABCDEF.GM/-%H";
    static const uint8_t glyph[][7] = {
        {14,17,19,21,25,17,14}, {4,12,4,4,4,4,14}, {14,17,1,2,4,8,31},
        {30,1,1,14,1,1,30}, {2,6,10,18,31,2,2}, {31,16,16,30,1,1,30},
        {14,16,16,30,17,17,14}, {31,1,2,4,8,8,8}, {14,17,17,14,17,17,14},
        {14,17,17,15,1,1,14}, {0,4,4,0,4,4,0},
        {14,17,17,31,17,17,17}, {30,17,17,30,17,17,30}, {14,17,16,16,16,17,14},
        {30,17,17,17,17,17,30}, {31,16,16,30,16,16,31}, {31,16,16,30,16,16,16},
        {0,0,0,0,0,6,6}, {14,17,16,23,17,17,15}, {17,27,21,21,17,17,17},
        {1,1,2,4,8,16,16}, {0,0,0,31,0,0,0}, {25,25,2,4,8,19,19}, {17,17,17,31,17,17,17},
    };
    if (!*ascii) return;
    unsigned width = strlen(ascii) * 6 - 1;
    if (width * scale > span) scale = span / width;
    if (!scale) return;
    unsigned x = left + (span - width * scale) / 2;
    for (; *ascii; ++ascii, x += 6 * scale) {
        const char *match = strchr(alphabet, *ascii);
        if (!match) continue;
        unsigned index = (unsigned)(match - alphabet);
        for (unsigned row = 0; row < 7; ++row)
            for (unsigned col = 0; col < 5; ++col)
                if (glyph[index][row] & (16U >> col))
                    for (unsigned dy = 0; dy < scale; ++dy)
                        for (unsigned dx = 0; dx < scale; ++dx)
                            pixel(x + col * scale + dx, y + row * scale + dy);
    }
}

static void number(const char *ascii, unsigned y, unsigned scale)
{
    number_in(ascii, 0, SIZE, y, scale);
}

static void draw_recording_date(uint32_t started)
{
    if (!started) {
        label(u"时间未记录", 82, 1);
        return;
    }
    // The recorder shows China Standard Time. The manifest keeps the original UTC timestamp.
    time_t local = (time_t)started + 8 * 3600;
    struct tm date;
    if (!gmtime_r(&local, &date)) return;
    char digits[12];
    if (!strftime(digits, sizeof(digits), "%Y%m%d", &date)) return;
    char16_t title[] = {
        digits[0], digits[1], digits[2], digits[3], u'年',
        digits[4], digits[5], u'月', digits[6], digits[7], u'日', 0
    };
    label(title, 72, 1);
    if (strftime(digits, sizeof(digits), "%H:%M:%S", &date)) number(digits, 93, 2);
}

static void capacity_value(char *value, unsigned size, uint64_t bytes)
{
    if (bytes == 0 || bytes >= 100000000ULL)
        snprintf(value, size, "%u.%uGB", (unsigned)(bytes / 1000000000ULL), (unsigned)(bytes / 100000000ULL % 10));
    else
        snprintf(value, size, "%uMB", (unsigned)((bytes + 999999ULL) / 1000000ULL));
}

static void draw_capacity(RecordingInfo info, unsigned y)
{
    if (!info.total) return;
    char used[12], total[12], value[25];
    capacity_value(used, sizeof(used), info.used);
    capacity_value(total, sizeof(total), info.total);
    snprintf(value, sizeof(value), "%s/%s", used, total);
    number(value, y, 2);
}

static void duration(unsigned seconds, unsigned y)
{
    char value[16];
    if (seconds < 3600) snprintf(value, sizeof(value), "%02u:%02u", seconds / 60, seconds % 60);
    else snprintf(value, sizeof(value), "%02u:%02u:%02u", seconds / 3600, seconds / 60 % 60, seconds % 60);
    number(value, y, seconds < 3600 ? 6 : 4);
}

static int battery_columns(int mv, bool usb_connected)
{
    if (usb_connected || mv < 2500 || mv > 4600) return -1;
    // Match ESP32DeviceStatus.estimatedBatteryPercent in the iPhone app. Each column is 5%.
    static const struct { int mv, columns; } curve[] = {
        {3400, 0}, {3500, 2}, {3660, 5}, {3800, 11}, {4000, 16}, {4180, 20},
    };
    if (mv <= curve[0].mv) return 0;
    for (unsigned i = 1; i < sizeof(curve) / sizeof(curve[0]); ++i) {
        if (mv <= curve[i].mv) {
            int span = curve[i].mv - curve[i - 1].mv;
            int rise = curve[i].columns - curve[i - 1].columns;
            return curve[i - 1].columns + ((mv - curve[i - 1].mv) * rise + span / 2) / span;
        }
    }
    return BATTERY_WIDTH;
}

static void draw_battery(int columns)
{
    for (unsigned x = 160; x <= 188; ++x) {
        pixel(x, 5);
        pixel(x, 17);
    }
    for (unsigned y = 6; y < 17; ++y) {
        pixel(160, y);
        pixel(188, y);
    }
    for (unsigned x = 189; x < 192; ++x)
        for (unsigned y = 9; y <= 13; ++y) pixel(x, y);
    if (columns < 0) {
        for (unsigned x = 171; x <= 177; ++x) pixel(x, 11);
    }
    for (int column = 0; column < columns; ++column) {
        unsigned x = 163 + column + column / BATTERY_CELL_WIDTH;
        for (unsigned y = 8; y <= 14; ++y) pixel(x, y);
    }
}

static void resource_time(char value[16], uint32_t seconds)
{
    unsigned hours = seconds / 3600, minutes = seconds / 60 % 60;
    if (hours >= 100) snprintf(value, 16, "%uH", hours);
    else if (hours) snprintf(value, 16, "%uH%02uM", hours, minutes);
    else snprintf(value, 16, "%uM", minutes);
}

static void draw_resources(int battery, bool usb_connected, unsigned y)
{
    RecorderStatus status = recorder_status();
    label_at(u"剩余", 67, y, 1);
    label_at(u"可录", 146, y, 1);
    for (unsigned x = 5; x < SIZE - 5; ++x) pixel(x, y + 16);

    char amount[16] = "--", time[16] = "--";
    if (status.storage_known) {
        capacity_value(amount, sizeof(amount), status.storage_free_bytes);
        resource_time(time, status.storage_seconds);
    }
    label_at(u"存储", 6, y + 19, 1);
    number_in(amount, 44, 78, y + 20, 2);
    number_in(time, 126, 72, y + 20, 2);

    label_at(u"电量", 6, y + 37, 1);
    if (usb_connected) {
        label_at(u"充电", 67, y + 37, 1);
    } else {
        strcpy(amount, "--");
        if (battery >= 0) snprintf(amount, sizeof(amount), "%d%%", battery * 5);
        number_in(amount, 44, 78, y + 38, 2);
    }
    strcpy(time, "--");
    if (battery >= 0 && status.full_battery_minutes)
        resource_time(time, (uint32_t)status.full_battery_minutes * 60 * (unsigned)battery / BATTERY_WIDTH);
    number_in(time, 126, 72, y + 38, 2);
}

static unsigned draw_standby_cover(void)
{
    if (!display_has_standby_cover()) return 0;
    xSemaphoreTake(cover_lock, portMAX_DELAY);
    unsigned revision = 0;
    if (display_has_standby_cover()) {
        const unsigned first_row = (STANDBY_COVER_HEIGHT - COVER_VISIBLE_HEIGHT) / 2;
        for (unsigned y = 0; y < COVER_VISIBLE_HEIGHT; ++y) {
            for (unsigned x = 0; x < STANDBY_COVER_WIDTH; ++x) {
                if (!(standby_cover[(first_row + y) * (STANDBY_COVER_WIDTH / 8) + x / 8] & (0x80U >> (x % 8))))
                    pixel(x, y + COVER_TOP);
            }
        }
        revision = cover_revision;
    }
    xSemaphoreGive(cover_lock);
    return revision;
}

static unsigned draw(Update update, int battery, bool usb_connected, bool economy, RecordingInfo info)
{
    memset(frame, 0xff, sizeof(frame));
    if (update.screen != SCREEN_OFF) {
        draw_battery(battery);
        if (usb_connected) label_at(u"充电中", 10, 3, 1);
        if (economy) label_at(u"省电", usb_connected ? 76 : 10, 3, 1);
    }
    const ScreenLabels *labels = &screen_labels[update.screen];
    const unsigned cover = update.screen == SCREEN_READY ? draw_standby_cover() : 0;
    if (cover) {
        draw_resources(battery, usb_connected, 144);
        return cover;
    }
    const bool phone = update.screen == SCREEN_PHONE;
    label(labels->title, phone ? 19 : 22, 2);
    for (unsigned x = 16; x < SIZE - 16; ++x) pixel(x, phone ? 54 : 67);
    char value[16];
    if (phone) {
        label(u"配对码", 58, 1);
        snprintf(value, sizeof(value), "%06u", update.value);
        number(value, 77, 5);
        label_at(u"设备尾号", 42, 119, 1);
        snprintf(value, sizeof(value), "%04X", update.marks);
        number_in(value, 109, 60, 121, 2);
        draw_resources(battery, usb_connected, 143);
    } else if (update.screen == SCREEN_RECORDING) {
        for (int y = -5; y <= 5; ++y)
            for (int x = -5; x <= 5; ++x)
                if (x * x + y * y <= 25) pixel(36 + x, 38 + y);
        draw_recording_date(info.started);
        duration(update.value, 113);
        if (update.marks) {
            label_at(u"书签", 28, 158, 1);
            snprintf(value, sizeof(value), "%u", update.marks);
            number(value, 158, 2);
        } else label(u"短按加书签", 155, 1);
    } else if (update.screen == SCREEN_SAVED || update.screen == SCREEN_SAVED_FULL || update.screen == SCREEN_SAVED_LOW) {
        draw_recording_date(info.started);
        duration(update.value, 112);
        draw_capacity(info, 154);
    } else if (update.screen == SCREEN_READY) {
        draw_resources(battery, usb_connected, 83);
    } else if (update.screen == SCREEN_CARD_FULL) {
        label(u"存储卡已用", 77, 1);
        draw_capacity(info, 99);
    } else if (update.screen == SCREEN_INTERRUPTED) {
        snprintf(value, sizeof(value), "%u", update.value);
        number(value, 102, 4);
    }
    if (update.screen != SCREEN_PHONE) label(labels->hint, 178, 1);
    return 0;
}

static void display_task(void *arg)
{
    Update update;
    bool valid = false;
    unsigned partials = 0, previous_cover = 0;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        xSemaphoreTake(refresh_lock, portMAX_DELAY);
        portENTER_CRITICAL(&state_lock);
        refresh_pending = false;
        update = latest;
        int battery = battery_fill;
        bool usb_connected = usb_power;
        bool economy = saving_power;
        RecordingInfo info = recording_info;
        bool show_sync = syncing_card && update.screen != SCREEN_OFF && update.screen != SCREEN_STARTING &&
                         update.screen != SCREEN_RECORDING && update.screen != SCREEN_SAVING;
        portEXIT_CRITICAL(&state_lock);
        if (show_sync) update = (Update){SCREEN_SYNCING, 0, 0};
        const unsigned cover = draw(update, battery, usb_connected, economy, info);
        if (valid && memcmp(previous_frame, frame, sizeof(frame)) == 0) {
            previous_cover = cover;
            xSemaphoreGive(refresh_lock);
            if (update.screen == SCREEN_OFF) xSemaphoreGive(off_done);
            continue;
        }
        bool partial = valid && partials < MAX_PARTIALS && cover == previous_cover;
        int64_t start = esp_timer_get_time();
        valid = refresh(partial);
        if (!valid && partial) {
            ESP_LOGW(TAG, "Partial refresh failed, restoring full frame");
            partial = false;
            valid = refresh(false);
        }
        if (!valid) ESP_LOGW(TAG, "Refresh failed or BUSY timed out");
        else {
            memcpy(previous_frame, frame, sizeof(frame));
            previous_cover = cover;
            partials = partial ? partials + 1 : 0;
            if (update.screen != SCREEN_RECORDING || update.value <= 20 || !partial) {
                ESP_LOGI(TAG, "REFRESH %d %u %u %s %lld ms%s", update.screen,
                         update.screen == SCREEN_PHONE ? 0 : update.value,
                         update.screen == SCREEN_PHONE ? 0 : update.marks,
                         partial ? "partial" : "full", (esp_timer_get_time() - start) / 1000,
                         usb_connected && update.screen != SCREEN_OFF ? " USB" : "");
            }
        }
        xSemaphoreGive(refresh_lock);
        if (update.screen == SCREEN_OFF) xSemaphoreGive(off_done);
    }
}

static void load_standby_cover(void)
{
    cover_lock = xSemaphoreCreateMutex();
    if (!cover_lock || nvs_flash_init() != ESP_OK) return;
    cover_supported = true;
    nvs_handle_t nvs;
    if (nvs_open(cover_namespace, NVS_READONLY, &nvs) != ESP_OK) return;
    size_t size = sizeof(standby_cover);
    if (nvs_get_blob(nvs, cover_key, standby_cover, &size) == ESP_OK && size == sizeof(standby_cover)) {
        cover_revision = 1;
        atomic_store(&cover_installed, true);
    }
    nvs_close(nvs);
}

void display_init(void)
{
    const gpio_config_t out = {.pin_bit_mask = (1ULL << RESET) | (1ULL << DC), .mode = GPIO_MODE_OUTPUT};
    const gpio_config_t in = {.pin_bit_mask = 1ULL << BUSY, .mode = GPIO_MODE_INPUT};
    const spi_bus_config_t bus = {.mosi_io_num = 13, .miso_io_num = -1, .sclk_io_num = 12,
        .quadwp_io_num = -1, .quadhd_io_num = -1, .max_transfer_sz = sizeof(frame)};
    const spi_device_interface_config_t device = {.clock_speed_hz = 4 * 1000 * 1000, .mode = 0,
        .spics_io_num = CS, .queue_size = 1};
    esp_err_t status = gpio_config(&out);
    if (status == ESP_OK) status = gpio_config(&in);
    if (status == ESP_OK) status = spi_bus_initialize(SPI2_HOST, &bus, SPI_DMA_CH_AUTO);
    if (status == ESP_OK) status = spi_bus_add_device(SPI2_HOST, &device, &spi);
    if (status != ESP_OK) {
        ESP_LOGE(TAG, "Display init: %s", esp_err_to_name(status));
        return;
    }
    load_standby_cover();
    off_done = xSemaphoreCreateBinary();
    refresh_lock = xSemaphoreCreateMutex();
    if (!off_done || !refresh_lock || xTaskCreatePinnedToCore(display_task, "epaper", 4096, NULL, 2, &worker, 1) != pdPASS) {
        ESP_LOGE(TAG, "Could not start display task");
        worker = NULL;
    }
}

void display_show(Screen screen, unsigned value, unsigned marks)
{
    portENTER_CRITICAL(&state_lock);
    latest = (Update){screen, value, marks};
    refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (worker) xTaskNotifyGive(worker);
}

void display_recording_start(uint32_t started)
{
    portENTER_CRITICAL(&state_lock);
    recording_info.started = started;
    portEXIT_CRITICAL(&state_lock);
}

void display_card_usage(uint64_t total, uint64_t remaining)
{
    portENTER_CRITICAL(&state_lock);
    recording_info.total = total;
    recording_info.used = remaining <= total ? total - remaining : 0;
    portEXIT_CRITICAL(&state_lock);
}

void display_power_status(int mv, bool usb_connected)
{
    int fill = battery_columns(mv, usb_connected);
    portENTER_CRITICAL(&state_lock);
    bool changed = fill != battery_fill || usb_power != usb_connected;
    battery_fill = fill;
    usb_power = usb_connected;
    if (changed) refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (changed && worker) xTaskNotifyGive(worker);
}

void display_recording_mode(bool economy)
{
    portENTER_CRITICAL(&state_lock);
    saving_power = economy;
    refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (worker) xTaskNotifyGive(worker);
}

void display_syncing(bool syncing)
{
    portENTER_CRITICAL(&state_lock);
    syncing_card = syncing;
    refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (worker) xTaskNotifyGive(worker);
}

bool display_standby_cover_supported(void) { return cover_supported; }
bool display_has_standby_cover(void) { return atomic_load(&cover_installed); }

bool display_read_standby_cover(size_t offset, uint8_t *data, size_t count)
{
    if (!cover_supported || offset > sizeof(standby_cover) || count > sizeof(standby_cover) - offset)
        return false;
    xSemaphoreTake(cover_lock, portMAX_DELAY);
    bool present = display_has_standby_cover();
    if (present) memcpy(data, standby_cover + offset, count);
    xSemaphoreGive(cover_lock);
    return present;
}

esp_err_t display_save_standby_cover(const uint8_t *bitmap)
{
    if (!cover_supported) return ESP_ERR_INVALID_STATE;
    nvs_handle_t nvs;
    esp_err_t err = nvs_open(cover_namespace, NVS_READWRITE, &nvs);
    if (err != ESP_OK) return err;
    err = bitmap ? nvs_set_blob(nvs, cover_key, bitmap, sizeof(standby_cover)) : nvs_erase_key(nvs, cover_key);
    if (!bitmap && err == ESP_ERR_NVS_NOT_FOUND) err = ESP_OK;
    if (err == ESP_OK) err = nvs_commit(nvs);
    nvs_close(nvs);
    if (err != ESP_OK) return err;

    xSemaphoreTake(cover_lock, portMAX_DELAY);
    if (bitmap) memcpy(standby_cover, bitmap, sizeof(standby_cover));
    if (++cover_revision == 0) ++cover_revision;
    atomic_store(&cover_installed, bitmap != NULL);
    xSemaphoreGive(cover_lock);

    portENTER_CRITICAL(&state_lock);
    bool redraw = latest.screen == SCREEN_READY;
    if (redraw) refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (redraw && worker) xTaskNotifyGive(worker);
    return ESP_OK;
}

void display_resources_changed(void)
{
    portENTER_CRITICAL(&state_lock);
    bool redraw = latest.screen == SCREEN_READY || latest.screen == SCREEN_PHONE;
    if (redraw) refresh_pending = true;
    portEXIT_CRITICAL(&state_lock);
    if (redraw && worker) xTaskNotifyGive(worker);
}

void display_standby_after_save(void)
{
    portENTER_CRITICAL(&state_lock);
    bool ready = latest.screen == SCREEN_SAVED;
    if (ready) {
        latest = (Update){SCREEN_READY, 0, 0};
        refresh_pending = true;
    }
    portEXIT_CRITICAL(&state_lock);
    if (ready && worker) xTaskNotifyGive(worker);
}

bool display_pause_if_idle(void)
{
    if (!worker) return true;
    if (xSemaphoreTake(refresh_lock, 0) != pdTRUE) return false;
    portENTER_CRITICAL(&state_lock);
    bool pending = refresh_pending;
    portEXIT_CRITICAL(&state_lock);
    if (pending) xSemaphoreGive(refresh_lock);
    return !pending;
}

void display_resume(void)
{
    if (worker) xSemaphoreGive(refresh_lock);
}

void display_power_down(void)
{
    if (!worker) return;
    display_show(SCREEN_OFF, 0, 0);
    xSemaphoreTake(off_done, pdMS_TO_TICKS(10000));
}
