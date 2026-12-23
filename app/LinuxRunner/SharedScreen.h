#pragma once
// Software desktops: Xvfb keeps its screen in a System V shared memory segment
// (Xvfb -shmem), which this process already owns as the guest's kernel. Reading
// that memory natively replaces x11vnc's screen polling and pixel encoding,
// both of which ran as emulated ARM64 code. x11vnc still carries input, the
// cursor shape and the clipboard.
//
// The segment is an XWD image: a big-endian header, colour map, then pixels.
// Its bytes are guest-controlled, so every field is bounded here before use.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "RFBProtocol.h"

typedef struct { size_t offset, stride; uint16_t width, height; } LRSharedScreenLayout;

static inline uint32_t lr_xwd_field(const uint8_t *base, unsigned index) {
    const uint8_t *p = base + index * 4;
    return (uint32_t) p[0] << 24 | (uint32_t) p[1] << 16 | (uint32_t) p[2] << 8 | p[3];
}

// Accepts only what the presenter can show unconverted: ZPixmap, 32 bits per
// pixel, little endian, x8r8g8b8, inside the mapped size.
static inline bool lr_shared_screen_layout(const uint8_t *base, size_t size, LRSharedScreenLayout *layout) {
    if (!base || size < 100) return false;
    uint32_t header = lr_xwd_field(base, 0), width = lr_xwd_field(base, 4), height = lr_xwd_field(base, 5);
    uint32_t stride = lr_xwd_field(base, 12), colors = lr_xwd_field(base, 19);
    if (lr_xwd_field(base, 1) != 7 || lr_xwd_field(base, 2) != 2 || lr_xwd_field(base, 7) != 0 ||
        lr_xwd_field(base, 11) != 32 || lr_xwd_field(base, 14) != 0xff0000 ||
        lr_xwd_field(base, 15) != 0xff00 || lr_xwd_field(base, 16) != 0xff) return false;
    size_t bytes;
    if (width > UINT16_MAX || height > UINT16_MAX || !lr_rfb_dimensions((uint16_t) width, (uint16_t) height, &bytes)) return false;
    if (header < 100 || header > 4096 || colors > 4096 || stride < width * 4 || stride > UINT16_MAX * 4u) return false;
    size_t offset = header + (size_t) colors * 12; // XWDColor is 12 bytes
    if (offset > size || (uint64_t) stride * height > size - offset) return false;
    *layout = (LRSharedScreenLayout) {offset, stride, (uint16_t) width, (uint16_t) height};
    return true;
}

// Brings `frame` (width*height*4, tightly packed) up to date with the shared
// screen and returns the bounding box of what changed; zero width: nothing did.
// The guest may draw meanwhile. That can tear one frame, never lose a change:
// the next call compares against the bytes copied here, not against a flag.
static inline LRFrameDamage lr_shared_screen_update(uint8_t *frame, const uint8_t *base,
        const LRSharedScreenLayout *layout, uint16_t width, uint16_t height) {
    unsigned top = height, bottom = 0, left = width, right = 0;
    size_t row = (size_t) width * 4;
    for (unsigned y = 0; y < height; y++) {
        const uint8_t *from = base + layout->offset + y * layout->stride;
        uint8_t *to = frame + y * row;
        if (memcmp(to, from, row) == 0) continue;
        // Narrow to the changed span, 16 pixels at a time.
        size_t first = 0, last = row;
        while (first + 64 <= last && memcmp(to + first, from + first, 64) == 0) first += 64;
        while (last >= first + 64 && memcmp(to + last - 64, from + last - 64, 64) == 0) last -= 64;
        if (last <= first) continue; // changed back while being compared
        memcpy(to + first, from + first, last - first);
        if (y < top) top = y;
        bottom = y + 1;
        if (first / 4 < left) left = (unsigned) (first / 4);
        if (last / 4 > right) right = (unsigned) (last / 4);
    }
    if (bottom <= top) return (LRFrameDamage) {0};
    return (LRFrameDamage) {(uint16_t) left, (uint16_t) top, (uint16_t) (right - left), (uint16_t) (bottom - top)};
}
