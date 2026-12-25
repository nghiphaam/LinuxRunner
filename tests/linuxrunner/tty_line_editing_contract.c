// The terminal's own line editing (cooked mode: cat, read, a password prompt):
// Backspace removes a whole UTF-8 letter, Ctrl-W a word, and a line longer than
// the buffer can still be ended.
#define _GNU_SOURCE
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>
#ifndef IUTF8
#define IUTF8 0040000
#endif
#define CHECK(x, what) do { if (!(x)) { printf("FAIL %s\n", what); return 1; } printf("ok %s\n", what); } while (0)

static int master, slave;
static const char *line(const char *typed) {
    static char buf[8192];
    if (write(master, typed, strlen(typed)) < 0) return "write failed";
    struct pollfd p = {.fd = slave, .events = POLLIN};
    if (poll(&p, 1, 5000) != 1) return "no line";
    ssize_t n = read(slave, buf, sizeof buf - 1);
    if (n < 0) return "read failed";
    buf[n] = 0;
    static char echo[65536]; // keep the echo moving
    p = (struct pollfd) {.fd = master, .events = POLLIN};
    while (poll(&p, 1, 0) == 1 && read(master, echo, sizeof echo) > 0) {}
    return buf;
}
int main(void) {
    alarm(60); setbuf(stdout, NULL);
    master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0 && !grantpt(master) && !unlockpt(master), "pty");
    slave = open(ptsname(master), O_RDWR | O_NOCTTY);
    CHECK(slave >= 0, "slave");
    struct termios t;
    CHECK(!tcgetattr(slave, &t), "tcgetattr");
    t.c_iflag |= IUTF8; t.c_lflag |= ICANON | IEXTEN;
    CHECK(!tcsetattr(slave, TCSANOW, &t), "IUTF8 set");
    CHECK(!tcgetattr(slave, &t) && t.c_iflag & IUTF8, "IUTF8 kept");
    CHECK(!strcmp(line("abc\x7f\n"), "ab\n"), "erase an ASCII letter");
    CHECK(!strcmp(line("ti\u1ebf\x7f\u1ebfng\n"), "ti\u1ebfng\n"), "erase a three-byte letter");
    CHECK(!strcmp(line("\u0111\x7f\x7f\x7fx\n"), "x\n"), "erase stops at the start");
    CHECK(!strcmp(line("one two  \x17three\n"), "one three\n"), "Ctrl-W erases a word");
    CHECK(!strcmp(line("m\u1ed9t hai\x17\x17x\n"), "x\n"), "Ctrl-W with accents");
    CHECK(!strcmp(line("junk\x15ok\n"), "ok\n"), "Ctrl-U erases the line");
    t.c_iflag &= ~IUTF8;
    CHECK(!tcsetattr(slave, TCSANOW, &t) && !strcmp(line("\u0111\x7f\n"), "\xc4\n"), "bytes without IUTF8");
    t.c_lflag &= ~ECHO; tcsetattr(slave, TCSANOW, &t);
    static char longline[5002]; memset(longline, 'a', 5000); longline[5000] = '\n';
    const char *got = line(longline);
    CHECK(strlen(got) == 4096 && got[4095] == '\n', "an overlong line ends");
    puts("PASS"); return 0;
}
