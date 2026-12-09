#pragma once
#include "esp_err.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { STANDBY_COVER_WIDTH = 200, STANDBY_COVER_HEIGHT = 152,
       STANDBY_COVER_BYTES = STANDBY_COVER_WIDTH * STANDBY_COVER_HEIGHT / 8 };

typedef enum {
    SCREEN_CHECKING, SCREEN_READY, SCREEN_CARD_ERROR, SCREEN_CARD_FULL, SCREEN_LOW_BATTERY,
    SCREEN_RECORDING, SCREEN_SAVING, SCREEN_SAVED, SCREEN_SAVED_FULL, SCREEN_SAVED_LOW,
    SCREEN_INTERRUPTED, SCREEN_CARD_BUSY, SCREEN_RECOVERED, SCREEN_OFF,
    SCREEN_PHONE, SCREEN_SYNCING, SCREEN_STARTING, SCREEN_COUNT
} Screen;

void display_init(void);
void display_show(Screen screen, unsigned value, unsigned marks);
void display_recording_start(uint32_t started);
void display_card_usage(uint64_t total, uint64_t remaining);
void display_power_status(int mv, bool usb_connected);
void display_recording_mode(bool saving_power);
void display_syncing(bool syncing);
bool display_standby_cover_supported(void);
bool display_has_standby_cover(void);
bool display_read_standby_cover(size_t offset, uint8_t *data, size_t count);
esp_err_t display_save_standby_cover(const uint8_t *bitmap);
void display_resources_changed(void);
void display_standby_after_save(void);
bool display_pause_if_idle(void);
void display_resume(void);
void display_power_down(void);
