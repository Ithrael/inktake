#pragma once
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
// 将头部长度更新到已写入的数据，并回到末尾继续追加 PCM。
bool wav_checkpoint(FILE *file, uint32_t rate, uint32_t bytes);
