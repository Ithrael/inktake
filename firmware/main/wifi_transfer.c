#include "wifi_transfer.h"
#include "board.h"
#include "display.h"
#include "recorder.h"
#include "storage.h"
#include "esp_event.h"
#include "esp_http_server.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_random.h"
#include "esp_vfs_fat.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define TAG "wifi_transfer"
static httpd_handle_t server;
static esp_netif_t *ap;
static bool initialized;
static atomic_bool closing;
static atomic_bool active;
static atomic_uint last_activity;
static char authorization[40];

static bool authorized(httpd_req_t *request)
{
    char incoming[sizeof(authorization)];
    if (atomic_load(&closing) ||
        httpd_req_get_hdr_value_str(request, "Authorization", incoming, sizeof(incoming)) != ESP_OK)
        return false;
    if (strlen(incoming) != sizeof(authorization) - 1) return false;
    unsigned diff = 0;
    for (size_t i = 0; i < sizeof(authorization) - 1; ++i)
        diff |= (unsigned char)incoming[i] ^ (unsigned char)authorization[i];
    return diff == 0;
}

static esp_err_t send_wav(httpd_req_t *request, const char *id, const char *seq, unsigned long offset)
{
    char path[STORAGE_WAV_PATH], directory[32];
    struct stat info;
    snprintf(directory, sizeof(directory), RECORDINGS_DIR "/%s", id);
    snprintf(path, sizeof(path), "%s/manifest.json", directory);
    if (stat(path, &info) || !S_ISREG(info.st_mode))
        return httpd_resp_send_err(request, HTTPD_404_NOT_FOUND, NULL);
    storage_wav_path(path, directory, (unsigned)strtoul(seq, NULL, 10), storage_manifest_time(path), true);
    FILE *file = fopen(path, "rb");
    if (!file) return httpd_resp_send_err(request, errno == ENOENT ? HTTPD_404_NOT_FOUND : HTTPD_500_INTERNAL_SERVER_ERROR, NULL);

    esp_err_t result;
    unsigned long max_size = 44UL + 2UL * SEGMENT_SECONDS * SAMPLE_RATE;
    if (fstat(fileno(file), &info) || !S_ISREG(info.st_mode) || info.st_size <= 44 || (unsigned long)info.st_size > max_size) {
        result = httpd_resp_send_err(request, HTTPD_500_INTERNAL_SERVER_ERROR, NULL);
    } else if (offset >= (unsigned long)info.st_size || fseek(file, (long)offset, SEEK_SET)) {
        httpd_resp_set_status(request, "416 Range Not Satisfiable");
        result = httpd_resp_sendstr(request, "");
    } else {
        char range[64];
        size_t remaining = (size_t)info.st_size - offset;
        httpd_resp_set_type(request, "audio/wav");
        httpd_resp_set_hdr(request, "Cache-Control", "no-store");
        httpd_resp_set_hdr(request, "Accept-Ranges", "bytes");
        if (offset) {
            snprintf(range, sizeof(range), "bytes %lu-%lu/%lu", offset,
                     (unsigned long)info.st_size - 1, (unsigned long)info.st_size);
            httpd_resp_set_status(request, "206 Partial Content");
            httpd_resp_set_hdr(request, "Content-Range", range);
        }
        static uint8_t buffer[16 * 1024];
        while (remaining && !atomic_load(&closing) && !recorder_cancel_transfer()) {
            size_t count = remaining < sizeof(buffer) ? remaining : sizeof(buffer);
            if (fread(buffer, 1, count, file) != count ||
                httpd_resp_send_chunk(request, (const char *)buffer, count) != ESP_OK) break;
            remaining -= count;
            atomic_store(&last_activity, xTaskGetTickCount());
        }
        result = remaining ? ESP_FAIL : httpd_resp_send_chunk(request, NULL, 0);
    }
    fclose(file);
    return result;
}

static esp_err_t handle_wav(httpd_req_t *request)
{
    if (!authorized(request)) return httpd_resp_send_err(request, HTTPD_403_FORBIDDEN, NULL);
    char query[32], id[9], seq[5], range[32];
    unsigned long offset = 0;
    if (httpd_req_get_url_query_str(request, query, sizeof(query)) != ESP_OK ||
        httpd_query_key_value(query, "id", id, sizeof(id)) != ESP_OK || !storage_valid_session_id(id) ||
        httpd_query_key_value(query, "seg", seq, sizeof(seq)) != ESP_OK || strlen(seq) != 4 ||
        strspn(seq, "0123456789") != 4 || !strcmp(seq, "0000"))
        return httpd_resp_send_err(request, HTTPD_400_BAD_REQUEST, NULL);
    if (httpd_req_get_hdr_value_len(request, "Range")) {
        if (httpd_req_get_hdr_value_str(request, "Range", range, sizeof(range)) != ESP_OK ||
            strncmp(range, "bytes=", 6) || range[6] < '0' || range[6] > '9')
            return httpd_resp_send_err(request, HTTPD_400_BAD_REQUEST, NULL);
        char *end;
        offset = strtoul(range + 6, &end, 10);
        if (strcmp(end, "-")) return httpd_resp_send_err(request, HTTPD_400_BAD_REQUEST, NULL);
    }
    if (!recorder_lock_files()) {
        httpd_resp_set_status(request, "503 Service Unavailable");
        return httpd_resp_sendstr(request, "");
    }
    atomic_store(&last_activity, xTaskGetTickCount());
    sdmmc_card_t *card;
    esp_err_t result;
    display_syncing(true);
    if (board_mount(&card) == ESP_OK) {
        result = send_wav(request, id, seq, offset);
        if (board_unmount(card) != ESP_OK) display_show(SCREEN_CARD_BUSY, 0, 0);
    } else {
        result = httpd_resp_send_err(request, HTTPD_500_INTERNAL_SERVER_ERROR, NULL);
    }
    display_syncing(false);
    recorder_unlock_files();
    return result;
}

static esp_err_t handle_stop(httpd_req_t *request)
{
    if (!authorized(request)) return httpd_resp_send_err(request, HTTPD_403_FORBIDDEN, NULL);
    esp_err_t result = httpd_resp_sendstr(request, "");
    wifi_transfer_request_stop();
    return result;
}

void wifi_transfer_request_stop(void)
{
    atomic_store(&closing, true);
}

static void stop(void)
{
    if (server) {
        wifi_transfer_request_stop();
        httpd_stop(server);
        server = NULL;
        ESP_LOGI(TAG, "Hotspot stopped");
    }
    if (initialized) {
        esp_wifi_stop();
        esp_wifi_deinit();
        initialized = false;
    }
    atomic_store(&active, false);
}

bool wifi_transfer_is_active(void) { return atomic_load(&active); }

void wifi_transfer_poll(void)
{
    if (server && (atomic_load(&closing) || recorder_cancel_transfer() ||
                   xTaskGetTickCount() - atomic_load(&last_activity) >= pdMS_TO_TICKS(120000)))
        stop();
}

esp_err_t wifi_transfer_start(const char *name, char credentials[WIFI_CREDENTIALS_SIZE])
{
    stop();
    if (!ap) {
        esp_err_t result = esp_netif_init();
        if (result != ESP_OK) return result;
        result = esp_event_loop_create_default();
        if (result != ESP_OK && result != ESP_ERR_INVALID_STATE) return result;
        ap = esp_netif_create_default_wifi_ap();
        if (!ap) return ESP_ERR_NO_MEM;
    }
    wifi_init_config_t init = WIFI_INIT_CONFIG_DEFAULT();
    init.nvs_enable = false;
    esp_err_t result = esp_wifi_init(&init);
    if (result != ESP_OK) return result;
    initialized = true;

    wifi_config_t config = {.ap = {.channel = 6, .authmode = WIFI_AUTH_WPA2_PSK, .max_connection = 1}};
    snprintf((char *)config.ap.ssid, sizeof(config.ap.ssid), "%s-%04X", name, (unsigned)(esp_random() & 0xffffU));
    snprintf((char *)config.ap.password, sizeof(config.ap.password), "%08lx%04lx",
             (unsigned long)esp_random(), (unsigned long)(esp_random() & 0xffffU));
    snprintf(authorization, sizeof(authorization), "Bearer %08lx%08lx%08lx%08lx",
             (unsigned long)esp_random(), (unsigned long)esp_random(),
             (unsigned long)esp_random(), (unsigned long)esp_random());
    httpd_config_t http = HTTPD_DEFAULT_CONFIG();
    http.stack_size = 6144;
    http.max_open_sockets = 3;
    http.lru_purge_enable = true;
    http.send_wait_timeout = 2;
    http.recv_wait_timeout = 2;
    const httpd_uri_t wav = {.uri = "/wav", .method = HTTP_GET, .handler = handle_wav};
    const httpd_uri_t finish = {.uri = "/stop", .method = HTTP_POST, .handler = handle_stop};
    atomic_store(&closing, false);
    atomic_store(&last_activity, xTaskGetTickCount());
    if ((result = esp_wifi_set_mode(WIFI_MODE_AP)) != ESP_OK ||
        (result = esp_wifi_set_config(WIFI_IF_AP, &config)) != ESP_OK ||
        (result = esp_wifi_start()) != ESP_OK ||
        (result = httpd_start(&server, &http)) != ESP_OK ||
        (result = httpd_register_uri_handler(server, &wav)) != ESP_OK ||
        (result = httpd_register_uri_handler(server, &finish)) != ESP_OK) {
        stop();
        return result;
    }
    snprintf(credentials, WIFI_CREDENTIALS_SIZE, "%.24s\n%.12s\n%.32s",
             config.ap.ssid, config.ap.password, authorization + 7);
    atomic_store(&active, true);
    ESP_LOGI(TAG, "Hotspot ready");
    return ESP_OK;
}
