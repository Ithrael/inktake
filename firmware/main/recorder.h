#pragma once

#include "esp_err.h"
#include <stdbool.h>
#include <stdint.h>

enum { RECORDER_MAX_BATTERY_MINUTES = 10080 };

typedef struct {
    uint64_t storage_free_bytes;
    uint16_t battery_mv;
    uint16_t full_battery_minutes;
    uint32_t storage_seconds;
    bool usb_connected;
    bool storage_known;
    bool recording;
} RecorderStatus;

bool recorder_lock_files(void);
bool recorder_cancel_transfer(void);
void recorder_unlock_files(void);
RecorderStatus recorder_status(void);
void recorder_update_idle_storage(bool known, uint64_t remaining);
esp_err_t recorder_set_full_battery_minutes(uint16_t minutes);
