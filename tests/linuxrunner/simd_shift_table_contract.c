// Shifts by an immediate (SHL, USHR, SSHR, USRA, SSRA, SRI, SLI), table
// lookups (TBL, TBX) and FMAXNMP/FMINNMP, URECPE/URSQRTE against plain C. The
// 64-bit forms must clear the upper half of the destination; the accumulating
// and inserting ones did not. Also right on hardware.
//   aarch64-linux-gnu-gcc -O1 -static simd_shift_table_contract.c -lm
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int failed;
static uint64_t seed = 88172645463325252ull;
static uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; return seed ^= seed << 17; }
typedef union { uint8_t b[16]; uint16_t h[8]; uint32_t s[4]; uint64_t d[2]; float f[4]; } vec;
static void fill(vec *v) { v->d[0] = rnd(); v->d[1] = rnd(); }
static uint64_t get(const vec *v, int bits, int i) { return bits == 8 ? v->b[i] : bits == 16 ? v->h[i] : bits == 32 ? v->s[i] : v->d[i]; }
static void set(vec *v, int bits, int i, uint64_t x) { if (bits == 8) v->b[i] = x; else if (bits == 16) v->h[i] = x; else if (bits == 32) v->s[i] = x; else v->d[i] = x; }
static void same(const char *name, const vec *got, const vec *want) {
    if (memcmp(got, want, 16)) { if (failed++ < 10) printf("FAIL %s: %016llx%016llx, expected %016llx%016llx\n", name, (long long) got->d[1], (long long) got->d[0], (long long) want->d[1], (long long) want->d[0]); }
}
enum { SHL, USHR, SSHR, USRA, SSRA, SRI, SLI };
static void model(vec *d, const vec *n, int op, int bits, int count, int shift) {
    uint64_t all = bits == 64 ? ~0ull : (1ull << bits) - 1; vec r = {.d = {0, 0}};
    for (int i = 0; i < count; i++) {
        uint64_t x = get(n, bits, i), o = get(d, bits, i), u = shift == 64 ? 0 : x >> shift, l = shift == 64 ? 0 : x << shift;
        int64_t sx = (int64_t) (x << (64 - bits)) >> (64 - bits); uint64_t a = (uint64_t) (sx >> (shift > 63 ? 63 : shift));
        uint64_t keep = shift == 64 ? all : ~(all >> shift) & all;
        uint64_t v = op == SHL ? l : op == USHR ? u : op == SSHR ? a : op == USRA ? o + u : op == SSRA ? o + a : op == SRI ? (o & keep) | u : (o & ((1ull << shift) - 1)) | l;
        set(&r, bits, i, v & all);
    }
    *d = r;
}
#define ONE(insn, op, t, bits, count, shift) do { vec d, n, w; fill(&d); fill(&n); w = d; \
    __asm__("ldr q1, %1\n ldr q2, %0\n " insn " v2." t ", v1." t ", #" #shift "\n str q2, %0" : "+m"(d) : "m"(n) : "v1", "v2"); \
    model(&w, &n, op, bits, count, shift); same(insn " " t " #" #shift, &d, &w); } while (0)
#define SIZES(insn, op, a, b, c, d) do { ONE(insn, op, "8b", 8, 8, a); ONE(insn, op, "16b", 8, 16, a); ONE(insn, op, "4h", 16, 4, b); ONE(insn, op, "8h", 16, 8, b); \
    ONE(insn, op, "2s", 32, 2, c); ONE(insn, op, "4s", 32, 4, c); ONE(insn, op, "2d", 64, 2, d); } while (0)
#define TABLE(insn, x, t, count, list, regs) do { vec d, i, w = {.d = {0, 0}}, n[4]; fill(&d); for (int k = 0; k < 4; k++) fill(&n[k]); \
    for (int k = 0; k < 16; k++) i.b[k] = rnd() % (16 * regs + 8); \
    for (int k = 0; k < count; k++) w.b[k] = i.b[k] < 16 * regs ? n[i.b[k] / 16].b[i.b[k] % 16] : x ? d.b[k] : 0; \
    __asm__("ldp q30, q31, [%1]\n ldp q0, q1, [%1, #32]\n ldr q5, %2\n ldr q6, %0\n " insn " v6." t ", {" list "}, v5." t "\n str q6, %0" : "+m"(d) : "r"(n), "m"(i) : "v0", "v1", "v5", "v6", "v30", "v31", "memory"); \
    same(insn " " t " " #regs, &d, &w); } while (0)
#define TABLES(insn, x, t, count) do { TABLE(insn, x, t, count, "v30.16b", 1); TABLE(insn, x, t, count, "v30.16b, v31.16b", 2); \
    TABLE(insn, x, t, count, "v30.16b, v31.16b, v0.16b", 3); TABLE(insn, x, t, count, "v30.16b, v31.16b, v0.16b, v1.16b", 4); } while (0)

int main(void) {
    for (int r = 0; r < 200; r++) {
        SIZES("shl", SHL, 0, 0, 0, 0); SIZES("shl", SHL, 7, 15, 31, 63); SIZES("shl", SHL, 3, 5, 12, 40);
#define RIGHT(insn, op) SIZES(insn, op, 1, 1, 1, 1); SIZES(insn, op, 8, 16, 32, 64); SIZES(insn, op, 5, 11, 20, 33)
        RIGHT("ushr", USHR); RIGHT("sshr", SSHR); RIGHT("usra", USRA); RIGHT("ssra", SSRA); RIGHT("sri", SRI);
        SIZES("sli", SLI, 0, 0, 0, 0); SIZES("sli", SLI, 7, 15, 31, 63); SIZES("sli", SLI, 1, 4, 7, 21);
        TABLES("tbl", 0, "8b", 8); TABLES("tbl", 0, "16b", 16); TABLES("tbx", 1, "8b", 8); TABLES("tbx", 1, "16b", 16);
        vec a, b, d, w;
        for (int i = 0; i < 4; i++) { a.f[i] = (int32_t) rnd() / 1000.f; b.f[i] = (int32_t) rnd() / 1000.f; }
        if (r & 1) a.f[1] = NAN;   // the number wins over a quiet NaN
        __asm__("ldr q1, %1\n ldr q2, %2\n fmaxnmp v0.4s, v1.4s, v2.4s\n str q0, %0" : "=m"(d) : "m"(a), "m"(b) : "v0", "v1", "v2");
        for (int i = 0; i < 2; i++) { w.f[i] = fmaxf(a.f[2 * i], a.f[2 * i + 1]); w.f[2 + i] = fmaxf(b.f[2 * i], b.f[2 * i + 1]); }
        same("fmaxnmp", &d, &w);
        __asm__("ldr q1, %1\n ldr q2, %2\n fminnmp v0.2s, v1.2s, v2.2s\n str q0, %0" : "=m"(d) : "m"(a), "m"(b) : "v0", "v1", "v2");
        w = (vec) {.f = {fminf(a.f[0], a.f[1]), fminf(b.f[0], b.f[1])}};
        same("fminnmp", &d, &w);
    }
    vec e = {.s = {0x80000000u, 0x7fffffffu, 0xffffffffu, 0xc0000000u}}, g;
    __asm__("ldr q1, %1\n urecpe v0.4s, v1.4s\n str q0, %0" : "=m"(g) : "m"(e) : "v0", "v1");
    if (g.s[0] != 0xff800000u || g.s[1] != 0xffffffffu || g.s[2] != 0x80000000u) { failed++; printf("FAIL urecpe %x %x %x\n", g.s[0], g.s[1], g.s[2]); }
    e.s[1] = 0x3fffffffu;
    __asm__("ldr q1, %1\n ursqrte v0.2s, v1.2s\n str q0, %0" : "=m"(g) : "m"(e) : "v0", "v1");
    if (g.s[1] != 0xffffffffu || g.d[1]) { failed++; printf("FAIL ursqrte %x\n", g.s[1]); }
    if (failed) { printf("FAIL simd_shift_table_contract: %d\n", failed); return 1; }
    puts("PASS simd_shift_table_contract");
    return 0;
}
