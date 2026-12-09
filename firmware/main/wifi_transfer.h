#pragma once

#include <stdbool.h>
#include "esp_err.h"

enum { WIFI_CREDENTIALS_SIZE = 72 };

esp_err_t wifi_transfer_start(const char *name, char credentials[WIFI_CREDENTIALS_SIZE]);
void wifi_transfer_request_stop(void);
void wifi_transfer_poll(void);
bool wifi_transfer_is_active(void);
