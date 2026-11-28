// The only C translation unit. Private symbols and qualified raster configuration.
#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>
#include <limits.h>

extern void *wattle_image_alloc(size_t size);
extern void *wattle_image_realloc(void *pointer, size_t size);
extern void wattle_image_free(void *pointer);
extern size_t wattle_image_inflated_size(void);
extern uint32_t wattle_image_adler32(const unsigned char *bytes, size_t size);

static unsigned char *wattle_png_inflate(unsigned char *bytes, unsigned int size, unsigned int *decoded_size);

#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_STATIC
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_ONLY_BMP
#define STBI_ONLY_TGA
#define STBI_ONLY_PNM
#define STBI_ONLY_GIF
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_FAILURE_STRINGS
#define STBI_MAX_DIMENSIONS 16384
#define STBI_MALLOC(size) wattle_image_alloc(size)
#define STBI_REALLOC(pointer, size) wattle_image_realloc(pointer, size)
#define STBI_FREE(pointer) wattle_image_free(pointer)
#include "stb_image.h"

// Retain the vendor's DEFLATE engine, but never grow its output. The
// validated PNG pass sizes give the exact length before allocation.
// At final EOB num_bits includes prefetched bytes; floor(num_bits/8)
// counts the bytes after the next byte boundary. No artificial EOF bits
// are admitted, so the remaining four bytes must be the Adler footer.
static unsigned char *wattle_png_inflate(unsigned char *bytes, unsigned int size, unsigned int *decoded_size)
{
    const size_t expected = wattle_image_inflated_size();
    if (!expected || expected > INT_MAX || size < 6 || size > INT_MAX) return NULL;
    unsigned char *output = wattle_image_alloc(expected);
    if (!output) return NULL;
    stbi__zbuf state;
    state.zbuffer = bytes;
    state.zbuffer_end = bytes + size;
    if (!stbi__do_zlib(&state, (char *)output, (int)expected, 0, 1) ||
        state.wattle_past_end || state.hit_zeof_once || state.num_bits < 0 ||
        state.zout - state.zout_start != (ptrdiff_t)expected) {
        wattle_image_free(output);
        return NULL;
    }
    const ptrdiff_t consumed = (state.zbuffer - bytes) - state.num_bits / 8;
    if (consumed < 2 || consumed != (ptrdiff_t)size - 4) {
        wattle_image_free(output);
        return NULL;
    }
    const unsigned char *footer = bytes + consumed;
    const uint32_t adler = ((uint32_t)footer[0] << 24) | ((uint32_t)footer[1] << 16) |
        ((uint32_t)footer[2] << 8) | footer[3];
    if (wattle_image_adler32(output, expected) != adler) {
        wattle_image_free(output);
        return NULL;
    }
    *decoded_size = (unsigned int)expected;
    return output;
}

// Zig has already validated dimensions and framing; check the vendor
// result agrees before transferring ownership. Never return C state.
unsigned char *wattle_image_stb_decode(const unsigned char *bytes, size_t size, uint32_t width, uint32_t height, uint8_t format)
{
    if (!size || size > INT_MAX) return NULL;
    int w, h, components;
    // Dispatch the already admitted format directly. No probing another
    // codec, and no second JPEG state allocation just to test its signature.
    stbi__context context;
    stbi__start_mem(&context, bytes, (int)size);
    stbi__result_info info = {0};
    unsigned char *pixels;
    switch (format) {
    case 0:
        pixels = stbi__png_load(&context, &w, &h, &components, 4, &info);
        if (pixels && info.bits_per_channel == 16)
            pixels = stbi__convert_16_to_8((stbi__uint16 *)pixels, w, h, 4);
        break;
    case 1: pixels = stbi__jpeg_load(&context, &w, &h, &components, 4, &info); break;
    case 2: pixels = stbi__bmp_load(&context, &w, &h, &components, 4, &info); break;
    case 3: pixels = stbi__tga_load(&context, &w, &h, &components, 4, &info); break;
    case 4: pixels = stbi__pnm_load(&context, &w, &h, &components, 4, &info); break;
    case 5: pixels = stbi__gif_load(&context, &w, &h, &components, 4, &info); break;
    default: return NULL;
    }
    if (pixels && (w <= 0 || h <= 0 || (uint32_t)w != width || (uint32_t)h != height)) {
        stbi_image_free(pixels);
        return NULL;
    }
    return pixels;
}
