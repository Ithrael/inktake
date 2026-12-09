#include "mobile.h"
#include "board.h"
#include "display.h"
#include "recorder.h"
#include "storage.h"
#include "wifi_transfer.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_random.h"
#include "esp_vfs_fat.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "host/ble_hs.h"
#include "host/ble_sm.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "nvs_flash.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include "host/util/util.h"
#include <dirent.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

#define TAG "mobile"
#define PAIRING_IDLE_MS 90000
#define COVER_CHUNK_BYTES 160
#define LUYIN_UUID(id) BLE_UUID128_INIT(id, 0x59, 0x55, 0x4c, 0x52, 0x26, 0x1f, 0xa7, \
                                       0x23, 0x4b, 0xd7, 0x10, 0x51, 0x7e, 0xa7, 0x78)

// Each command receives data notifications followed by a single completion or error.
enum {
    LIST = 1, MANIFEST, WAV, LIST_DATED, SYNC_CLOCK, WIFI_START, WIFI_STOP, MARKS, DEVICE_STATUS,
    COVER_CHUNK, COVER_COMMIT, COVER_CLEAR, COVER_READ, DEVICE_RESOURCES, BATTERY_RUNTIME,
    LIST_TITLED, RENAME_RECORDING, DELETE_RECORDING
};
enum { DATA, DONE, ERROR };
enum { OK, BUSY, CARD_ERROR, NOT_FOUND, BAD_OFFSET, INTERRUPTED, CLOCK_ERROR, WIFI_ERROR, COVER_ERROR, RUNTIME_ERROR };
typedef struct {
    unsigned generation;
    uint16_t connection;
    uint8_t command;
    unsigned seq;
    uint32_t offset;
    uint32_t phone_time;
    uint16_t full_battery_minutes;
    char id[9];
    char title[STORAGE_TITLE_BYTES + 1];
    uint8_t cover_size;
    uint8_t cover_data[COVER_CHUNK_BYTES];
} Request;

static const ble_uuid128_t service_uuid = LUYIN_UUID(1);
static const ble_uuid128_t request_uuid = LUYIN_UUID(2);
static const ble_uuid128_t output_uuid = LUYIN_UUID(3);
static QueueHandle_t requests;
static SemaphoreHandle_t network_stopped;
static uint16_t output_handle;
static atomic_uint connection = BLE_HS_CONN_HANDLE_NONE;
static atomic_uint generation, pairing_code;
static atomic_uint advertising_since;
static atomic_bool enabled, synced, subscribed, working;
static bool initialized;
static uint8_t address_type;
static char name[16];
static unsigned suffix;

void ble_store_config_init(void);

static bool live(const Request *request)
{
    return atomic_load(&enabled) && atomic_load(&subscribed) &&
           atomic_load(&connection) == request->connection &&
           atomic_load(&generation) == request->generation;
}

static bool notify(const Request *request, const uint8_t *bytes, size_t count, bool data)
{
    for (int attempt = 0; attempt < 200 && live(request); ++attempt) {
        if (data && recorder_cancel_transfer()) return false;
        struct os_mbuf *packet = ble_hs_mbuf_from_flat(bytes, count);
        int err = packet ? ble_gatts_notify_custom(request->connection, output_handle, packet) : BLE_HS_ENOMEM;
        if (!err) return true;
        if (err != BLE_HS_ENOMEM && err != BLE_HS_EBUSY && err != BLE_HS_EAGAIN) break;
        vTaskDelay(1);
    }
    return false;
}

static int list_recordings(const Request *request)
{
    bool titled = request->command == LIST_TITLED;
    bool dated = titled || request->command == LIST_DATED;
    DIR *directory = opendir(RECORDINGS_DIR);
    if (!directory) return errno == ENOENT ? OK : CARD_ERROR;
    int status = OK;
    for (;;) {
        if (!live(request) || recorder_cancel_transfer()) {
            status = INTERRUPTED;
            break;
        }
        errno = 0;
        struct dirent *entry = readdir(directory);
        if (!entry) {
            if (errno) status = CARD_ERROR;
            break;
        }
        if (!storage_valid_session_id(entry->d_name)) continue;
        char path[48], recording[32];
        struct stat info;
        snprintf(recording, sizeof(recording), RECORDINGS_DIR "/%.8s", entry->d_name);
        snprintf(path, sizeof(path), "%s/manifest.json", recording);
        if (stat(path, &info) || !S_ISREG(info.st_mode)) continue;
        uint8_t packet[14] = {DATA};
        memcpy(packet + 1, entry->d_name, 8);
        if (dated) {
            uint32_t started = storage_manifest_time(path);
            for (unsigned i = 0; i < 4; ++i) packet[9 + i] = (uint8_t)(started >> (8 * i));
        }
        char title[STORAGE_TITLE_BYTES + 1];
        unsigned length = titled ? storage_read_title(recording, title) : 0;
        packet[13] = length;
        if (!notify(request, packet, titled ? 14 : dated ? 13 : 9, true)) {
            status = INTERRUPTED;
            break;
        }
        for (unsigned offset = 0; offset < length;) {
            uint8_t chunk[20] = {DATA};
            unsigned count = length - offset;
            if (count > sizeof(chunk) - 1) count = sizeof(chunk) - 1;
            memcpy(chunk + 1, title + offset, count);
            if (!notify(request, chunk, count + 1, true)) { status = INTERRUPTED; break; }
            offset += count;
        }
        if (status != OK) break;
    }
    closedir(directory);
    return status;
}

static int send_recording(const Request *request)
{
    char path[STORAGE_WAV_PATH], directory[32];
    struct stat info;
    snprintf(directory, sizeof(directory), RECORDINGS_DIR "/%s", request->id);
    snprintf(path, sizeof(path), "%s/manifest.json", directory);
    if (stat(path, &info) || !S_ISREG(info.st_mode)) return NOT_FOUND;
    if (request->command == WAV)
        storage_wav_path(path, directory, request->seq, storage_manifest_time(path), true);
    else if (request->command == MARKS)
        snprintf(path, sizeof(path), RECORDINGS_DIR "/%s/MARKS.TSV", request->id);

    FILE *file = fopen(path, "rb");
    if (!file && request->command == MARKS && errno == ENOENT) return OK;
    if (!file) return errno == ENOENT ? NOT_FOUND : CARD_ERROR;
    int status = OK;
    long max_size = request->command == WAV ? 44L + 2L * SEGMENT_SECONDS * SAMPLE_RATE : 1500000L;
    if (fstat(fileno(file), &info) || !S_ISREG(info.st_mode) || info.st_size < 0 || info.st_size > max_size) {
        status = CARD_ERROR;
    } else if (request->offset > (uint32_t)info.st_size || fseek(file, (long)request->offset, SEEK_SET)) {
        status = BAD_OFFSET;
    } else {
        uint8_t buffer[4096], packet[514] = {DATA};
        size_t remaining = (size_t)info.st_size - request->offset;
        uint16_t mtu = ble_att_mtu(request->connection);
        size_t payload = mtu > 4 ? mtu - 4 : 19;
        if (payload > sizeof(packet) - 1) payload = sizeof(packet) - 1;
        while (remaining && status == OK) {
            size_t count = remaining < sizeof(buffer) ? remaining : sizeof(buffer);
            if (!live(request) || recorder_cancel_transfer()) {
                status = INTERRUPTED;
            } else if (fread(buffer, 1, count, file) != count) {
                status = CARD_ERROR;
            } else {
                for (size_t offset = 0; offset < count; offset += payload) {
                    size_t take = count - offset < payload ? count - offset : payload;
                    memcpy(packet + 1, buffer + offset, take);
                    if (!notify(request, packet, take + 1, true)) {
                        status = INTERRUPTED;
                        break;
                    }
                }
            }
            remaining -= count;
        }
    }
    fclose(file);
    return status;
}

static int rename_recording(const Request *request)
{
    char directory[32], manifest[48];
    struct stat info;
    snprintf(directory, sizeof(directory), RECORDINGS_DIR "/%s", request->id);
    snprintf(manifest, sizeof(manifest), "%s/manifest.json", directory);
    if (stat(manifest, &info)) return errno == ENOENT ? NOT_FOUND : CARD_ERROR;
    if (!S_ISREG(info.st_mode)) return NOT_FOUND;
    return storage_rename_recording(directory, request->title) ? OK : CARD_ERROR;
}

static void refresh_storage_usage(void)
{
    uint64_t total = 0, remaining = 0;
    bool known = esp_vfs_fat_info("/sd", &total, &remaining) == ESP_OK;
    recorder_update_idle_storage(known, remaining);
    display_card_usage(known ? total : 0, remaining);
}

static int start_hotspot(const Request *request)
{
    char credentials[WIFI_CREDENTIALS_SIZE];
    esp_err_t result = wifi_transfer_start(name, credentials);
    if (result != ESP_OK) {
        ESP_LOGW(TAG, "Cannot start hotspot: %s", esp_err_to_name(result));
        return WIFI_ERROR;
    }
    uint8_t packet[20] = {DATA};
    size_t length = strlen(credentials);
    for (size_t offset = 0; offset < length;) {
        size_t count = length - offset;
        if (count > sizeof(packet) - 1) count = sizeof(packet) - 1;
        memcpy(packet + 1, credentials + offset, count);
        if (!notify(request, packet, count + 1, true)) {
            wifi_transfer_request_stop();
            return INTERRUPTED;
        }
        offset += count;
    }
    return OK;
}

static int send_device_status(const Request *request)
{
    RecorderStatus status = recorder_status();
    bool extended = request->command == DEVICE_RESOURCES;
    uint8_t flags = (status.usb_connected ? 1 : 0) | (status.storage_known ? 2 : 0) | (status.recording ? 4 : 0);
    if (display_standby_cover_supported()) flags |= 8;
    if (display_has_standby_cover()) flags |= 16;
    uint8_t packet[19] = {DATA, extended ? 2 : 1, flags, (uint8_t)status.battery_mv, (uint8_t)(status.battery_mv >> 8)};
    for (unsigned i = 0; i < 4; ++i) packet[5 + i] = (uint8_t)(status.storage_seconds >> (i * 8));
    for (unsigned i = 0; i < 8; ++i) packet[9 + i] = (uint8_t)(status.storage_free_bytes >> (i * 8));
    packet[17] = (uint8_t)status.full_battery_minutes;
    packet[18] = (uint8_t)(status.full_battery_minutes >> 8);
    return notify(request, packet, extended ? sizeof(packet) : 9, false) ? OK : INTERRUPTED;
}

static int send_cover(const Request *request)
{
    if (!display_has_standby_cover()) return OK;
    uint8_t packet[COVER_CHUNK_BYTES + 1] = {DATA};
    const uint16_t mtu = ble_att_mtu(request->connection);
    size_t payload = mtu > 4 ? mtu - 4 : 19;
    if (payload > COVER_CHUNK_BYTES) payload = COVER_CHUNK_BYTES;
    for (size_t offset = 0; offset < STANDBY_COVER_BYTES; offset += payload) {
        size_t count = STANDBY_COVER_BYTES - offset;
        if (count > payload) count = payload;
        if (!display_read_standby_cover(offset, packet + 1, count)) return COVER_ERROR;
        if (!notify(request, packet, count + 1, true)) return INTERRUPTED;
    }
    return OK;
}

static int update_cover(const Request *request)
{
    // Commit only a complete image from the same BLE connection. Reconnects start at offset zero.
    static uint8_t bitmap[STANDBY_COVER_BYTES];
    static size_t received;
    static unsigned owner;
    if (!display_standby_cover_supported()) return COVER_ERROR;
    if (wifi_transfer_is_active() || recorder_cancel_transfer()) return BUSY;
    if (request->command == COVER_CHUNK) {
        if (!request->offset) {
            owner = request->generation;
            received = 0;
        }
        if (owner != request->generation || received != request->offset) return COVER_ERROR;
        memcpy(bitmap + received, request->cover_data, request->cover_size);
        received += request->cover_size;
        return OK;
    }
    bool clear = request->command == COVER_CLEAR;
    if (!clear && (owner != request->generation || received != sizeof(bitmap))) return COVER_ERROR;
    if (!live(request)) return INTERRUPTED;
    esp_err_t err = display_save_standby_cover(clear ? NULL : bitmap);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "Standby cover storage: %s", esp_err_to_name(err));
        return COVER_ERROR;
    }
    received = 0;
    return OK;
}

static void transfer_task(void *arg)
{
    Request request;
    while (atomic_load(&enabled)) {
        wifi_transfer_poll();
        TickType_t wait = wifi_transfer_is_active() ? pdMS_TO_TICKS(500) : portMAX_DELAY;
        if (xQueueReceive(requests, &request, wait) != pdTRUE) continue;
        if (!atomic_load(&enabled)) break;
        int status = BUSY;
        if (live(&request) && (request.command == DEVICE_STATUS || request.command == DEVICE_RESOURCES)) {
            status = send_device_status(&request);
        } else if (live(&request) && request.command == WIFI_STOP) {
            wifi_transfer_request_stop();
            status = OK;
        } else if (live(&request) && recorder_lock_files()) {
            if (request.command == SYNC_CLOCK) {
                status = board_clock_set(request.phone_time) ? OK : CLOCK_ERROR;
                ESP_LOGI(TAG, "Recording clock %s", status == OK ? "synchronized" : "could not synchronize");
            } else if (request.command == WIFI_START) {
                status = start_hotspot(&request);
            } else if (request.command == COVER_READ) {
                status = send_cover(&request);
            } else if (request.command == BATTERY_RUNTIME) {
                status = recorder_set_full_battery_minutes(request.full_battery_minutes) == ESP_OK ? OK : RUNTIME_ERROR;
            } else if (request.command >= COVER_CHUNK && request.command <= COVER_CLEAR) {
                status = update_cover(&request);
            } else {
                sdmmc_card_t *card;
                status = CARD_ERROR;
                if (request.command == WAV) display_syncing(true);
                if (board_mount(&card) == ESP_OK) {
                    if (request.command == LIST || request.command == LIST_DATED || request.command == LIST_TITLED) {
                        refresh_storage_usage();
                        status = list_recordings(&request);
                    } else if (request.command == RENAME_RECORDING || request.command == DELETE_RECORDING) {
                        if (wifi_transfer_is_active() || recorder_cancel_transfer()) status = BUSY;
                        else if (!live(&request)) status = INTERRUPTED;
                        else if (request.command == RENAME_RECORDING) status = rename_recording(&request);
                        else {
                            status = storage_delete_recording(request.id) ? OK : CARD_ERROR;
                            refresh_storage_usage();
                        }
                    } else {
                        status = send_recording(&request);
                    }
                    if (board_unmount(card) != ESP_OK) {
                        status = CARD_ERROR;
                        display_show(SCREEN_CARD_BUSY, 0, 0);
                    }
                } else recorder_update_idle_storage(false, 0);
                if (request.command == WAV) display_syncing(false);
            }
            recorder_unlock_files();
        }
        atomic_store(&working, false);
        uint8_t result[] = {status == OK ? DONE : ERROR, status};
        if (live(&request)) {
            if (notify(&request, result, status == OK ? 1 : 2, false)) continue;
            ble_gap_terminate(request.connection, BLE_ERR_REM_USER_CONN_TERM);
        }
        if (request.command == WIFI_START && status == OK) wifi_transfer_request_stop();
    }
    wifi_transfer_request_stop();
    wifi_transfer_poll();
    xSemaphoreGive(network_stopped);
    vTaskDelete(NULL);
}

static int receive_request(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *ctx, void *arg)
{
    uint8_t bytes[COVER_CHUNK_BYTES + 3];
    uint16_t count = OS_MBUF_PKTLEN(ctx->om);
    if (!count || count > sizeof(bytes) || ble_hs_mbuf_to_flat(ctx->om, bytes, count, NULL))
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;

    Request request = {.command = bytes[0], .connection = conn, .generation = atomic_load(&generation)};
    if ((request.command == LIST || request.command == LIST_DATED || request.command == LIST_TITLED ||
         request.command == WIFI_START || request.command == WIFI_STOP || request.command == DEVICE_STATUS ||
         request.command == COVER_COMMIT || request.command == COVER_CLEAR || request.command == COVER_READ ||
         request.command == DEVICE_RESOURCES) && count == 1) {
        // No parameters.
    } else if (request.command == BATTERY_RUNTIME && count == 3) {
        request.full_battery_minutes = bytes[1] | ((unsigned)bytes[2] << 8);
        if (!request.full_battery_minutes || request.full_battery_minutes > RECORDER_MAX_BATTERY_MINUTES)
            return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
    } else if (request.command == COVER_CHUNK && count > 3) {
        request.offset = bytes[1] | ((unsigned)bytes[2] << 8);
        request.cover_size = count - 3;
        if (request.offset + request.cover_size > STANDBY_COVER_BYTES) return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
        memcpy(request.cover_data, bytes + 3, request.cover_size);
    } else if (request.command == SYNC_CLOCK && count == 5) {
        for (unsigned i = 0; i < 4; ++i) request.phone_time |= (uint32_t)bytes[i + 1] << (8 * i);
    } else if (((request.command == MANIFEST || request.command == MARKS || request.command == DELETE_RECORDING) && count == 9) ||
               (request.command == RENAME_RECORDING && count > 9 && count <= 9 + STORAGE_TITLE_BYTES) ||
               (request.command == WAV && count == 15)) {
        memcpy(request.id, bytes + 1, 8);
        if (!storage_valid_session_id(request.id)) return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
        if (request.command == RENAME_RECORDING) {
            for (unsigned i = 9; i < count; ++i) {
                if (bytes[i] < 32 || bytes[i] == 127) return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
            }
            memcpy(request.title, bytes + 9, count - 9);
        } else if (request.command == WAV) {
            request.seq = bytes[9] | ((unsigned)bytes[10] << 8);
            request.offset = bytes[11] | ((uint32_t)bytes[12] << 8) |
                             ((uint32_t)bytes[13] << 16) | ((uint32_t)bytes[14] << 24);
            if (request.seq < 1 || request.seq > 9999) return BLE_ATT_ERR_VALUE_NOT_ALLOWED;
        }
    } else {
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    }
    struct ble_gap_conn_desc desc;
    if (!live(&request) || ble_gap_conn_find(conn, &desc) || !desc.sec_state.encrypted || !desc.sec_state.authenticated)
        return BLE_ATT_ERR_INSUFFICIENT_AUTHEN;
    if (atomic_exchange(&working, true)) return BLE_ATT_ERR_INSUFFICIENT_RES;
    if (xQueueSend(requests, &request, 0) != pdTRUE) {
        atomic_store(&working, false);
        return BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    return 0;
}

static int output_access(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *ctx, void *arg)
{
    return BLE_ATT_ERR_READ_NOT_PERMITTED;
}

static const struct ble_gatt_svc_def services[] = {
    {.type = BLE_GATT_SVC_TYPE_PRIMARY, .uuid = &service_uuid.u,
     .characteristics = (const struct ble_gatt_chr_def[]) {
        {.uuid = &request_uuid.u, .access_cb = receive_request,
         .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_ENC | BLE_GATT_CHR_F_WRITE_AUTHEN},
        {.uuid = &output_uuid.u, .access_cb = output_access,
         .flags = BLE_GATT_CHR_F_NOTIFY, .val_handle = &output_handle},
        {0},
     }},
    {0},
};

static int advertise(void);

static int gap_event(struct ble_gap_event *event, void *arg)
{
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status) {
            advertise();
        } else {
            atomic_store(&connection, event->connect.conn_handle);
            atomic_fetch_add(&generation, 1);
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        atomic_store(&subscribed, false);
        atomic_store(&advertising_since, xTaskGetTickCount());
        atomic_store(&connection, BLE_HS_CONN_HANDLE_NONE);
        atomic_fetch_add(&generation, 1);
        advertise();
        break;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.attr_handle == output_handle)
            atomic_store(&subscribed, event->subscribe.cur_notify);
        break;
    case BLE_GAP_EVENT_PASSKEY_ACTION:
        if (event->passkey.params.action == BLE_SM_IOACT_DISP) {
            struct ble_sm_io code = {.action = BLE_SM_IOACT_DISP, .passkey = atomic_load(&pairing_code)};
            return ble_sm_inject_io(event->passkey.conn_handle, &code);
        }
        return BLE_HS_EINVAL;
    case BLE_GAP_EVENT_REPEAT_PAIRING: {
        struct ble_gap_conn_desc desc;
        if (ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc)) return BLE_GAP_REPEAT_PAIRING_IGNORE;
        ble_store_util_delete_peer(&desc.peer_id_addr);
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    }
    case BLE_GAP_EVENT_ADV_COMPLETE:
        advertise();
        break;
    default:
        break;
    }
    return 0;
}

static int advertise(void)
{
    if (!atomic_load(&enabled) || atomic_load(&connection) != BLE_HS_CONN_HANDLE_NONE ||
        ble_gap_adv_active()) return 0;
    struct ble_hs_adv_fields fields = {.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP,
        .uuids128 = &service_uuid, .num_uuids128 = 1, .uuids128_is_complete = 1};
    struct ble_hs_adv_fields response = {
        .name = (const uint8_t *)name, .name_len = strlen(name), .name_is_complete = 1};
    int err = ble_gap_adv_set_fields(&fields);
    if (!err) err = ble_gap_adv_rsp_set_fields(&response);
    struct ble_gap_adv_params parameters = {.conn_mode = BLE_GAP_CONN_MODE_UND, .disc_mode = BLE_GAP_DISC_MODE_GEN};
    if (!err) err = ble_gap_adv_start(address_type, NULL, BLE_HS_FOREVER, &parameters, gap_event, NULL);
    if (err) ESP_LOGE(TAG, "BLE advertisement: %d", err);
    else ESP_LOGI(TAG, "BLE ready: %s", name);
    return err;
}

static void sync_host(void)
{
    if (!ble_hs_util_ensure_addr(0) && !ble_hs_id_infer_auto(0, &address_type)) {
        atomic_store(&synced, true);
        advertise();
    }
}

static void reset_host(int reason)
{
    atomic_store(&synced, false);
    atomic_store(&subscribed, false);
    atomic_store(&advertising_since, xTaskGetTickCount());
    atomic_store(&connection, BLE_HS_CONN_HANDLE_NONE);
    atomic_fetch_add(&generation, 1);
}

static void host_task(void *arg)
{
    nimble_port_run();
    xSemaphoreGive(network_stopped);
    vTaskSuspend(NULL); // The caller joins the host task before deinitializing NimBLE.
}

static esp_err_t initialize(void)
{
    esp_err_t err = nvs_flash_init();
    if (err != ESP_OK) return err;
    uint8_t mac[6];
    if ((err = esp_read_mac(mac, ESP_MAC_BT)) != ESP_OK) return err;
    suffix = ((unsigned)mac[4] << 8) | mac[5];
    snprintf(name, sizeof(name), "Luyin-%04X", suffix);
    if ((err = nimble_port_init()) != ESP_OK) return err;
    ble_hs_cfg.sync_cb = sync_host;
    ble_hs_cfg.reset_cb = reset_host;
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_DISP_ONLY;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_store_config_init();
    ble_svc_gap_init();
    ble_svc_gatt_init();
    if (ble_svc_gap_device_name_set(name) || ble_gatts_count_cfg(services) || ble_gatts_add_svcs(services)) {
        nimble_port_deinit();
        return ESP_FAIL;
    }
    requests = xQueueCreate(1, sizeof(Request));
    network_stopped = xSemaphoreCreateBinary();
    if (!requests || !network_stopped || xTaskCreate(transfer_task, "ble_files", 8192, NULL, 3, NULL) != pdPASS) {
        if (requests) vQueueDelete(requests);
        if (network_stopped) vSemaphoreDelete(network_stopped);
        nimble_port_deinit();
        return ESP_ERR_NO_MEM;
    }
    initialized = true;
    nimble_port_freertos_init(host_task);
    return ESP_OK;
}

esp_err_t mobile_start(uint32_t *passcode, unsigned *device_suffix)
{
    *passcode = esp_random() % 1000000U;
    atomic_store(&pairing_code, *passcode);
    atomic_store(&advertising_since, xTaskGetTickCount());
    atomic_store(&enabled, true);
    esp_err_t err = ESP_OK;
    if (!initialized) err = initialize();
    else if (atomic_load(&synced) && advertise()) err = ESP_FAIL;
    if (err != ESP_OK) atomic_store(&enabled, false);
    *device_suffix = suffix;
    return err;
}

void mobile_stop(void)
{
    if (!initialized) return;
    atomic_store(&enabled, false);
    wifi_transfer_request_stop();
    Request wake = {0};
    xQueueSend(requests, &wake, 0); // A full queue already has a request that will wake the worker.
    xSemaphoreTake(network_stopped, portMAX_DELAY);
    ESP_ERROR_CHECK(nimble_port_stop());
    xSemaphoreTake(network_stopped, portMAX_DELAY);
    nimble_port_freertos_deinit();
    ESP_ERROR_CHECK(nimble_port_deinit());
    atomic_store(&synced, false);
    atomic_store(&subscribed, false);
    atomic_store(&working, false);
    atomic_store(&connection, BLE_HS_CONN_HANDLE_NONE);
    vQueueDelete(requests);
    vSemaphoreDelete(network_stopped);
    initialized = false;
}

bool mobile_is_active(void) { return atomic_load(&enabled); }

bool mobile_pairing_expired(void)
{
    if (!mobile_is_active()) return false;
    const TickType_t now = xTaskGetTickCount();
    if (atomic_load(&connection) != BLE_HS_CONN_HANDLE_NONE || atomic_load(&working) || wifi_transfer_is_active()) {
        atomic_store(&advertising_since, now);
        return false;
    }
    return now - atomic_load(&advertising_since) >= pdMS_TO_TICKS(PAIRING_IDLE_MS);
}
