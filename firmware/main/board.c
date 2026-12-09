#include "board.h"
#include "driver/gpio.h"
#include "driver/i2c_master.h"
#include "driver/i2s_std.h"
#include "driver/sdmmc_host.h"
#include "esp_adc/adc_cali_scheme.h"
#include "esp_adc/adc_oneshot.h"
#include "esp_codec_dev.h"
#include "esp_codec_dev_defaults.h"
#include "esp_pm.h"
#include "esp_vfs_fat.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>

enum { RTC_ADDRESS = 0x51, RTC_RAM = 0x03, RTC_SYNCED = 0xa5, RTC_TIMEOUT_MS = 30, AUDIO_POWER = 42 };

static esp_codec_dev_handle_t mic;
static es8311_codec_cfg_t mic_config;
static const audio_codec_if_t *mic_codec;
static const audio_codec_data_if_t *mic_data;
static i2s_chan_handle_t rx;
static atomic_uint dma_overflows;
static unsigned session_overflows;
static adc_oneshot_unit_handle_t battery_adc;
static adc_cali_handle_t battery_calibration;
static i2c_master_dev_handle_t rtc;
static esp_pm_lock_handle_t work_clock;
static atomic_bool card_mounted;
static const i2s_std_gpio_config_t mic_pins = {
    .mclk = 14, .bclk = 15, .ws = 38, .din = 16, .dout = I2S_GPIO_UNUSED,
};

static bool overflow(i2s_chan_handle_t channel, i2s_event_data_t *event, void *ctx)
{
    atomic_fetch_add_explicit(&dma_overflows, 1, memory_order_relaxed);
    return false;
}

static void output(gpio_num_t pin, int level)
{
    ESP_ERROR_CHECK(gpio_set_level(pin, level));
    ESP_ERROR_CHECK(gpio_set_direction(pin, GPIO_MODE_OUTPUT));
}

static void release_mic_pins(void)
{
    const gpio_num_t pins[] = {mic_pins.mclk, mic_pins.bclk, mic_pins.ws, mic_pins.din};
    for (unsigned i = 0; i < sizeof(pins) / sizeof(pins[0]); ++i) {
        gpio_reset_pin(pins[i]);
        gpio_set_pull_mode(pins[i], GPIO_FLOATING);
    }
}

void board_init(void)
{
    // The RTC and on-card timestamps use UTC, including conversions with mktime.
    setenv("TZ", "UTC0", 1);
    tzset();
    const esp_pm_config_t pm = {.max_freq_mhz = CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ, .min_freq_mhz = 40};
    ESP_ERROR_CHECK(esp_pm_configure(&pm));
    ESP_ERROR_CHECK(esp_pm_lock_create(ESP_PM_CPU_FREQ_MAX, 0, "audio_sd", &work_clock));
    output(17, 1); // 电池供电保持
    output(46, 0); // 关闭扬声器功放
    output(AUDIO_POWER, 1); // 音频电源仅在录音时打开（低电平使能）
    output(6, 1);  // 墨水屏只在刷新时通电
    const gpio_config_t keys = {.pin_bit_mask = (1ULL << BOOT_KEY) | (1ULL << POWER_KEY),
        .mode = GPIO_MODE_INPUT, .pull_up_en = GPIO_PULLUP_ENABLE};
    ESP_ERROR_CHECK(gpio_config(&keys));
    const adc_oneshot_unit_init_cfg_t adc = {.unit_id = ADC_UNIT_1};
    const adc_oneshot_chan_cfg_t adc_channel = {.atten = ADC_ATTEN_DB_12, .bitwidth = ADC_BITWIDTH_DEFAULT};
    const adc_cali_curve_fitting_config_t calibration = {.unit_id = ADC_UNIT_1, .chan = ADC_CHANNEL_3,
        .atten = ADC_ATTEN_DB_12, .bitwidth = ADC_BITWIDTH_DEFAULT};
    if (adc_oneshot_new_unit(&adc, &battery_adc) == ESP_OK &&
        adc_oneshot_config_channel(battery_adc, ADC_CHANNEL_3, &adc_channel) == ESP_OK)
        adc_cali_create_scheme_curve_fitting(&calibration, &battery_calibration);
    vTaskDelay(pdMS_TO_TICKS(30));

    i2c_master_bus_handle_t bus;
    const i2c_master_bus_config_t i2c = {.i2c_port = I2C_NUM_0, .sda_io_num = 47,
        .scl_io_num = 48, .clk_source = I2C_CLK_SRC_DEFAULT, .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = true};
    ESP_ERROR_CHECK(i2c_new_master_bus(&i2c, &bus));
    const i2c_device_config_t rtc_config = {.dev_addr_length = I2C_ADDR_BIT_LEN_7,
        .device_address = RTC_ADDRESS, .scl_speed_hz = 100000};
    i2c_master_bus_add_device(bus, &rtc_config, &rtc);
    i2s_chan_config_t chan = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_0, I2S_ROLE_MASTER);
    ESP_ERROR_CHECK(i2s_new_channel(&chan, NULL, &rx));
    const i2s_std_config_t std = {.clk_cfg = I2S_STD_CLK_DEFAULT_CONFIG(SAMPLE_RATE),
        .slot_cfg = I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_STEREO),
        .gpio_cfg = mic_pins};
    ESP_ERROR_CHECK(i2s_channel_init_std_mode(rx, &std));
    release_mic_pins(); // Prevent the signal pins from feeding the powered-off audio rail.
    const i2s_event_callbacks_t callbacks = {.on_recv_q_ovf = overflow};
    ESP_ERROR_CHECK(i2s_channel_register_event_callback(rx, &callbacks, NULL));
    audio_codec_i2c_cfg_t ctrl = {.port = 0, .addr = ES8311_CODEC_DEFAULT_ADDR, .bus_handle = bus};
    audio_codec_i2s_cfg_t audio = {.port = 0, .rx_handle = rx};
    mic_config = (es8311_codec_cfg_t){.ctrl_if = audio_codec_new_i2c_ctrl(&ctrl),
        .gpio_if = audio_codec_new_gpio(), .codec_mode = ESP_CODEC_DEV_WORK_MODE_ADC,
        .pa_pin = -1, .use_mclk = true, .no_dac_ref = true};
    mic_data = audio_codec_new_i2s_data(&audio);
    ESP_ERROR_CHECK(mic_config.ctrl_if && mic_config.gpio_if && mic_data ? ESP_OK : ESP_ERR_NO_MEM);
}

void board_work_begin(void) { ESP_ERROR_CHECK(esp_pm_lock_acquire(work_clock)); }
void board_work_end(void) { ESP_ERROR_CHECK(esp_pm_lock_release(work_clock)); }

static int from_bcd(uint8_t value) { return 10 * (value >> 4) + (value & 0x0f); }
static uint8_t to_bcd(int value) { return ((value / 10) << 4) | (value % 10); }

uint32_t board_clock_time(void)
{
    uint8_t start = 0, registers[11];
    if (!rtc || i2c_master_transmit_receive(rtc, &start, 1, registers, sizeof(registers), RTC_TIMEOUT_MS) != ESP_OK ||
        (registers[0] & 0x22) || registers[RTC_RAM] != RTC_SYNCED || (registers[4] & 0x80)) return 0;
    struct tm utc = {.tm_sec = from_bcd(registers[4] & 0x7f), .tm_min = from_bcd(registers[5] & 0x7f),
        .tm_hour = from_bcd(registers[6] & 0x3f), .tm_mday = from_bcd(registers[7] & 0x3f),
        .tm_mon = from_bcd(registers[9] & 0x1f) - 1, .tm_year = 100 + from_bcd(registers[10])};
    if (utc.tm_sec > 59 || utc.tm_min > 59 || utc.tm_hour > 23 || utc.tm_mday < 1 || utc.tm_mday > 31 ||
        utc.tm_mon < 0 || utc.tm_mon > 11 || utc.tm_year < 124 || utc.tm_year > 199) return 0;
    return (uint32_t)mktime(&utc);
}

bool board_clock_set(uint32_t seconds)
{
    time_t epoch = seconds;
    struct tm utc;
    if (!rtc || !gmtime_r(&epoch, &utc) || utc.tm_year < 124 || utc.tm_year > 199) return false;
    uint32_t current = board_clock_time();
    if (current && llabs((int64_t)current - seconds) <= 2) return true;

    uint8_t address = 0, control;
    if (i2c_master_transmit_receive(rtc, &address, 1, &control, 1, RTC_TIMEOUT_MS) != ESP_OK) return false;
    const uint8_t mode[] = {0, control & 0x01}; // Keep the crystal load and select running 24-hour mode.
    // Write seconds through years together. Mark the clock valid only after the write succeeds.
    const uint8_t date[] = {RTC_RAM, 0, to_bcd(utc.tm_sec), to_bcd(utc.tm_min), to_bcd(utc.tm_hour),
        to_bcd(utc.tm_mday), utc.tm_wday, to_bcd(utc.tm_mon + 1), to_bcd(utc.tm_year - 100)};
    const uint8_t synced[] = {RTC_RAM, RTC_SYNCED};
    return i2c_master_transmit(rtc, mode, sizeof(mode), RTC_TIMEOUT_MS) == ESP_OK &&
           i2c_master_transmit(rtc, date, sizeof(date), RTC_TIMEOUT_MS) == ESP_OK &&
           i2c_master_transmit(rtc, synced, sizeof(synced), RTC_TIMEOUT_MS) == ESP_OK &&
           board_clock_time() != 0;
}

bool board_mic_open(void)
{
    gpio_set_level(AUDIO_POWER, 0);
    vTaskDelay(pdMS_TO_TICKS(30));
    if (i2s_channel_reconfig_std_gpio(rx, &mic_pins) != ESP_OK) {
        board_mic_close();
        return false;
    }
    // Power was removed after the previous recording. Restore the codec registers before opening I2S.
    mic_codec = es8311_codec_new(&mic_config);
    esp_codec_dev_cfg_t dev = {.dev_type = ESP_CODEC_DEV_TYPE_IN, .codec_if = mic_codec, .data_if = mic_data};
    if (mic_codec) mic = esp_codec_dev_new(&dev);
    esp_codec_dev_sample_info_t format = {.bits_per_sample = 16, .channel = 2, .sample_rate = SAMPLE_RATE};
    if (!mic || esp_codec_dev_open(mic, &format) != ESP_CODEC_DEV_OK ||
        esp_codec_dev_set_in_gain(mic, 24.0f) != ESP_CODEC_DEV_OK) {
        board_mic_close();
        return false;
    }
    // 只采纳编解码器和增益就绪后的样本，丢弃启动阶段的 DMA 积存。
    int16_t discard[128];
    size_t bytes;
    do {
        bytes = 0;
        i2s_channel_read(rx, discard, sizeof(discard), &bytes, 0);
    } while (bytes == sizeof(discard));
    session_overflows = atomic_load(&dma_overflows);
    return true;
}

bool board_mic_read(int16_t *mono)
{
    static int16_t stereo[BLOCK_SAMPLES * 2];
    size_t bytes = 0;
    if (i2s_channel_read(rx, stereo, sizeof(stereo), &bytes, 500) != ESP_OK ||
        bytes != sizeof(stereo) || atomic_load(&dma_overflows) != session_overflows) return false;
    // ES8311 把麦克风 ADC 放在左槽，右槽不写入 WAV。
    for (size_t i = 0; i < BLOCK_SAMPLES; ++i) mono[i] = stereo[2*i];
    return true;
}

void board_mic_close(void)
{
    esp_codec_dev_delete(mic);
    if (mic_codec) audio_codec_delete_codec_if(mic_codec);
    mic = NULL;
    mic_codec = NULL;
    release_mic_pins();
    gpio_set_level(AUDIO_POWER, 1);
}

void board_power_off(void)
{
    gpio_set_level(AUDIO_POWER, 1);
    gpio_set_level(17, 0);
}

int board_battery_mv(void)
{
    if (!battery_calibration) return 0;
    int sum = 0;
    for (int i = 0; i < 8; ++i) {
        int raw, mv;
        if (adc_oneshot_read(battery_adc, ADC_CHANNEL_3, &raw) != ESP_OK ||
            adc_cali_raw_to_voltage(battery_calibration, raw, &mv) != ESP_OK) return 0;
        sum += mv;
    }
    int battery = sum / 4; // GPIO4 上的对半分压换算回电池端
    return battery >= 2500 && battery <= 4600 ? battery : 0;
}

esp_err_t board_mount(sdmmc_card_t **card)
{
    sdmmc_host_t host = SDMMC_HOST_DEFAULT();
    sdmmc_slot_config_t slot = SDMMC_SLOT_CONFIG_DEFAULT();
    slot.width = 1;
    slot.clk = 39;
    slot.cmd = 41;
    slot.d0 = 40;
    const esp_vfs_fat_sdmmc_mount_config_t mount = {.format_if_mount_failed = false, .max_files = 3};
    esp_err_t result = esp_vfs_fat_sdmmc_mount("/sd", &host, &slot, &mount, card);
    if (result == ESP_OK) atomic_store(&card_mounted, true);
    return result;
}

esp_err_t board_unmount(sdmmc_card_t *card)
{
    esp_err_t result = esp_vfs_fat_sdcard_unmount("/sd", card);
    if (result == ESP_OK) atomic_store(&card_mounted, false);
    return result;
}

bool board_card_mounted(void) { return atomic_load(&card_mounted); }
