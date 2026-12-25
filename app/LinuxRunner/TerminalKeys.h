// What the terminal sends for special keys, with Shift, Alt and Ctrl: the
// sequences of xterm and of the "xterm-256color" terminfo entry programs read.
// Plain C without UIKit, tested by tests/linuxrunner/input/terminal_keys_test.c.
#ifndef LR_TERMINAL_KEYS_H
#define LR_TERMINAL_KEYS_H
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

enum { LR_KEY_SHIFT = 1, LR_KEY_ALT = 2, LR_KEY_CTRL = 4 };
enum lr_terminal_key {
    LR_KEY_UP, LR_KEY_DOWN, LR_KEY_RIGHT, LR_KEY_LEFT, LR_KEY_HOME, LR_KEY_END,
    LR_KEY_INSERT, LR_KEY_DELETE, LR_KEY_PAGE_UP, LR_KEY_PAGE_DOWN, LR_KEY_TAB,
    LR_KEY_F1, LR_KEY_F12 = LR_KEY_F1 + 11,
};

// Writes the sequence (at most 15 bytes and a NUL) and returns its length.
static inline int lr_terminal_key_sequence(char out[16], int key, unsigned modifiers, bool application_cursor) {
    unsigned m = 1 + (modifiers & 7);
    if (key >= LR_KEY_UP && key <= LR_KEY_END) {
        char final = "ABCDHF"[key];
        if (m > 1) return snprintf(out, 16, "\x1b[1;%u%c", m, final);
        return snprintf(out, 16, "\x1b%c%c", application_cursor ? 'O' : '[', final);
    }
    if (key == LR_KEY_TAB)
        return snprintf(out, 16, "%s%s", modifiers & LR_KEY_ALT ? "\x1b" : "", modifiers & LR_KEY_SHIFT ? "\x1b[Z" : "\t");
    if (key >= LR_KEY_F1 && key < LR_KEY_F1 + 4) {
        char final = "PQRS"[key - LR_KEY_F1];
        return m > 1 ? snprintf(out, 16, "\x1b[1;%u%c", m, final) : snprintf(out, 16, "\x1bO%c", final);
    }
    int number;
    if (key >= LR_KEY_INSERT && key <= LR_KEY_PAGE_DOWN) {
        static const unsigned char numbers[] = {2, 3, 5, 6};
        number = numbers[key - LR_KEY_INSERT];
    } else if (key > LR_KEY_F1 && key <= LR_KEY_F12) {
        static const unsigned char numbers[] = {15, 17, 18, 19, 20, 21, 23, 24}; // F5 to F12
        number = numbers[key - LR_KEY_F1 - 4];
    } else {
        out[0] = '\0';
        return 0;
    }
    return m > 1 ? snprintf(out, 16, "\x1b[%d;%u~", number, m) : snprintf(out, 16, "\x1b[%d~", number);
}

// The control character for Ctrl and a typed character, or -1. Also the keys
// terminals accept because the real one needs Shift: Ctrl-2 (NUL), Ctrl-6 (^^),
// Ctrl-- and Ctrl-/ (^_, undo in bash, nano and emacs).
static inline int lr_terminal_control_character(uint32_t c) {
    if (c >= 'a' && c <= 'z') return c - 'a' + 1;
    if (c >= '@' && c <= '_') return c - '@';
    switch (c) {
        case ' ': case '2': return 0;
        case '6': return 0x1e;
        case '-': case '/': case '7': return 0x1f;
        case '?': case '8': return 0x7f;
        default: return -1;
    }
}
#endif
