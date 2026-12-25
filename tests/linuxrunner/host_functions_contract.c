// memcpy, memmove and memset for sizes the engine may do itself
// (asbestos/host_functions.c) behave like the C library's code: results, what
// is around the target, faults and code written by them. Run it with
// ISH_HOST_FUNCTIONS=1 and 0; with 2 the engine says which it took over.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { printf("FAIL %s:%d %s (errno %d)\n", __FILE__, __LINE__, #x, errno); exit(1); } } while (0)
static void *(*volatile copy)(void *, const void *, size_t) = memcpy;
static void *(*volatile move)(void *, const void *, size_t) = memmove;
static void *(*volatile set)(void *, int, size_t) = memset;

static sigjmp_buf back;
static volatile int caught;
static void *volatile caught_at;
static void on_fault(int sig, siginfo_t *info, void *context) {
    (void) context;
    caught = sig; caught_at = info->si_addr;
    siglongjmp(back, 1);
}

static void random_sizes(void) {
    enum { SIZE = 1 << 16 };
    unsigned char *a = malloc(SIZE), *b = malloc(SIZE), *want = malloc(SIZE);
    srand(7);
    for (int i = 0; i < SIZE; i++) a[i] = (unsigned char) rand();
    for (int round = 0; round < 3000; round++) {
        size_t n = (size_t) rand() % (round % 4 ? 700 : 20000), from = (size_t) rand() % (SIZE - n), to = (size_t) rand() % (SIZE - n);
        if (round % 3 == 0) { long near = (long) from + rand() % 400 - 200; if (near >= 0 && near + (long) n <= SIZE) to = (size_t) near; }
        memcpy(b, a, SIZE);
        for (size_t i = 0; i < SIZE; i++) want[i] = i >= to && i < to + n ? a[from + i - to] : a[i];
        CHECK(move(b + to, b + from, n) == b + to);
        CHECK(!memcmp(b, want, SIZE));
        CHECK(copy(b + to, a + from, n) == b + to);
        CHECK(!memcmp(b, want, SIZE));
        int byte = round % 2 ? rand() : 0;
        for (size_t i = to; i < to + n; i++) want[i] = (unsigned char) byte;
        CHECK(set(b + to, byte, n) == b + to);
        CHECK(!memcmp(b, want, SIZE));
    }
    free(a); free(b); free(want);
}

static bool cut_files = true;   // "nobus": not under an emulator that cannot deliver SIGBUS itself
static void faults(void) {
    size_t page = (size_t) getpagesize();
    unsigned char *m = mmap(NULL, 8 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0), *source = malloc(8 * page);
    CHECK(m != MAP_FAILED);
    for (size_t i = 0; i < 8 * page; i++) source[i] = (unsigned char) (i * 7 + 1);
    struct sigaction action = {.sa_sigaction = on_fault, .sa_flags = SA_SIGINFO};
    sigaction(SIGSEGV, &action, NULL); sigaction(SIGBUS, &action, NULL);
    // target not writable from page 4 on
    CHECK(!mprotect(m + 4 * page, page, PROT_READ));
    caught = 0;
    if (!sigsetjmp(back, 1)) { copy(m + page, source, 5 * page); CHECK(!"no fault"); }
    CHECK(caught == SIGSEGV && (unsigned char *) caught_at >= m + 4 * page && (unsigned char *) caught_at < m + 5 * page);
    caught = 0;
    if (!sigsetjmp(back, 1)) { set(m + page, 5, 5 * page); CHECK(!"no fault"); }
    CHECK(caught == SIGSEGV && (unsigned char *) caught_at >= m + 4 * page && (unsigned char *) caught_at < m + 5 * page);
    for (size_t i = 0; i < page; i++) CHECK(m[4 * page + i] == 0);
    // source not there
    CHECK(!munmap(m + 6 * page, page));
    caught = 0;
    if (!sigsetjmp(back, 1)) { copy(source, m + 5 * page, 2 * page); CHECK(!"no fault"); }
    CHECK(caught == SIGSEGV && (unsigned char *) caught_at >= m + 6 * page && (unsigned char *) caught_at < m + 7 * page);
    if (!cut_files) return;
    // a mapped file that is shorter now
    char name[] = "/tmp/host_functions_XXXXXX";
    int fd = mkstemp(name); unlink(name);
    CHECK(fd >= 0 && !ftruncate(fd, (off_t) (4 * page)));
    unsigned char *file = mmap(NULL, 4 * page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    CHECK(file != MAP_FAILED);
    set(file, 9, 4 * page);
    CHECK(!ftruncate(fd, (off_t) page));
    caught = 0;
    if (!sigsetjmp(back, 1)) { copy(source, file, 3 * page); CHECK(!"no fault"); }
    CHECK(caught == SIGBUS || caught == SIGSEGV);
    CHECK(copy(source, file, page) == source && source[page - 1] == 9);
    signal(SIGSEGV, SIG_DFL); signal(SIGBUS, SIG_DFL);
    close(fd);
}

// A program made by memcpy, replaced by another, page after page
static void code(void) {
    size_t page = (size_t) getpagesize();
    uint32_t *run = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0), *next = malloc(3 * page);
    CHECK(run != MAP_FAILED);
    for (int round = 0; round < 50; round++) {
        for (size_t i = 0; i < 3 * page / 4; i += 2) { next[i] = 0x52800000u | (uint32_t) round << 5; next[i + 1] = 0xd65f03c0; }   // mov w0, #round; ret
        copy(run, next, 3 * page);
        __builtin___clear_cache((char *) run, (char *) run + 3 * page);
        for (int k = 0; k < 3; k++) CHECK(((int (*)(void)) (uintptr_t) (run + (size_t) k * page / 4))() == round);
    }
}

static void after_fork(void) {
    static unsigned char big[100000];
    set(big, 3, sizeof big);
    pid_t pid = fork();
    if (!pid) { set(big, 4, sizeof big); _exit(big[99999] == 4 && big[0] == 4 ? 0 : 1); }
    int status; CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    for (size_t i = 0; i < sizeof big; i++) CHECK(big[i] == 3);
}

int main(int argc, char **argv) {
    cut_files = !(argc > 1 && !strcmp(argv[1], "nobus"));
    random_sizes(); faults(); code(); after_fork();
    puts("host_functions_contract: ok");
    return 0;
}
