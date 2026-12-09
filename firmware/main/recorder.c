#include "board.h"
#include "display.h"
#include "mobile.h"
#include "recorder.h"
#include "storage.h"
#include "wav.h"
#include "driver/gpio.h"
#include "driver/usb_serial_jtag.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_sleep.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "esp_vfs_fat.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"
#include <inttypes.h>
#include <stdatomic.h>
#include <unistd.h>

#define TAG "recorder"
#define DISPLAY_INTERVAL_SECONDS 2
#define ECONOMY_DISPLAY_SECONDS 10
#define STANDBY_DELAY_US 5000000
#define STANDBY_SAMPLE_US 1000000
#define BLOCK_COUNT 128
#define SEGMENT_BYTES (SEGMENT_SECONDS * SAMPLE_RATE * 2U)
#define BLOCK_BYTES (BLOCK_SAMPLES * sizeof(int16_t))
#define START_SPACE 35000000ULL
#define STOP_SPACE (2ULL * 1024 * 1024)
#define SEGMENT_ALLOCATION_OVERHEAD (64U * 1024)
#define LOW_MV 3400
#define BATTERY_START_MV 3450
_Static_assert(SEGMENT_BYTES % BLOCK_BYTES == 0, "segments must end on a block boundary");

typedef struct { int block; bool mark; EndReason reason; } AudioMessage;
typedef struct {
    FILE *file;
    unsigned sealed;
    uint32_t bytes;
    char temporary[48], final[STORAGE_WAV_PATH];
} Segment;
typedef struct { EndReason reason; uint64_t samples; unsigned segments; bool saved, needs_recovery; } Result;

static int16_t (*audio_pool)[BLOCK_SAMPLES];
static QueueHandle_t free_blocks, captured, keys;
static SemaphoreHandle_t writer_done;
static SemaphoreHandle_t card_access;
static atomic_int stop_request;
static atomic_bool card_required;
static char session_path[32];
static uint32_t session_start;
static Result result;
static uint32_t recovered_card;
static bool card_checked;
static bool showing_pairing;
static bool economy_display;
static portMUX_TYPE status_lock = portMUX_INITIALIZER_UNLOCKED;
static RecorderStatus device_status;
static const char runtime_namespace[] = "recorder";
static const char runtime_key[] = "full_bat_mins";

static uint32_t storage_seconds(uint64_t remaining, bool recording)
{
    if (remaining <= STOP_SPACE || (!recording && remaining < START_SPACE)) return 0;
    uint64_t budget = remaining - STOP_SPACE;
    const uint64_t segment = SEGMENT_BYTES + SEGMENT_ALLOCATION_OVERHEAD;
    uint64_t tail = budget % segment;
    uint64_t audio_tail = tail > SEGMENT_ALLOCATION_OVERHEAD ? tail - SEGMENT_ALLOCATION_OVERHEAD : 0;
    uint64_t seconds = budget / segment * SEGMENT_SECONDS + audio_tail / (2 * SAMPLE_RATE);
    return seconds <= UINT32_MAX ? (uint32_t)seconds : UINT32_MAX;
}

static void set_storage_status(bool known, uint64_t remaining, bool recording)
{
    uint32_t seconds = known ? storage_seconds(remaining, recording) : 0;
    uint64_t free_bytes = known ? remaining : 0;
    portENTER_CRITICAL(&status_lock);
    bool changed = device_status.storage_known != known || device_status.storage_free_bytes != free_bytes ||
                   device_status.storage_seconds != seconds;
    device_status.storage_free_bytes = free_bytes;
    device_status.storage_seconds = seconds;
    device_status.storage_known = known;
    device_status.recording = recording;
    portEXIT_CRITICAL(&status_lock);
    if (changed && !recording) display_resources_changed();
}

void recorder_update_idle_storage(bool known, uint64_t remaining)
{
    set_storage_status(known, remaining, false);
}

RecorderStatus recorder_status(void)
{
    portENTER_CRITICAL(&status_lock);
    RecorderStatus snapshot = device_status;
    portEXIT_CRITICAL(&status_lock);
    return snapshot;
}

static void load_full_battery_minutes(void)
{
    nvs_handle_t handle;
    if (nvs_flash_init() != ESP_OK || nvs_open(runtime_namespace, NVS_READONLY, &handle) != ESP_OK) return;
    uint16_t minutes;
    if (nvs_get_u16(handle, runtime_key, &minutes) == ESP_OK && minutes <= RECORDER_MAX_BATTERY_MINUTES)
        device_status.full_battery_minutes = minutes;
    nvs_close(handle);
}

esp_err_t recorder_set_full_battery_minutes(uint16_t minutes)
{
    if (!minutes || minutes > RECORDER_MAX_BATTERY_MINUTES) return ESP_ERR_INVALID_ARG;
    if (recorder_status().full_battery_minutes == minutes) return ESP_OK;
    nvs_handle_t handle;
    esp_err_t err = nvs_open(runtime_namespace, NVS_READWRITE, &handle);
    if (err != ESP_OK) return err;
    err = nvs_set_u16(handle, runtime_key, minutes);
    if (err == ESP_OK) err = nvs_commit(handle);
    nvs_close(handle);
    if (err != ESP_OK) return err;
    portENTER_CRITICAL(&status_lock);
    device_status.full_battery_minutes = minutes;
    portEXIT_CRITICAL(&status_lock);
    display_resources_changed();
    return ESP_OK;
}

static int update_power_status(void)
{
    static int previous_usb = -1;
    static int reported_mv;
    bool usb = usb_serial_jtag_is_connected();
    int mv = board_battery_mv();
    // Share a smoothed reading between the screen and App. The low-battery cutoff uses raw mv.
    if (!mv || !reported_mv || usb || previous_usb != usb) reported_mv = mv;
    else reported_mv = (3 * reported_mv + mv + 2) / 4;
    portENTER_CRITICAL(&status_lock);
    device_status.battery_mv = (uint16_t)reported_mv;
    device_status.usb_connected = usb;
    portEXIT_CRITICAL(&status_lock);
    display_power_status(reported_mv, usb);
    if (previous_usb != usb) {
        ESP_LOGI(TAG, "USB %s, BAT_ADC %d mV", usb ? "connected" : "disconnected", mv);
        previous_usb = usb;
    }
    return mv;
}

bool recorder_lock_files(void)
{
    if (atomic_load(&card_required) || xSemaphoreTake(card_access, 0) != pdTRUE) return false;
    if (!atomic_load(&card_required)) {
        board_work_begin();
        return true;
    }
    xSemaphoreGive(card_access);
    return false;
}

bool recorder_cancel_transfer(void) { return atomic_load(&card_required); }
void recorder_unlock_files(void)
{
    board_work_end();
    xSemaphoreGive(card_access);
}

static void require_card(bool required)
{
    atomic_store(&card_required, required);
    if (required) {
        xSemaphoreTake(card_access, portMAX_DELAY);
        board_work_begin();
    } else recorder_unlock_files();
}

static void enable_phone_connection(void)
{
    uint32_t passcode;
    unsigned device_suffix;
    esp_err_t err = mobile_start(&passcode, &device_suffix);
    if (err == ESP_OK) {
        showing_pairing = true;
        display_show(SCREEN_PHONE, passcode, device_suffix);
    } else ESP_LOGE(TAG, "Cannot start phone connection: %s", esp_err_to_name(err));
}

static bool begin_segment(Segment *s)
{
    unsigned number = s->sealed + 1;
    if (number > 9999) return false;
    snprintf(s->temporary, sizeof(s->temporary), "%s/%04u.TMP", session_path, number);
    storage_wav_path(s->final, session_path, number, session_start, false);
    s->bytes = 0;
    s->file = fopen(s->temporary, "wb");
    return s->file && wav_checkpoint(s->file, SAMPLE_RATE, 0);
}

static bool finish_segment(Segment *s)
{
    bool ok = wav_checkpoint(s->file, SAMPLE_RATE, s->bytes);
    if (fclose(s->file)) ok = false;
    s->file = NULL;
    if (!ok || rename(s->temporary, s->final)) return false;
    ++s->sealed;
    return true;
}

static bool append_block(Segment *s, int index)
{
    if (!s->file && !begin_segment(s)) return false;
    if (fwrite(audio_pool[index], 1, BLOCK_BYTES, s->file) != BLOCK_BYTES) return false;
    s->bytes += BLOCK_BYTES;
    if (s->bytes == SEGMENT_BYTES) return finish_segment(s);
    if ((!s->sealed && s->bytes == BLOCK_BYTES) || s->bytes % (64 * BLOCK_BYTES) == 0)
        return wav_checkpoint(s->file, SAMPLE_RATE, s->bytes);
    return true;
}

static bool add_mark(uint64_t sample)
{
    char path[48];
    snprintf(path, sizeof(path), "%s/MARKS.TSV", session_path);
    FILE *marks = fopen(path, "a");
    if (!marks) return false;
    bool ok = fprintf(marks, "%" PRIu64 "\n", sample) >= 0 && fflush(marks) == 0 && fsync(fileno(marks)) == 0;
    return fclose(marks) == 0 && ok;
}

static void write_audio(void *arg)
{
    const uint64_t initial_free = *(const uint64_t *)arg;
    const uint64_t audio_budget = initial_free - STOP_SPACE;
    Segment seg = {0};
    AudioMessage msg;
    unsigned displayed_second = 0, reported_second = 0, marks = 0;
    const unsigned display_interval = economy_display ? ECONOMY_DISPLAY_SECONDS : DISPLAY_INTERVAL_SECONDS;
    uint64_t samples = 0;
    bool failed = false, stopping = false;
    for (;;) {
        xQueueReceive(captured, &msg, portMAX_DELAY);
        if (msg.block < 0) break;
        if (!failed && append_block(&seg, msg.block)) {
            samples += BLOCK_SAMPLES;
            unsigned current_second = (unsigned)(samples / SAMPLE_RATE);
            if (samples == BLOCK_SAMPLES) ESP_LOGI(TAG, "RECORDING %s", session_path);
            if (msg.mark) {
                if (add_mark(samples)) {
                    ++marks;
                    ESP_LOGI(TAG, "BOOKMARK %u at sample %" PRIu64, marks, samples);
                } else {
                    ESP_LOGE(TAG, "Could not save bookmark");
                    failed = true;
                }
            }
            // Recording owns the card. Budget from the initial free space, allowing for
            // WAV headers and FAT cluster rounding without querying the card mid-write.
            uint64_t used = samples * sizeof(int16_t) +
                (uint64_t)(seg.sealed + (seg.file != NULL)) * SEGMENT_ALLOCATION_OVERHEAD;
            if (!failed && !stopping && (samples == BLOCK_SAMPLES ||
                current_second >= reported_second + DISPLAY_INTERVAL_SECONDS || msg.mark)) {
                set_storage_status(true, used < initial_free ? initial_free - used : 0, true);
                reported_second = current_second;
            }
            if (!failed && !stopping && (samples == BLOCK_SAMPLES ||
                current_second >= displayed_second + display_interval || msg.mark)) {
                display_show(SCREEN_RECORDING, current_second, marks);
                displayed_second = current_second;
            }
            if (!stopping && used >= audio_budget) {
                atomic_store(&stop_request, END_SPACE);
                stopping = true;
            }
        } else {
            failed = true;
        }
        if (failed) atomic_store(&stop_request, END_ERROR);
        xQueueSend(free_blocks, &msg.block, portMAX_DELAY);
    }
    EndReason reason = msg.reason;
    int requested = atomic_load(&stop_request);
    if (requested == END_SPACE && reason != END_ERROR) reason = END_SPACE;
    if (!failed && reason != END_ERROR) display_show(SCREEN_SAVING, 0, 0);
    if (seg.file) {
        if (!failed) failed = !finish_segment(&seg);
        else fclose(seg.file);
    }
    if (failed) reason = END_ERROR;
    if (!failed) failed = !storage_manifest(session_path, seg.sealed, samples, reason);
    result = (Result){failed ? END_ERROR : reason, samples, seg.sealed, !failed && reason != END_ERROR, failed};
    xSemaphoreGive(writer_done);
    vTaskDelete(NULL);
}

typedef enum { NONE, TAP, HOLD } KeyEvent;
typedef enum { BOOT_TAP, BOOT_HOLD, POWER_HOLD, POWER_TAP } KeyAction;
typedef struct { int64_t changed, pressed; bool raw, down, held; } Key;
static TaskHandle_t key_reader;
static atomic_bool keys_quiet;

static KeyEvent sample_key(Key *key, bool down, int64_t now)
{
    if (down != key->raw) {
        key->raw = down;
        key->changed = now;
    }
    if (now - key->changed < 8000) return NONE;
    if (down != key->down) {
        key->down = down;
        if (!down) return key->held ? NONE : TAP;
        key->pressed = key->changed;
        key->held = false;
    }
    if (down && !key->held && now - key->pressed >= 1500000) {
        key->held = true;
        return HOLD;
    }
    return NONE;
}

static void read_keys(void *arg)
{
    Key boot = {0}, power = {0};
    for (;;) {
        int64_t now = esp_timer_get_time();
        KeyEvent power_event = sample_key(&power, !gpio_get_level(POWER_KEY), now);
        KeyEvent boot_event = sample_key(&boot, !gpio_get_level(BOOT_KEY), now);
        if (power_event != NONE) {
            KeyAction action = power_event == TAP ? POWER_TAP : POWER_HOLD;
            xQueueSend(keys, &action, 0);
        }
        if (boot_event != NONE) {
            KeyAction action = boot_event == TAP ? BOOT_TAP : BOOT_HOLD;
            xQueueSend(keys, &action, 0);
        }
        bool quiet = !boot.raw && !boot.down && !power.raw && !power.down;
        atomic_store(&keys_quiet, quiet);
        ulTaskNotifyTake(pdTRUE, quiet ? portMAX_DELAY : pdMS_TO_TICKS(10));
    }
}

static void key_edge(void *arg)
{
    BaseType_t woken = pdFALSE;
    vTaskNotifyGiveFromISR(key_reader, &woken);
    if (woken == pdTRUE) portYIELD_FROM_ISR();
}

static void enable_key_edges(void)
{
    ESP_ERROR_CHECK(gpio_set_intr_type(BOOT_KEY, GPIO_INTR_ANYEDGE));
    ESP_ERROR_CHECK(gpio_set_intr_type(POWER_KEY, GPIO_INTR_ANYEDGE));
    ESP_ERROR_CHECK(gpio_intr_enable(BOOT_KEY));
    ESP_ERROR_CHECK(gpio_intr_enable(POWER_KEY));
}

static bool standby_sleep(void)
{
    if (mobile_is_active() || board_card_mounted() || usb_serial_jtag_is_connected() ||
        !atomic_load(&keys_quiet) || uxQueueMessagesWaiting(keys) || !display_pause_if_idle()) return false;

    // S3 GPIO wake uses a level trigger. Keep the normal edge ISR masked until awake.
    gpio_intr_disable(BOOT_KEY);
    gpio_intr_disable(POWER_KEY);
    ESP_ERROR_CHECK(gpio_wakeup_enable(BOOT_KEY, GPIO_INTR_LOW_LEVEL));
    ESP_ERROR_CHECK(gpio_wakeup_enable(POWER_KEY, GPIO_INTR_LOW_LEVEL));
    bool slept = gpio_get_level(BOOT_KEY) && gpio_get_level(POWER_KEY) &&
                 !uxQueueMessagesWaiting(keys) && !usb_serial_jtag_is_connected() &&
                 esp_light_sleep_start() == ESP_OK;
    gpio_wakeup_disable(BOOT_KEY);
    gpio_wakeup_disable(POWER_KEY);
    enable_key_edges();
    // The press may precede clock restoration, so sample the pins even without an IRQ.
    xTaskNotifyGive(key_reader);
    display_resume();
    return slept;
}

static bool record_session(uint64_t remaining)
{
    result = (Result){.reason = END_ERROR, .needs_recovery = true};
    session_start = board_clock_time();
    if (!storage_session(session_path, sizeof(session_path), session_start)) {
        ESP_LOGE(TAG, "Cannot create session on card");
        return false;
    }
    display_recording_start(session_start);
    atomic_store(&stop_request, END_USER);
    if (xTaskCreate(write_audio, "sd_writer", 6144, &remaining, 4, NULL) != pdPASS) {
        ESP_LOGE(TAG, "Cannot start SD writer");
        return false;
    }
    EndReason reason = END_ERROR;
    bool shutdown = false;
    bool opened = board_mic_open();
    unsigned low_readings = 0;
    int64_t next_check = esp_timer_get_time() + 1000000;
    if (!opened) ESP_LOGE(TAG, "Cannot open microphone");
    while (opened && atomic_load(&stop_request) == END_USER) {
        int index;
        if (!xQueueReceive(free_blocks, &index, 0)) {
            ESP_LOGE(TAG, "SD backlog exceeded audio buffer");
            break;
        }
        if (!board_mic_read(audio_pool[index])) {
            xQueueSend(free_blocks, &index, portMAX_DELAY);
            ESP_LOGE(TAG, "I2S short read, timeout or DMA overflow");
            break;
        }
        KeyAction action;
        bool pressed = xQueueReceive(keys, &action, 0) == pdTRUE;
        AudioMessage message = {.block = index, .mark = pressed && action == BOOT_TAP};
        xQueueSend(captured, &message, portMAX_DELAY);
        shutdown = pressed && action == POWER_HOLD;
        if (shutdown || (pressed && action == BOOT_HOLD)) {
            reason = shutdown ? END_POWER : END_USER;
            ESP_LOGI(TAG, "SAVE requested by %s", shutdown ? "PWR" : "BOOT");
            break;
        }
        int64_t now = esp_timer_get_time();
        if (now >= next_check) {
            next_check = now + 1000000;
            int mv = update_power_status();
            low_readings = mv > 0 && mv < LOW_MV ? low_readings + 1 : 0;
            if (low_readings >= 5) {
                ESP_LOGW(TAG, "LOW BATTERY %d mV", mv);
                reason = END_LOW;
                break;
            }
        }
    }
    int requested = atomic_load(&stop_request);
    if (requested != END_USER) reason = requested;
    if (opened) board_mic_close();
    AudioMessage end = {.block = -1, .reason = reason};
    xQueueSend(captured, &end, portMAX_DELAY);
    xSemaphoreTake(writer_done, portMAX_DELAY);
    return shutdown;
}

static void power_down(void)
{
    mobile_stop();
    display_power_down();
    while (!gpio_get_level(POWER_KEY)) vTaskDelay(pdMS_TO_TICKS(20));
    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_TIMER);
    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_GPIO);
    esp_sleep_enable_ext1_wakeup_io(1ULL << POWER_KEY, ESP_EXT1_WAKEUP_ANY_LOW);
    board_power_off();
    esp_deep_sleep_start();
}

static bool release_card(sdmmc_card_t *card)
{
    esp_err_t status = board_unmount(card);
    if (status == ESP_OK) {
        ESP_LOGI(TAG, "CARD RELEASED");
        return true;
    }
    ESP_LOGE(TAG, "Unmount failed: %s", esp_err_to_name(status));
    display_show(SCREEN_CARD_BUSY, 0, 0);
    return false;
}

static void check_card(bool start)
{
    int64_t begin = esp_timer_get_time();
    sdmmc_card_t *card = NULL;
    esp_err_t status = board_mount(&card);
    if (status != ESP_OK) {
        card_checked = false;
        recorder_update_idle_storage(false, 0);
        display_card_usage(0, 0);
        ESP_LOGE(TAG, "CARD ERROR %s; insert FAT32 card and tap BOOT again", esp_err_to_name(status));
        display_show(SCREEN_CARD_ERROR, 0, 0);
        return;
    }
    int recovered = 0;
    if (!card_checked || recovered_card != card->cid.serial) {
        recovered = storage_recover();
        recovered_card = card->cid.serial;
        card_checked = recovered >= 0;
    }
    uint64_t total = 0, remaining = 0;
    status = esp_vfs_fat_info("/sd", &total, &remaining);
    recorder_update_idle_storage(status == ESP_OK && recovered >= 0, remaining);
    display_card_usage(status == ESP_OK ? total : 0, remaining);
    if (status != ESP_OK || recovered < 0 || remaining < START_SPACE) {
        if (!release_card(card)) return;
        bool full = status == ESP_OK && recovered >= 0;
        ESP_LOGE(TAG, "%s (%s, free %" PRIu64 " B, recovery %d)", full ? "CARD FULL" : "CARD ERROR",
                 esp_err_to_name(status), remaining, recovered);
        display_show(full ? SCREEN_CARD_FULL : SCREEN_CARD_ERROR, 0, 0);
        return;
    }
    if (!start) {
        if (release_card(card)) display_show(recovered > 0 ? SCREEN_RECOVERED : SCREEN_READY, 0, 0);
        return;
    }
    int mv = update_power_status();
    ESP_LOGI(TAG, "Battery ADC %d mV (0 if unavailable)", mv);
    if (mv > 0 && mv < BATTERY_START_MV) {
        if (release_card(card)) display_show(SCREEN_LOW_BATTERY, 0, 0);
        return;
    }
    ESP_LOGI(TAG, "Card ready in %lld ms; available %u min", (esp_timer_get_time() - begin) / 1000,
             (unsigned)(storage_seconds(remaining, false) / 60));
    bool shutdown = record_session(remaining);
    status = esp_vfs_fat_info("/sd", &total, &remaining);
    recorder_update_idle_storage(status == ESP_OK, remaining);
    if (status == ESP_OK) display_card_usage(total, remaining);
    if (!release_card(card)) return;
    if (result.needs_recovery) card_checked = false;
    if (result.saved) {
        Screen state = result.reason == END_SPACE ? SCREEN_SAVED_FULL :
                       result.reason == END_LOW ? SCREEN_SAVED_LOW : SCREEN_SAVED;
        ESP_LOGI(TAG, "SAVED %s (%" PRIu64 " samples, %u segments, reason %d)",
                 session_path, result.samples, result.segments, result.reason);
        display_show(state, (unsigned)(result.samples / SAMPLE_RATE), 0);
    } else {
        ESP_LOGE(TAG, "INTERRUPTED %s (%u sealed segments)", session_path, result.segments);
        display_show(SCREEN_INTERRUPTED, result.segments, 0);
    }
    if (shutdown) power_down();
}

void app_main(void)
{
    board_init();
    ESP_LOGI(TAG, "Reset reason %d", esp_reset_reason());
    load_full_battery_minutes();
    display_init();
    update_power_status();
    display_show(SCREEN_CHECKING, 0, 0);
    vTaskPrioritySet(NULL, 6);
    audio_pool = heap_caps_malloc(BLOCK_COUNT * sizeof(*audio_pool), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    free_blocks = xQueueCreate(BLOCK_COUNT, sizeof(int));
    captured = xQueueCreate(BLOCK_COUNT + 1, sizeof(AudioMessage));
    keys = xQueueCreate(8, sizeof(KeyAction));
    writer_done = xSemaphoreCreateBinary();
    card_access = xSemaphoreCreateMutex();
    ESP_ERROR_CHECK(audio_pool && free_blocks && captured && keys && writer_done && card_access ? ESP_OK : ESP_ERR_NO_MEM);
    for (int i = 0; i < BLOCK_COUNT; ++i) xQueueSend(free_blocks, &i, 0);
    while (!gpio_get_level(POWER_KEY) || !gpio_get_level(BOOT_KEY)) vTaskDelay(pdMS_TO_TICKS(20));
    require_card(true);
    check_card(false);
    require_card(false);
    if (usb_serial_jtag_is_connected()) enable_phone_connection();
    ESP_ERROR_CHECK(xTaskCreate(read_keys, "keys", 2048, NULL, 5, &key_reader) == pdPASS ? ESP_OK : ESP_ERR_NO_MEM);
    ESP_ERROR_CHECK(gpio_install_isr_service(0));
    ESP_ERROR_CHECK(gpio_isr_handler_add(BOOT_KEY, key_edge, NULL));
    ESP_ERROR_CHECK(gpio_isr_handler_add(POWER_KEY, key_edge, NULL));
    enable_key_edges();
    ESP_ERROR_CHECK(esp_sleep_enable_gpio_wakeup());
    ESP_ERROR_CHECK(esp_sleep_enable_timer_wakeup(STANDBY_SAMPLE_US));
    ESP_LOGI(TAG, "READY: tap BOOT to record or bookmark; hold 1.5 s to save");
    int64_t last_action = esp_timer_get_time();
    for (;;) {
        update_power_status();
        if (mobile_pairing_expired()) {
            ESP_LOGI(TAG, "BLE pairing timed out");
            mobile_stop();
            if (showing_pairing) {
                showing_pairing = false;
                require_card(true);
                check_card(false);
                require_card(false);
            }
        }
        bool idle = esp_timer_get_time() - last_action >= STANDBY_DELAY_US;
        if (idle) display_standby_after_save();
        bool slept = idle && standby_sleep();
        KeyAction action;
        // Leave time for USB SOF detection after waking, while servicing keys immediately.
        if (xQueueReceive(keys, &action, pdMS_TO_TICKS(slept ? 120 : 1000)) != pdTRUE) continue;
        last_action = esp_timer_get_time();
        if (action == POWER_HOLD) {
            require_card(true);
            power_down();
        }
        if (action == POWER_TAP) {
            economy_display = !economy_display;
            display_recording_mode(economy_display);
            ESP_LOGI(TAG, "Recording display interval: %u seconds", economy_display ? ECONOMY_DISPLAY_SECONDS : DISPLAY_INTERVAL_SECONDS);
        }
        if (action == BOOT_HOLD) {
            if (mobile_is_active() && showing_pairing) {
                require_card(true);
                mobile_stop();
                showing_pairing = false;
                check_card(false);
                require_card(false);
            } else {
                enable_phone_connection();
            }
        }
        if (action == BOOT_TAP) {
            ESP_LOGI(TAG, "BOOT TAP (%s)", showing_pairing ? "phone connection" : "idle");
            showing_pairing = false;
            display_show(SCREEN_STARTING, 0, 0);
            require_card(true);
            check_card(true);
            require_card(false);
            last_action = esp_timer_get_time();
        }
    }
}
