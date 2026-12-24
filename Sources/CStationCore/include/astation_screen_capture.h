#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int astation_copy_nv12_planes(uint8_t* output, size_t output_size,
                               const uint8_t* y, size_t y_stride,
                               const uint8_t* uv, size_t uv_stride,
                               int width, int height);

#ifdef __cplusplus
}  // extern "C"
#endif
