/* LinuxRunner session wait, same license as LinuxRunner.
 *   session-wait <milliseconds> [f:<file>] [d:<directory>] [p:<pid>] ...
 * Sleeps until the time is over (exit 0) or something happened (exit 10):
 * the file exists, the directory holds a *.sh entry, the process has ended.
 *
 * The session scripts used to start `sleep .2` and `sleep .5` over and over.
 * Under emulation each of those is a whole program start (on Ubuntu 26.04 a
 * 10 MB one), several times a second, for as long as a desktop runs. This
 * small static program looks 5 times a second with a few system calls.
 * Freestanding: scripts/build-session-wait.sh. x86_64 is for tests on a PC.
 */
typedef unsigned long ulong_;
#if defined(__aarch64__)
enum { NR_openat = 56, NR_close = 57, NR_getdents64 = 61, NR_read = 63, NR_exit = 93, NR_nanosleep = 101, NR_faccessat = 48 };
static long sys(long n, long a, long b, long c) {
    register long x0 __asm__("x0") = a, x1 __asm__("x1") = b, x2 __asm__("x2") = c, x3 __asm__("x3") = 0, x8 __asm__("x8") = n;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3), "r"(x8) : "memory", "cc");
    return x0;
}
__asm__(".globl _start\n_start:\n mov x0, sp\n and sp, x0, #-16\n bl session_wait\n");
#elif defined(__x86_64__)
enum { NR_openat = 257, NR_close = 3, NR_getdents64 = 217, NR_read = 0, NR_exit = 60, NR_nanosleep = 35, NR_faccessat = 269 };
static long sys(long n, long a, long b, long c) {
    long r;
    register long r10 __asm__("r10") = 0;
    __asm__ volatile("syscall" : "=a"(r) : "a"(n), "D"(a), "S"(b), "d"(c), "r"(r10) : "rcx", "r11", "memory");
    return r;
}
__asm__(".globl _start\n_start:\n mov %rsp, %rdi\n and $-16, %rsp\n call session_wait\n");
#endif
#define AT_FDCWD (-100L)
#define O_DIRECTORY_ (sizeof(void *) && NR_openat == 56 ? 040000L : 0200000L)
#define O_CLOEXEC_ 02000000L

static int directory_ready(const char *path) {
    static char buffer[4096] __attribute__((aligned(8)));
    long fd = sys(NR_openat, AT_FDCWD, (long) path, O_DIRECTORY_ | O_CLOEXEC_);
    if (fd < 0) return 0;
    int found = 0;
    for (long size; !found && (size = sys(NR_getdents64, fd, (long) buffer, sizeof(buffer))) > 0;)
        for (long at = 0; at < size && !found; at += *(unsigned short *) (buffer + at + 16)) {
            const char *name = buffer + at + 19;
            long length = 0;
            while (name[length]) length++;
            found = length > 3 && name[length - 3] == '.' && name[length - 2] == 's' && name[length - 1] == 'h';
        }
    sys(NR_close, fd, 0, 0);
    return found;
}
// Gone, or finished and waiting for the shell to collect it.
static int process_ended(const char *pid) {
    char path[40] = "/proc/", status[512];
    int at = 6;
    while (*pid >= '0' && *pid <= '9' && at < 26) path[at++] = *pid++;
    if (at == 6) return 0;
    for (const char *tail = "/stat"; *tail;) path[at++] = *tail++;
    path[at] = 0;
    long fd = sys(NR_openat, AT_FDCWD, (long) path, O_CLOEXEC_);
    if (fd < 0) return fd == -2; // ENOENT
    long size = sys(NR_read, fd, (long) status, sizeof(status));
    sys(NR_close, fd, 0, 0);
    if (size <= 0) return size == 0 || size == -3; // ESRCH
    while (size > 0 && status[size - 1] != ')') size--;
    return size > 0 && size + 1 < (long) sizeof(status) && (status[size + 1] == 'Z' || status[size + 1] == 'X');
}
__attribute__((used, noreturn)) void session_wait(ulong_ *stack) {
    long argc = (long) stack[0], left = 0;
    char **argv = (char **) (stack + 1);
    int happened = 0;
    if (argc > 1) for (const char *p = argv[1]; *p >= '0' && *p <= '9' && left < 100000000; p++) left = left * 10 + (*p - '0');
    for (;;) {
        for (long i = 2; i < argc && !happened; i++) {
            const char *what = argv[i];
            if (!what[0] || what[1] != ':') continue;
            if (what[0] == 'f') happened = sys(NR_faccessat, AT_FDCWD, (long) (what + 2), 0) == 0;
            else if (what[0] == 'd') happened = directory_ready(what + 2);
            else if (what[0] == 'p') happened = process_ended(what + 2);
        }
        if (happened || left <= 0) break;
        long step = left < 200 ? left : 200;
        long duration[2] = {0, step * 1000000};
        sys(NR_nanosleep, (long) duration, 0, 0);
        left -= step;
    }
    sys(NR_exit, happened ? 10 : 0, 0, 0);
    __builtin_unreachable();
}
