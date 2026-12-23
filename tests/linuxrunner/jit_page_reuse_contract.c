// The JIT looks a page up once and reuses the result for nearby accesses
// through the same register, keeps guest vector registers in host ones, skips
// flags nobody reads, and leaves a block in the middle when a later access
// misses. This checks the cases where each of those could go wrong:
// accesses that straddle a page, a base register that moves, a neighbour page
// without permission (fault address, registers and flags at that instruction),
// protections and contents changed by another thread, and operands that are
// also the destination. Also right on hardware.
//   aarch64-linux-gnu-gcc -O1 -static -pthread jit_page_reuse_contract.c
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <ucontext.h>
#include <unistd.h>

#define CHECK(c, ...) do { if (!(c)) { printf("FAIL %s:%d: ", __func__, __LINE__); printf(__VA_ARGS__); puts(""); exit(1); } } while (0)
enum { ROUNDS = 400 };   // well past the point where a block is translated
static size_t P;

static uint64_t rd(const uint8_t *p, unsigned n) { uint64_t v = 0; memcpy(&v, p, n); return v; }

// One block: eight loads through one base, with pre/post-index in between.
static void straddle(void) {
    uint8_t *m = mmap(0, 4 * P, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    // Give the two pages host addresses that are not neighbours.
    munmap(m + 2 * P, P);
    m[P] = 1; m[0] = 1;
    for (size_t i = 0; i < 2 * P; i++) m[i] = (uint8_t) (i * 37 + (i >> 8) * 11);
    for (int r = 0; r < 4; r++)
        for (int d = -80; d <= 80; d++) {
            uint8_t *b = m + P + d, *q = b;
            uint64_t a[8]; uint32_t w;
            __asm__ volatile(
                "ldr %0, [%9]\n ldr %1, [%9, #8]\n ldur %2, [%9, #-13]\n ldp %3, %4, [%9, #16]\n"
                "ldr %5, [%9], #24\n ldrh %w8, [%9, #2]\n ldr %6, [%9, #-40]!\n ldrb %w7, [%9, #1]\n"
                : "=&r"(a[0]), "=&r"(a[1]), "=&r"(a[2]), "=&r"(a[3]), "=&r"(a[4]), "=&r"(a[5]), "=&r"(a[6]), "=&r"(a[7]), "=&r"(w), "+&r"(q)
                :: "memory");
            CHECK(q == b - 16, "base %d", d);
            CHECK(a[0] == rd(b, 8) && a[1] == rd(b + 8, 8) && a[2] == rd(b - 13, 8) && a[3] == rd(b + 16, 8) && a[4] == rd(b + 24, 8), "loads at %d", d);
            CHECK(a[5] == rd(b, 8) && w == rd(b + 26, 2) && a[6] == rd(b - 16, 8) && a[7] == b[-15], "indexed loads at %d", d);
            uint8_t want[192], *s = b - 64;
            memcpy(want, s, sizeof want);
            uint64_t v = 0x1122334455667788ull * (uint64_t) (d + 200 + r);
            memcpy(want + 64, &v, 8); memcpy(want + 64 + 6, &v, 4); memcpy(want + 64 + 17, &v, 8); memcpy(want + 64 + 25, &v, 8); want[64 - 7] = (uint8_t) v;
            __asm__ volatile("ldr x9, [%1]\n str %0, [%1]\n str %w0, [%1, #6]\n add %1, %1, #17\n stp %0, %0, [%1]\n sub %1, %1, #17\n sturb %w0, [%1, #-7]\n"
                             :: "r"(v), "r"(b) : "x9", "memory");
            CHECK(!memcmp(want, s, sizeof want), "stores at %d", d);
        }
    munmap(m, 2 * P); munmap(m + 3 * P, P);
}

static uint64_t mix(uint64_t x) { x ^= x >> 31; x *= 0x9E3779B97F4A7C15ull; return x ^ x >> 27; }
static void vectors(void) {
    uint8_t b[256] __attribute__((aligned(16)));
    uint64_t s = 1;
    for (int r = 0; r < ROUNDS; r++) {
        for (int i = 0; i < 256; i += 8) { s = mix(s + 1); memcpy(b + i, &s, 8); }
        uint64_t x[8], o[8];
        memcpy(x, b, 64);
        // Destination equal to a source, partial writes, more live vectors
        // than host registers to keep them in.
        __asm__ volatile(
            "ldp q0, q1, [%0]\n ldp q2, q3, [%0, #32]\n"
            "add v0.2d, v0.2d, v1.2d\n eor v1.16b, v0.16b, v1.16b\n mov v4.16b, v1.16b\n ins v4.d[1], v2.d[0]\n"
            "ldr d5, [%0, #8]\n mov v6.16b, v5.16b\n orr v6.8h, #1\n movi v7.2d, #0\n"
            "mov v8.16b, v0.16b\n mov v9.16b, v1.16b\n mov v10.16b, v2.16b\n mov v11.16b, v3.16b\n mov v12.16b, v4.16b\n mov v13.16b, v5.16b\n"
            "mov v14.16b, v6.16b\n mov v15.16b, v7.16b\n mov v16.16b, v0.16b\n mov v17.16b, v1.16b\n mov v18.16b, v2.16b\n mov v19.16b, v3.16b\n"
            "add v20.2d, v8.2d, v9.2d\n add v21.2d, v10.2d, v11.2d\n add v22.2d, v12.2d, v13.2d\n add v23.2d, v14.2d, v15.2d\n"
            "xtn v20.2s, v20.2d\n xtn2 v20.4s, v21.2d\n add v22.2d, v22.2d, v23.2d\n sub v19.2d, v19.2d, v3.2d\n add v22.2d, v22.2d, v19.2d\n"
            "stp q20, q22, [%1]\n stp q4, q5, [%1, #32]\n"
            :: "r"(b), "r"(o) : "memory", "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15",
               "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23");
        uint64_t v0[2] = {x[0] + x[2], x[1] + x[3]}, v1[2] = {v0[0] ^ x[2], v0[1] ^ x[3]}, v2[2] = {x[4], x[5]}, v3[2] = {x[6], x[7]};
        uint64_t v4[2] = {v1[0], v2[0]}, v5 = x[1], v6[2] = {v5 | 0x0001000100010001ull, 0x0001000100010001ull};
        uint64_t w20 = (uint32_t) (v0[0] + v1[0]) | (v0[1] + v1[1]) << 32, w20b = (uint32_t) (v2[0] + v3[0]) | (v2[1] + v3[1]) << 32;
        CHECK(o[0] == w20 && o[1] == w20b, "narrowing, round %d", r);
        CHECK(o[2] == v4[0] + v5 + v6[0] && o[3] == v4[1] + v6[1], "sums, round %d", r);
        CHECK(o[4] == v4[0] && o[5] == v4[1] && o[6] == v5 && o[7] == 0, "ins/ldr d, round %d", r);
    }
}

static volatile struct { uint64_t addr, pc, x[4], nzcv, base; int n; } seen;
static uint64_t skip_to;
static void on_segv(int sig, siginfo_t *si, void *c) {
    (void) sig;
    ucontext_t *u = c;
    seen.addr = (uint64_t) si->si_addr; seen.pc = u->uc_mcontext.pc; seen.nzcv = u->uc_mcontext.pstate >> 28 & 15;
    for (int i = 0; i < 4; i++) seen.x[i] = u->uc_mcontext.regs[9 + i];
    seen.base = u->uc_mcontext.regs[14];
    seen.n++;
    u->uc_mcontext.pc = skip_to;
}
// The second access of a unit misses after the first changed registers.
extern char ft_a[], ft_b[], ft_end[];
__attribute__((noinline)) static void fault_run(uint8_t *p) {
    register uint8_t *b __asm__("x14") = p;
    __asm__ volatile(
        "mov x9, #1\n mov x10, #2\n mov x11, #3\n mov x12, #4\n"
        "adds x13, x9, x10\n"
        ".global ft_a\nft_a: str x9, [x14], #8\n"
        "add x9, x9, #10\n subs x13, x9, x9\n"
        ".global ft_b\nft_b: str x10, [x14]\n"
        "add x10, x10, #20\n add x11, x11, #30\n"
        ".global ft_end\nft_end:\n"
        : "+r"(b) :: "x9", "x10", "x11", "x12", "x13", "cc", "memory");
}
static void faults(void) {
    struct sigaction sa = {.sa_sigaction = on_segv, .sa_flags = SA_SIGINFO | SA_NODEFER};
    sigaction(SIGSEGV, &sa, 0);
    uint8_t *m = mmap(0, 2 * P, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    skip_to = (uint64_t) ft_end;
    for (int r = 0; r < ROUNDS; r++) fault_run(m + P - 8);
    CHECK(seen.n == 0, "unexpected fault");
    for (int r = 0; r < 50; r++) {
        mprotect(m + P, P, r & 1 ? PROT_READ : PROT_NONE);
        *(uint64_t *) (m + P - 8) = 0;
        int n = seen.n;
        fault_run(m + P - 8);
        CHECK(seen.n == n + 1, "round %d: no fault", r);
        CHECK(seen.pc == (uint64_t) ft_b && seen.addr == (uint64_t) (m + P), "round %d: pc %llx addr %llx", r, (long long) seen.pc, (long long) seen.addr);
        CHECK(seen.x[0] == 11 && seen.x[1] == 2 && seen.x[2] == 3 && seen.x[3] == 4 && seen.base == (uint64_t) (m + P), "round %d: registers", r);
        CHECK(seen.nzcv == 6, "round %d: flags %llx", r, (long long) seen.nzcv);
        CHECK(*(uint64_t *) (m + P - 8) == 1, "round %d: first store lost", r);
        mprotect(m + P, P, PROT_READ | PROT_WRITE);
        fault_run(m + P - 8);
        CHECK(seen.n == n + 1 && *(uint64_t *) (m + P) == 2, "round %d: after mprotect", r);
    }
    signal(SIGSEGV, SIG_DFL);
    munmap(m, 2 * P);
}

// Another thread replaces a page while this one keeps reading through
// translations it already has: every read after the hand-over is the new page.
static uint32_t *shared; static _Atomic uint32_t want, got;
static void *reader(void *a) {
    uint32_t last = 0;
    while (last != 3000) {
        uint32_t w = atomic_load(&want);
        if (w == last) continue;
        uint32_t x = shared[0], y = shared[1], z = shared[2];
        if (x != w || y != w || z != w) { printf("FAIL replaced page: want %u got %u %u %u\n", w, x, y, z); exit(1); }
        last = w; atomic_store(&got, w);
    }
    return a;
}
static void replaced_pages(void) {
    pthread_t t;
    int fd = memfd_create("pages", 0);
    CHECK(fd >= 0 && !ftruncate(fd, 64 * (off_t) P), "memfd");
    uint32_t *all = mmap(0, 64 * P, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    shared = mmap(0, P, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    pthread_create(&t, 0, reader, 0);
    for (uint32_t i = 1; i <= 3000; i++) {
        uint32_t *n = all + i % 64 * (P / 4);
        n[0] = n[1] = n[2] = i;
        CHECK(mmap(shared, P, PROT_READ, MAP_SHARED | MAP_FIXED, fd, (off_t) (i % 64 * P)) == shared, "map over");
        atomic_store(&want, i);
        while (atomic_load(&got) != i) {}
    }
    pthread_join(t, 0);
}

// Code that becomes hot, is rewritten, and becomes hot again.
static void rewritten_code(void) {
    uint32_t *c = mmap(0, P, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    for (unsigned k = 0; k < 200; k++) {
        c[0] = 0xD2800000u | k << 5; c[1] = 0x91000400u; c[2] = 0xD65F03C0u;   // mov x0, #k; add x0, x0, #1; ret
        __builtin___clear_cache((char *) c, (char *) (c + 3));
        for (unsigned i = 0; i < 1 + k; i++) {
            uint64_t v = ((uint64_t (*)(void)) c)();
            CHECK(v == k + 1, "version %u call %u returned %llu", k, i, (long long) v);
        }
    }
    munmap(c, P);
}

int main(void) {
    P = (size_t) sysconf(_SC_PAGESIZE);
    straddle(); vectors(); faults(); replaced_pages(); rewritten_code();
    puts("PASS jit_page_reuse_contract");
    return 0;
}
