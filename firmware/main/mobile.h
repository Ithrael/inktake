#pragma once

#include <stdbool.h>
#include <stdint.h>
#include "esp_err.h"

esp_err_t mobile_start(uint32_t *passcode, unsigned *device_suffix);
void mobile_stop(void);
bool mobile_is_active(void);
bool mobile_pairing_expired(void);
