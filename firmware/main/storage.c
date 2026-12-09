#include "storage.h"
#include "board.h"
#include "wav.h"
#include "esp_log.h"
#include "esp_random.h"
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define SEGMENT_SAMPLES (SEGMENT_SECONDS * SAMPLE_RATE)

static bool sync_close(FILE *file)
{
    bool ok = fflush(file) == 0 && fsync(fileno(file)) == 0;
    return fclose(file) == 0 && ok;
}

bool storage_valid_session_id(const char *name)
{
    if (strlen(name) != 8) return false;
    for (unsigned i = 0; i < 8; ++i) {
        if (!isxdigit((unsigned char)name[i])) return false;
    }
    return true;
}

bool storage_session(char *path, unsigned length, uint32_t started)
{
    if (mkdir(RECORDINGS_DIR, 0775) && errno != EEXIST) return false;
    for (int attempt = 0; attempt < 32; ++attempt) {
        snprintf(path, length, RECORDINGS_DIR "/%08" PRIX32, esp_random());
        if (mkdir(path, 0775) == 0) {
            char marker[48];
            snprintf(marker, sizeof(marker), "%s/ACTIVE.TXT", path);
            FILE *file = fopen(marker, "w");
            if (!file) return false;
            bool ok = fprintf(file, "%" PRIu32 "\n", started) >= 0;
            return sync_close(file) && ok;
        }
        if (errno != EEXIST) return false;
    }
    return false;
}

static uint32_t active_start(const char *path)
{
    char name[48];
    snprintf(name, sizeof(name), "%s/ACTIVE.TXT", path);
    uint32_t epoch = 0;
    FILE *marker = fopen(name, "r");
    if (marker) {
        if (fscanf(marker, "%" SCNu32, &epoch) != 1) epoch = 0;
        fclose(marker);
    }
    return epoch;
}

void storage_wav_path(char path[STORAGE_WAV_PATH], const char *directory, unsigned seq, uint32_t started, bool existing)
{
    snprintf(path, STORAGE_WAV_PATH, "%s/%04u.WAV", directory, seq);
    if (!started) return;
    struct stat info;
    if (existing && (stat(path, &info) == 0 || errno != ENOENT)) return;
    time_t local = (time_t)started + 8 * 3600;
    struct tm date;
    char stamp[32];
    if (gmtime_r(&local, &date) && strftime(stamp, sizeof(stamp), "%Y年%m月%d日 %H-%M-%S", &date))
        snprintf(path, STORAGE_WAV_PATH, "%s/%.30s-%04u.WAV", directory, stamp, seq);
}

bool storage_manifest(const char *path, unsigned segments, uint64_t samples, EndReason reason)
{
    static const char *const reasons[] = {"user", "power", "low_battery", "card_full", "interrupted", "recovered"};
    char temp[48], final[48];
    uint32_t epoch = active_start(path);
    struct tm utc;
    char timestamp[23] = "null";
    time_t started = epoch;
    bool dated = gmtime_r(&started, &utc) && utc.tm_year >= 124 && utc.tm_year <= 199;
    if (dated) strftime(timestamp, sizeof(timestamp), "\"%Y-%m-%dT%H:%M:%SZ\"", &utc);
    snprintf(temp, sizeof(temp), "%s/INDEX.TMP", path);
    snprintf(final, sizeof(final), "%s/manifest.json", path);
    FILE *file = fopen(temp, "w");
    if (!file) return false;
    bool ok = fprintf(file, "{\"session_id\":\"%s\",\"sample_rate\":%u,\"start_time\":%s,"
                      "\"clock_valid\":%s,\"samples\":%" PRIu64 ",\"close_reason\":\"%s\","
                      "\"dropped_samples\":%s,", strrchr(path, '/') + 1, SAMPLE_RATE,
                      timestamp, dated ? "true" : "false", samples,
                      reasons[reason], reason >= END_ERROR ? "null" : "0") >= 0;
    if (reason >= END_ERROR) ok &= fprintf(file, "\"missing_from_sample\":%" PRIu64 ",", samples) >= 0;
    ok &= fputs("\"segments\":[", file) >= 0;
    for (unsigned seq = 1; seq <= segments && ok; ++seq) {
        uint64_t start = (uint64_t)(seq - 1) * SEGMENT_SAMPLES;
        uint32_t count = seq == segments ? (uint32_t)(samples - start) : SEGMENT_SAMPLES;
        char wav[STORAGE_WAV_PATH];
        storage_wav_path(wav, path, seq, epoch, true);
        ok = fprintf(file, "%s{\"seq\":%u,\"filename\":\"%s\",\"start_sample\":%" PRIu64
                     ",\"samples\":%" PRIu32 "}", seq == 1 ? "" : ",", seq, strrchr(wav, '/') + 1, start, count) >= 0;
    }
    ok &= fputs("]}\n", file) >= 0;
    if (!sync_close(file) || !ok || rename(temp, final)) return false;
    snprintf(temp, sizeof(temp), "%s/ACTIVE.TXT", path);
    return unlink(temp) == 0 || errno == ENOENT;
}

uint32_t storage_manifest_time(const char *manifest_path)
{
    FILE *file = fopen(manifest_path, "r");
    if (!file) return 0;
    // The timestamp and validity flag are in the fixed header before the segments.
    char header[160];
    size_t count = fread(header, 1, sizeof(header) - 1, file);
    fclose(file);
    header[count] = '\0';
    const char key[] = "\"start_time\":\"";
    const char *start = strstr(header, key);
    struct tm utc = {0};
    if (!start || !strstr(header, "\"clock_valid\":true,")) return 0;
    const char *end = strptime(start + sizeof(key) - 1, "%Y-%m-%dT%H:%M:%SZ", &utc);
    if (!end || *end != '"' || utc.tm_year < 124 || utc.tm_year > 199) return 0;
    return (uint32_t)mktime(&utc);
}

static bool exists(const char *path)
{
    struct stat info;
    return stat(path, &info) == 0;
}

static bool remove_file(const char *path)
{
    return unlink(path) == 0 || errno == ENOENT;
}

unsigned storage_read_title(const char *directory, char title[STORAGE_TITLE_BYTES + 1])
{
    char path[48];
    snprintf(path, sizeof(path), "%s/TITLE.TXT", directory);
    FILE *file = fopen(path, "rb");
    if (!file && errno == ENOENT) {
        snprintf(path, sizeof(path), "%s/TITLE.BAK", directory);
        file = fopen(path, "rb");
    }
    if (!file) return 0;
    size_t count = fread(title, 1, STORAGE_TITLE_BYTES + 1, file);
    bool valid = count <= STORAGE_TITLE_BYTES && !ferror(file);
    fclose(file);
    return valid ? count : 0;
}

bool storage_rename_recording(const char *directory, const char *title)
{
    size_t length = strlen(title);
    if (!length || length > STORAGE_TITLE_BYTES) return false;
    char active[48], temporary[48], backup[48];
    snprintf(active, sizeof(active), "%s/TITLE.TXT", directory);
    snprintf(temporary, sizeof(temporary), "%s/TITLE.NEW", directory);
    snprintf(backup, sizeof(backup), "%s/TITLE.BAK", directory);
    FILE *file = fopen(temporary, "wb");
    if (!file) return false;
    bool written = fwrite(title, 1, length, file) == length;
    if (!sync_close(file) || !written) return false;
    // FAT cannot rename over an existing file. Keep the previous title readable during replacement.
    if (exists(active) && (!remove_file(backup) || rename(active, backup))) return false;
    if (rename(temporary, active)) return false;
    remove_file(backup);
    return true;
}

static bool purge_deleted_recording(const char *path)
{
    DIR *directory = opendir(path);
    if (!directory) return errno == ENOENT;
    bool ok = true;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(directory);
        if (!entry) { ok = errno == 0; break; }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        char file[320];
        int length = snprintf(file, sizeof(file), "%s/%s", path, entry->d_name);
        if (entry->d_type == DT_DIR || length < 0 || (size_t)length >= sizeof(file) || !remove_file(file)) {
            ok = false;
            break;
        }
    }
    if (closedir(directory)) ok = false;
    return ok && rmdir(path) == 0;
}

bool storage_delete_recording(const char *id)
{
    if (!storage_valid_session_id(id)) return false;
    char path[32], deleted[32], manifest[48];
    snprintf(path, sizeof(path), RECORDINGS_DIR "/%.8s", id);
    snprintf(deleted, sizeof(deleted), RECORDINGS_DIR "/%.8s.DEL", id);
    snprintf(manifest, sizeof(manifest), "%s/manifest.json", path);
    struct stat info;
    if (stat(manifest, &info)) {
        if (errno != ENOENT || stat(path, &info) == 0 || errno != ENOENT) return false;
        return purge_deleted_recording(deleted);
    }
    if (!S_ISREG(info.st_mode) || !purge_deleted_recording(deleted) || rename(path, deleted)) return false;
    return purge_deleted_recording(deleted);
}

static uint32_t audio_bytes(FILE *file)
{
    uint8_t header[44];
    struct stat info;
    if (fstat(fileno(file), &info) || info.st_size <= sizeof(header) ||
        info.st_size > sizeof(header) + SEGMENT_SAMPLES * 2 ||
        fread(header, 1, sizeof(header), file) != sizeof(header)) return 0;
    uint8_t format[] = {16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0x3e, 0, 0, 0x00, 0x7d, 0, 0, 2, 0, 16, 0};
    if (memcmp(header, "RIFF", 4) || memcmp(header + 8, "WAVEfmt ", 8) ||
        memcmp(header + 16, format, sizeof(format)) || memcmp(header + 36, "data", 4)) return 0;
    return (uint32_t)(info.st_size - sizeof(header)) & ~1U;
}

static int restore_segment(const char *temp, const char *fixed, const char *final)
{
    FILE *source = fopen(temp, "rb");
    if (!source) return errno == ENOENT ? 0 : -1;
    uint32_t bytes = audio_bytes(source);
    if (!bytes) {
        fclose(source);
        return 0;
    }
    FILE *dest = fopen(fixed, "wb");
    if (!dest) {
        fclose(source);
        return -1;
    }
    bool ok = wav_checkpoint(dest, SAMPLE_RATE, 0);
    uint8_t block[2048];
    for (uint32_t remain = bytes; remain && ok;) {
        size_t take = remain < sizeof(block) ? remain : sizeof(block);
        ok = fread(block, 1, take, source) == take && fwrite(block, 1, take, dest) == take;
        remain -= take;
    }
    if (ok) ok = wav_checkpoint(dest, SAMPLE_RATE, bytes);
    if (fclose(dest)) ok = false;
    fclose(source);
    return ok && rename(fixed, final) == 0 ? (int)(bytes / 2) : -1;
}

static int recover_session(const char *path)
{
    char temp[48], fixed[48], final[STORAGE_WAV_PATH];
    snprintf(final, sizeof(final), "%s/manifest.json", path);
    if (exists(final)) return 0;
    snprintf(temp, sizeof(temp), "%s/ACTIVE.TXT", path);
    snprintf(fixed, sizeof(fixed), "%s/ERROR.TXT", path);
    bool interrupted = exists(temp) || exists(fixed);
    uint32_t started = active_start(path);
    uint64_t total = 0;
    unsigned count = 0;
    for (unsigned seq = 1; seq <= 9999; ++seq) {
        snprintf(temp, sizeof(temp), "%s/%04u.TMP", path, seq);
        snprintf(fixed, sizeof(fixed), "%s/%04u.FIX", path, seq);
        storage_wav_path(final, path, seq, started, true);
        FILE *sealed = fopen(final, "rb");
        int sealed_error = errno;
        bool partial = exists(temp);
        int samples;
        if (sealed) {
            samples = (int)(audio_bytes(sealed) / 2);
            fclose(sealed);
        } else {
            if (sealed_error != ENOENT) return -1;
            if (!partial) break;
            samples = restore_segment(temp, fixed, final);
            if (samples < 0) return -1;
        }
        interrupted |= partial;
        if (samples > 0) {
            total += samples;
            ++count;
        }
        if (partial || samples != SEGMENT_SAMPLES) break;
    }
    if (!interrupted) return 0;
    if (!storage_manifest(path, count, total, END_RECOVERED)) return -1;
    ESP_LOGW("storage", "RECOVERED %s, %" PRIu64 " samples; remainder unknown", path, total);
    return 1;
}

int storage_recover(void)
{
    DIR *directory = opendir(RECORDINGS_DIR);
    if (!directory) return errno == ENOENT ? 0 : -1;
    int recovered = 0;
    struct dirent *entry;
    for (;;) {
        errno = 0;
        entry = readdir(directory);
        if (!entry) {
            if (errno) recovered = -1;
            break;
        }
        if (strlen(entry->d_name) == 12 && !strcasecmp(entry->d_name + 8, ".DEL")) {
            char id[9];
            memcpy(id, entry->d_name, 8);
            id[8] = '\0';
            if (storage_valid_session_id(id)) {
                char deleted[32];
                snprintf(deleted, sizeof(deleted), RECORDINGS_DIR "/%.12s", entry->d_name);
                if (!purge_deleted_recording(deleted)) ESP_LOGW("storage", "Could not finish removing %s", deleted);
            }
            continue;
        }
        if (!storage_valid_session_id(entry->d_name)) continue;
        char path[32];
        snprintf(path, sizeof(path), RECORDINGS_DIR "/%.8s", entry->d_name);
        int result = recover_session(path);
        if (result < 0) {
            recovered = -1;
            break;
        }
        recovered += result;
    }
    closedir(directory);
    return recovered;
}
