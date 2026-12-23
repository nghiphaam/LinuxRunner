// Shared screen reader (app/LinuxRunner/SharedScreen.h), no Xcode needed:
//   cc -fsanitize=address,undefined -Iapp/LinuxRunner tests/linuxrunner/shared_screen_test.c \
//      app/LinuxRunner/RFBProtocol.c -lm -o /tmp/shared-screen-test && /tmp/shared-screen-test
#include "SharedScreen.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#define W 320
#define H 240
#define HEADER 160
#define COLORS 256
#define STRIDE (W * 4 + 64)

static void field(uint8_t *base, unsigned index, uint32_t value) {
    for (int i = 0; i < 4; i++) base[index * 4 + i] = (uint8_t) (value >> (24 - 8 * i));
}
static void header(uint8_t *base) {
    const uint32_t values[] = {HEADER, 7, 2, 24, W, H, 0, 0, 32, 0, 32, 32, STRIDE, 4, 0xff0000, 0xff00, 0xff, 8, 256, COLORS};
    for (unsigned i = 0; i < sizeof(values) / sizeof(*values); i++) field(base, i, values[i]);
}
int main(void) {
    size_t size = HEADER + COLORS * 12 + STRIDE * H;
    uint8_t *screen = calloc(1, size), *frame = calloc(W * H, 4);
    LRSharedScreenLayout layout;
    header(screen);
    assert(lr_shared_screen_layout(screen, size, &layout));
    assert(layout.width == W && layout.height == H && layout.stride == STRIDE && layout.offset == HEADER + COLORS * 12);
    assert(!lr_shared_screen_layout(screen, size - 1, &layout));   // pixels must lie inside the segment

    // Random rectangles: the frame always ends up equal, inside the reported box.
    srand(1);
    for (int round = 0; round < 3000; round++) {
        unsigned x = rand() % W, y = rand() % H, w = 1 + rand() % (W - x), h = 1 + rand() % (H - y);
        if (round % 3 == 0) { w = 1; h = 1; }
        for (unsigned r = y; r < y + h; r++) for (unsigned c = x; c < x + w; c++)
            for (int b = 0; b < 4; b++) screen[layout.offset + r * STRIDE + c * 4 + b] ^= (uint8_t) (1 + rand() % 255);
        LRFrameDamage d = lr_shared_screen_update(frame, screen, &layout, W, H);
        assert(d.x <= x && d.y == y && d.x + d.width >= x + w && d.y + d.height == y + h);
        assert(d.x + d.width <= W && x - d.x < 16 + 1);
        for (unsigned r = 0; r < H; r++) assert(!memcmp(frame + r * W * 4, screen + layout.offset + r * STRIDE, W * 4));
        d = lr_shared_screen_update(frame, screen, &layout, W, H);
        assert(!d.width && !d.height);
    }
    // The visible screen can be smaller than the segment (a RandR resize).
    uint8_t *small = calloc(200 * 100, 4);
    LRFrameDamage d = lr_shared_screen_update(small, screen, &layout, 200, 100);
    assert(d.width && d.x + d.width <= 200 && d.y + d.height <= 100);
    for (unsigned r = 0; r < 100; r++) assert(!memcmp(small + r * 800, screen + layout.offset + r * STRIDE, 800));

    // The header is guest data: no value may lead outside the segment.
    unsigned accepted = 0;
    for (int i = 0; i < 2000000; i++) {
        header(screen);
        for (int k = 0; k <= rand() % 3; k++) {
            uint32_t v = (uint32_t) rand() << (rand() % 3) ^ (uint32_t) rand();
            field(screen, (unsigned) (rand() % 20), rand() % 2 ? v : v % 5000);
        }
        if (!lr_shared_screen_layout(screen, size, &layout)) continue;
        accepted++;
        assert(layout.stride >= (size_t) layout.width * 4);
        assert(layout.offset + layout.stride * layout.height <= size);
    }
    free(screen); free(frame); free(small);
    printf("SHARED_SCREEN: PASS (%u altered headers still valid)\n", accepted);
    return 0;
}
