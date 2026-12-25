// Host unit test for app/LinuxRunner/TerminalKeys.h.
//   cc -I app/LinuxRunner tests/linuxrunner/input/terminal_keys_test.c -o /tmp/tk && /tmp/tk
#include "TerminalKeys.h"
#include <string.h>
static int fails;
static void key(const char *name, int k, unsigned mods, bool app, const char *want) {
    char out[16]; int n = lr_terminal_key_sequence(out, k, mods, app);
    bool ok = n == (int) strlen(want) && !strcmp(out, want);
    printf("%s %s\n", ok ? "PASS" : "FAIL", name); fails += !ok;
}
static void control(const char *name, uint32_t c, int want) {
    bool ok = lr_terminal_control_character(c) == want;
    printf("%s %s\n", ok ? "PASS" : "FAIL", name); fails += !ok;
}
int main(void) {
    key("Up", LR_KEY_UP, 0, false, "\x1b[A"); key("Left, application keys", LR_KEY_LEFT, 0, true, "\x1bOD");
    key("Home", LR_KEY_HOME, 0, false, "\x1b[H"); key("End, application keys", LR_KEY_END, 0, true, "\x1bOF");
    key("Ctrl-Right", LR_KEY_RIGHT, LR_KEY_CTRL, true, "\x1b[1;5C"); key("Alt-Left", LR_KEY_LEFT, LR_KEY_ALT, false, "\x1b[1;3D");
    key("Shift-Down", LR_KEY_DOWN, LR_KEY_SHIFT, false, "\x1b[1;2B"); key("Ctrl-Alt-Shift-End", LR_KEY_END, 7, false, "\x1b[1;8F");
    key("Page Up", LR_KEY_PAGE_UP, 0, true, "\x1b[5~"); key("Ctrl-Page Down", LR_KEY_PAGE_DOWN, LR_KEY_CTRL, false, "\x1b[6;5~");
    key("Insert", LR_KEY_INSERT, 0, false, "\x1b[2~"); key("Delete", LR_KEY_DELETE, 0, false, "\x1b[3~");
    key("Tab", LR_KEY_TAB, 0, false, "\t"); key("Shift-Tab", LR_KEY_TAB, LR_KEY_SHIFT, false, "\x1b[Z");
    key("F1", LR_KEY_F1, 0, false, "\x1bOP"); key("F4", LR_KEY_F1 + 3, 0, false, "\x1bOS"); key("F5", LR_KEY_F1 + 4, 0, false, "\x1b[15~");
    key("F10", LR_KEY_F1 + 9, 0, false, "\x1b[21~"); key("F12", LR_KEY_F12, 0, false, "\x1b[24~"); key("Shift-F6", LR_KEY_F1 + 5, LR_KEY_SHIFT, false, "\x1b[17;2~");
    key("unknown key", LR_KEY_F12 + 1, 0, false, "");
    control("Ctrl-C", 'c', 3); control("Ctrl-Shift-C", 'C', 3); control("Ctrl-[", '[', 27); control("Ctrl-Space", ' ', 0); control("Ctrl-_", '_', 31);
    control("Ctrl-/", '/', 31); control("Ctrl-?", '?', 127); control("Ctrl-=", '=', -1);
    // Letters outside ASCII used to be cut to one byte: Ctrl with one of these typed another key.
    control("Ctrl-U+0161", 0x161, -1); control("Ctrl-U+0103", 0x103, -1); control("Ctrl-U+0100", 0x100, -1);
    if (!fails) puts("PASS terminal keys");
    return fails != 0;
}
