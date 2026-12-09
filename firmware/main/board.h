#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "esp_err.h"
#include "sdmmc_cmd.h"

enum { SAMPLE_RATE = 16000, BLOCK_SAMPLES = 512, BOOT_KEY = 0, POWER_KEY = 18 };
void board_init(void);
void board_power_off(void);
void board_work_begin(void);
void board_work_end(void);
int board_battery_mv(void);
uint32_t board_clock_time(void);
bool board_clock_set(uint32_t seconds);
bool board_mic_open(void);
bool board_mic_read(int16_t *mono);
void board_mic_close(void);
esp_err_t board_mount(sdmmc_card_t **card);
esp_err_t board_unmount(sdmmc_card_t *card);
bool board_card_mounted(void);
