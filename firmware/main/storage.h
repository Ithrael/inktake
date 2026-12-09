#pragma once
#include <stdbool.h>
#include <stdint.h>

#define RECORDINGS_DIR "/sd/REC"

typedef enum { END_USER, END_POWER, END_LOW, END_SPACE, END_ERROR, END_RECOVERED } EndReason;
enum { SEGMENT_SECONDS = 15 * 60, STORAGE_WAV_PATH = 80, STORAGE_TITLE_BYTES = 96 };

bool storage_valid_session_id(const char *name);
bool storage_session(char *path, unsigned length, uint32_t started);
bool storage_manifest(const char *path, unsigned segments, uint64_t samples, EndReason reason);
uint32_t storage_manifest_time(const char *manifest_path);
unsigned storage_read_title(const char *directory, char title[STORAGE_TITLE_BYTES + 1]);
bool storage_rename_recording(const char *directory, const char *title);
bool storage_delete_recording(const char *id);
void storage_wav_path(char path[STORAGE_WAV_PATH], const char *directory, unsigned seq, uint32_t started, bool existing);
int storage_recover(void);
