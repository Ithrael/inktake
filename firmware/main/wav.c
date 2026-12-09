#include "wav.h"
#include <string.h>
#include <unistd.h>

static void little32(uint8_t *out, uint32_t value)
{
    for (int i = 0; i < 4; ++i) out[i] = (uint8_t)(value >> (8*i));
}

bool wav_checkpoint(FILE *file, uint32_t rate, uint32_t bytes)
{
    uint8_t hdr[44] = {0};
    memcpy(hdr, "RIFF", 4);
    little32(hdr+4, 36+bytes);
    memcpy(hdr+8, "WAVEfmt ", 8);
    hdr[16] = 16;
    hdr[20] = 1; // PCM
    hdr[22] = 1; // 单声道
    little32(hdr+24, rate);
    little32(hdr+28, 2*rate);
    hdr[32] = 2;
    hdr[34] = 16;
    memcpy(hdr+36, "data", 4);
    little32(hdr+40, bytes);
    return fseek(file, 0, SEEK_SET) == 0 && fwrite(hdr, 1, sizeof(hdr), file) == sizeof(hdr)
        && fflush(file) == 0 && fsync(fileno(file)) == 0 && fseek(file, 0, SEEK_END) == 0;
}
