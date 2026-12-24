// Differential oracle for the interpreter's native-instruction gadgets
// (asbestos/guest-arm64/gadgets-aarch64/native.S): every instruction in
// native-ops.h, every shift amount and lane form, multiplies, rotates, and
// every indexed or vector load/store, with register aliasing and page-crossing
// addresses. Prints one line per instruction; the output of a run on ARM64
// hardware (or an emulator known to be right) and of a run inside the app must
// be identical.
//   aarch64-linux-gnu-gcc -static -O1 -march=armv8.2-a+crypto -Iasbestos/guest-arm64/gadgets-aarch64 -o t native_ops_oracle.c
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
typedef unsigned __int128 q_t;
typedef struct { q_t v[8]; } regs_t;   // v0..v7
static uint64_t seed = 0x9E3779B97F4A7C15ull;
static uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed * 0x2545F4914F6CDD1Dull; }
static uint64_t special(void) {   // values where lanes overflow, saturate or compare equal
    static const uint64_t s[] = {0, ~0ull, 0x8000000000000000ull, 0x7fffffffffffffffull, 0x8080808080808080ull, 0x7f7f7f7f7f7f7f7full,
        0x0001000100010001ull, 0x8000800080008000ull, 0x8000000080000000ull, 0x00000000ffffffffull};
    uint64_t r = rnd();
    return r % 3 ? rnd() : s[r / 3 % 10];
}
static uint64_t hash_mem(uint64_t h, const void *p, size_t n) { const uint8_t *b = p; while (n--) h = (h ^ *b++) * 0x100000001b3ull; return h; }
static void fill(regs_t *r) { for (int i = 0; i < 8; i++) r->v[i] = (q_t) special() << 64 | special(); }
#define LOADV "ldp q0,q1,[%0]\n ldp q2,q3,[%0,#32]\n ldp q4,q5,[%0,#64]\n ldp q6,q7,[%0,#96]\n"
#define SAVEV "stp q0,q1,[%0]\n stp q2,q3,[%0,#32]\n stp q4,q5,[%0,#64]\n stp q6,q7,[%0,#96]\n"
#define CLOBV "v0","v1","v2","v3","v4","v5","v6","v7","memory"
// Three aliasings: all different, Vd == Vn, Vd == Vm.
#define RUN3(op) { regs_t r; fill(&r); asm volatile(LOADV ".inst " #op "|2<<16|1<<5|0\n .inst " #op "|5<<16|4<<5|4\n .inst " #op "|6<<16|7<<5|6\n" SAVEV :: "r"(&r) : CLOBV); h = hash_mem(h, &r, sizeof(r)); }
#define RUN2(op) { regs_t r; fill(&r); asm volatile(LOADV ".inst " #op "|1<<5|0\n .inst " #op "|4<<5|4\n .inst " #op "|7<<5|6\n" SAVEV :: "r"(&r) : CLOBV); h = hash_mem(h, &r, sizeof(r)); }
#define RUN3d(op) RUN3(op)
#define RUN2d(op) RUN2(op)
#define ROUNDS 40
#define VEC(kind, op) static void t_##op(void) { uint64_t h = 1; for (int i = 0; i < ROUNDS; i++) RUN##kind(0x##op) printf("v " #op " %016llx\n", (unsigned long long) h); }
#include "native-ops.h"
#undef VEC
// ---- one stub per shift amount: selected at run time through a table of stubs
#define SHIFT_ROW(name, op, last) \
    asm(".balign 16\n" #name ":\n .set n,8\n .rept " #last "-8+1\n .inst " #op "|n<<16|1<<5|0\n .inst " #op "|n<<16|4<<5|4\n ret\n nop\n .set n,n+1\n .endr\n"); \
    extern char name[]; \
    static void t_##name(void) { for (int n = 8; n <= last; n++) { uint64_t h = 1; for (int i = 0; i < 12; i++) { regs_t r; fill(&r); \
        asm volatile(LOADV "mov x9,%0\n blr %1\n mov %0,x9\n" SAVEV : : "r"(&r), "r"(name + (n - 8) * 16) : "x9", "x30", CLOBV); h = hash_mem(h, &r, sizeof(r)); } \
        printf("shift " #name " %d %016llx\n", n, (unsigned long long) h); } }
SHIFT_ROW(sshr, 0x4f000400, 127) SHIFT_ROW(ushr, 0x6f000400, 127) SHIFT_ROW(ssra, 0x4f001400, 127) SHIFT_ROW(usra, 0x6f001400, 127)
SHIFT_ROW(shl, 0x4f005400, 127) SHIFT_ROW(sri, 0x6f004400, 127) SHIFT_ROW(sli, 0x6f005400, 127) SHIFT_ROW(sshr_d, 0x0f000400, 63)
SHIFT_ROW(ushr_d, 0x2f000400, 63) SHIFT_ROW(shl_d, 0x0f005400, 63) SHIFT_ROW(sshll, 0x0f00a400, 63) SHIFT_ROW(ushll, 0x2f00a400, 63)
SHIFT_ROW(sshll2, 0x4f00a400, 63) SHIFT_ROW(ushll2, 0x6f00a400, 63) SHIFT_ROW(shrn, 0x0f008400, 63) SHIFT_ROW(shrn2, 0x4f008400, 63)
SHIFT_ROW(ssra_d, 0x0f001400, 63) SHIFT_ROW(usra_d, 0x2f001400, 63) SHIFT_ROW(sri_d, 0x2f004400, 63) SHIFT_ROW(sli_d, 0x2f005400, 63)
#define EXT1(n) { uint64_t h = 1; for (int i = 0; i < 12; i++) { RUN3(0x6e000000 | n << 11) } printf("ext %d %016llx\n", n, (unsigned long long) h); }
// ---- general registers
#define G3(text, d, n, m, a) { uint64_t x[5]; for (int k = 0; k < 5; k++) x[k] = special(); \
    asm volatile("ldp x9,x10,[%0]\n ldp x11,x12,[%0,#16]\n ldr x13,[%0,#32]\n" text "\n stp x9,x10,[%0]\n stp x11,x12,[%0,#16]\n str x13,[%0,#32]\n" :: "r"(x) : "x9","x10","x11","x12","x13","memory"); h = hash_mem(h, x, sizeof(x)); }
#define G(text) { uint64_t h = 1; for (int i = 0; i < 60; i++) G3(text, , , , ) printf("g %s %016llx\n", text, (unsigned long long) h); }
#define ALL4(op, w) G(#op " " w "9," w "10," w "11," w "12") G(#op " " w "10," w "10," w "11," w "10") G(#op " " w "9," w "zr," w "11," w "12") G(#op " " w "9," w "10," w "zr," w "12") G(#op " " w "9," w "10," w "11," w "zr") G(#op " " w "zr," w "10," w "11," w "12")
#define LONG4(op) G(#op " x9,w10,w11,x12") G(#op " x10,w10,w10,x10") G(#op " x9,wzr,w11,x12") G(#op " x9,w10,w11,xzr") G(#op " xzr,w10,w11,x9")
#define ALL3(op, w) G(#op " " w "9," w "10," w "11") G(#op " " w "11," w "10," w "11") G(#op " " w "9," w "zr," w "11") G(#op " " w "9," w "10," w "zr") G(#op " " w "zr," w "10," w "11")
#define ROT(w, n) G("ror " w "9," w "10,#" #n) G("extr " w "9," w "10," w "11,#" #n) G("extr " w "10," w "10," w "11,#" #n) G("extr " w "9," w "zr," w "11,#" #n) G("extr " w "9," w "10," w "zr,#" #n)
// ---- memory: base and index chosen so that accesses cross a page in both directions
static uint8_t *page;
static const int32_t idx[] = {0, 1, 8, 15, 4080, 4085, 4088, 4090, 4093, 4095, 4096, -1, -16, -4090};
#define MEM_ONE(text) { uint64_t x[4] = {(uint64_t) (page + 65536 * 2), wrap | (uint32_t) idx[k], special(), special()}; regs_t r; fill(&r); \
    if (!wrap) x[1] = (uint64_t) (int64_t) idx[k]; \
    asm volatile(LOADV "ldp x9,x10,[%1]\n ldp x11,x12,[%1,#16]\n" text "\n stp x9,x10,[%1]\n stp x11,x12,[%1,#16]\n" SAVEV :: "r"(&r), "r"(x) : "x9","x10","x11","x12", CLOBV); \
    if (x[0] - (uint64_t) page < 65536 * 5) x[0] -= (uint64_t) page; h = hash_mem(h, x, sizeof(x)); h = hash_mem(h, &r, sizeof(r)); }
#define M(text, ext) { uint64_t h = 1; uint64_t wrap = ext ? 0xdead000000000000ull : 0; \
    for (unsigned k = 0; k < sizeof(idx) / sizeof(*idx); k++) { if (ext == 1 && idx[k] < 0) continue; MEM_ONE(text) } \
    h = hash_mem(h, page + 65536 * 2 - 66000, 132000 + 66000); printf("m %s %016llx\n", text, (unsigned long long) h); }
#define MX(op, r, s) M(op " " r ",[x9,x10]", 0) M(op " " r ",[x9,x10,lsl #" #s "]", 0) M(op " " r ",[x9,w10,uxtw]", 1) M(op " " r ",[x9,w10,uxtw #" #s "]", 1) \
    M(op " " r ",[x9,w10,sxtw]", 2) M(op " " r ",[x9,w10,sxtw #" #s "]", 2) M(op " " r ",[x9,x10,sxtx]", 0) M(op " " r ",[x9,x10,sxtx #" #s "]", 0) M(op " " r ",[x9,xzr]", 0)
#define SPM(op, r) { uint64_t h = 1; for (int i = 0; i < 8; i++) { regs_t q; fill(&q); uint64_t y = i * 8; asm volatile(LOADV "mov x11,%0\n mov x12,sp\n sub sp,sp,#256\n and sp,x12,#~15\n sub sp,sp,#256\n stp q5,q6,[sp,#64]\n stp q6,q7,[sp,#96]\n stp q4,q5,[sp,#32]\n stp q3,q4,[sp]\n mov x10,%1\n" \
    op " " r ",[sp,x10]\n " op " " r ",[sp,#32]\n" op " " r ",[sp],#16\n " op " " r ",[sp,#16]!\n ldp q5,q6,[sp]\n mov sp,x12\n mov %0,x11\n" SAVEV :: "r"(&q), "r"(y) : "x10","x11","x12", CLOBV); h = hash_mem(h, &q, sizeof(q)); } printf("sp " op " " r " %016llx\n", (unsigned long long) h); }
int main(void) {
    setvbuf(stdout, NULL, _IOFBF, 1 << 16);
#define VEC(kind, op) t_##op();
#include "native-ops.h"
#undef VEC
    t_sshr(); t_ushr(); t_ssra(); t_usra(); t_shl(); t_sri(); t_sli(); t_sshr_d(); t_ushr_d(); t_shl_d(); t_sshll(); t_ushll(); t_sshll2(); t_ushll2();
    t_shrn(); t_shrn2(); t_ssra_d(); t_usra_d(); t_sri_d(); t_sli_d();
    EXT1(0) EXT1(1) EXT1(2) EXT1(3) EXT1(4) EXT1(5) EXT1(6) EXT1(7) EXT1(8) EXT1(9) EXT1(10) EXT1(11) EXT1(12) EXT1(13) EXT1(14) EXT1(15)
    { uint64_t h = 1; for (int i = 0; i < 60; i++) { regs_t r; fill(&r);   // AES rounds, fused and not quite fusible pairs
        asm volatile(".arch_extension crypto\n" LOADV "aese v0.16b,v1.16b\n aesmc v0.16b,v0.16b\n aese v2.16b,v1.16b\n aesmc v3.16b,v2.16b\n aesd v4.16b,v5.16b\n aesimc v4.16b,v4.16b\n aesd v6.16b,v6.16b\n aesimc v6.16b,v6.16b\n aese v7.16b,v5.16b\n aesimc v7.16b,v7.16b\n" SAVEV :: "r"(&r) : CLOBV);
        h = hash_mem(h, &r, sizeof(r)); } printf("aes-rounds %016llx\n", (unsigned long long) h); }
    ALL4(madd, "w") ALL4(madd, "x") ALL4(msub, "w") ALL4(msub, "x") LONG4(smaddl) LONG4(smsubl) LONG4(umaddl) LONG4(umsubl) ALL3(smulh, "x") ALL3(umulh, "x")
    ALL3(mul, "w") ALL3(mul, "x")
    ALL3(add, "w") ALL3(add, "x") ALL3(sub, "w") ALL3(sub, "x") ALL3(and, "w") ALL3(and, "x") ALL3(bic, "w") ALL3(bic, "x") ALL3(orr, "w") ALL3(orr, "x")
    ALL3(orn, "w") ALL3(orn, "x") ALL3(eor, "w") ALL3(eor, "x") ALL3(eon, "w") ALL3(eon, "x")
    G("add w9,w10,w11,lsl #31") G("sub x9,x10,x11,asr #63") G("eor w9,w10,w11,ror #7") G("adds x9,x10,x11,lsr #3\n cset x12,cs") G("bics w9,w10,w11,ror #1\n cset x12,mi")
    ROT("w", 0) ROT("w", 1) ROT("w", 7) ROT("w", 16) ROT("w", 25) ROT("w", 31) ROT("x", 0) ROT("x", 1) ROT("x", 14) ROT("x", 32) ROT("x", 41) ROT("x", 63)
#define BF(op, w, a, b) G(op " " w "9," w "10,#" #a ",#" #b) G(op " " w "10," w "10,#" #a ",#" #b) G(op " " w "9," w "zr,#" #a ",#" #b) G(op " " w "zr," w "10,#" #a ",#" #b)
#define BFS(w, a, b) BF("ubfm", w, a, b) BF("sbfm", w, a, b) BF("bfm", w, a, b)
    BFS("w", 0, 0) BFS("w", 0, 7) BFS("w", 0, 15) BFS("w", 0, 31) BFS("w", 5, 31) BFS("w", 31, 31) BFS("w", 31, 0) BFS("w", 9, 8) BFS("w", 8, 9) BFS("w", 24, 7) BFS("w", 1, 0) BFS("w", 31, 30)
    BFS("x", 0, 0) BFS("x", 0, 7) BFS("x", 0, 15) BFS("x", 0, 31) BFS("x", 0, 63) BFS("x", 5, 63) BFS("x", 63, 63) BFS("x", 63, 0) BFS("x", 9, 8) BFS("x", 8, 40) BFS("x", 40, 31) BFS("x", 1, 0) BFS("x", 63, 62) BFS("x", 32, 31)
#define AI(op, w) G(op " " w "9," w "10,#0") G(op " " w "9," w "10,#4095") G(op " " w "10," w "10,#1") G(op " " w "9," w "10,#1,lsl #12") G(op " " w "9," w "10,#4095,lsl #12")
    AI("add", "w") AI("add", "x") AI("sub", "w") AI("sub", "x") G("mov w9,w10") G("mov x9,x10") G("mov w9,w9") G("mov x9,xzr") G("mov w9,wzr") G("orr xzr,xzr,x10")
    G("mov x12,sp\n sub sp,sp,#48\n sub x9,x12,#48\n mov x10,sp\n sub x9,x9,x10\n add sp,sp,#1,lsl #12\n sub sp,sp,#1,lsl #12\n add sp,sp,#48\n mov x10,sp\n sub x12,x12,x10\n mov x10,#0") G("add w9,wsp,#16\n mov w10,wsp\n sub w9,w9,w10\n mov w10,#0")
#define FL(text) G("cmp x12,x13\n" text "\n cset x12,mi\n cset x13,vs\n") G("subs w12,w12,w13\n" text "\n cset x12,eq\n cset x13,cs\n") G("adds x12,x12,x12\n" text "\n cset x12,hi\n cset x13,lt\n")
#define CO(c) FL("csel w9,w10,w11," c) FL("csel x9,x10,x11," c) FL("csinc w9,w10,wzr," c) FL("csinc x9,xzr,x11," c) FL("csinv w9,w10,w11," c) FL("csinv x10,x10,x11," c) FL("csneg w9,w10,w11," c) FL("csneg x11,x10,x11," c) FL("csel xzr,x10,x11," c) \
    FL("ccmp x10,x11,#5," c) FL("ccmp w10,w11,#10," c) FL("ccmn x10,x11,#15," c) FL("ccmn w10,w11,#0," c) FL("ccmp x10,#31,#3," c) FL("ccmp w10,#0,#12," c) FL("ccmn x10,#1,#9," c) FL("ccmn w10,#17,#6," c) FL("ccmp xzr,x11,#1," c) FL("ccmp w10,wzr,#2," c)
    CO("eq") CO("ne") CO("cs") CO("cc") CO("mi") CO("pl") CO("vs") CO("vc") CO("hi") CO("ls") CO("ge") CO("lt") CO("gt") CO("le") CO("al")
#define S2(op) FL(#op " w9,w10,w11") FL(#op " x9,x10,x11") FL(#op " x10,x10,x10") FL(#op " w9,wzr,w11") FL(#op " x9,x10,xzr") FL(#op " xzr,x10,x11")
    S2(adc) S2(adcs) S2(sbc) S2(sbcs) S2(udiv) S2(sdiv) S2(lsl) S2(lsr) S2(asr) S2(ror)
#define S1(op) G(#op " w9,w10") G(#op " x9,x10") G(#op " x10,x10") G(#op " w9,wzr") G(#op " xzr,x10")
    S1(rbit) S1(rev16) S1(rev) S1(clz) S1(cls) G("rev32 x9,x10") G("rev32 x10,x10")
    page = mmap(NULL, 65536 * 5, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (page == MAP_FAILED) return 1;
    for (size_t i = 0; i < 65536 * 5; i += 8) { uint64_t v = rnd(); memcpy(page + i, &v, 8); }
    MX("ldrh", "w11", 1) MX("ldr", "w11", 2) MX("ldr", "x11", 3) MX("ldrsh", "x11", 1) MX("ldrsw", "x11", 2) MX("ldrsh", "w11", 1) MX("ldr", "h1", 1) MX("ldr", "s1", 2) MX("ldr", "d1", 3) MX("ldr", "q1", 4)
    MX("strh", "w11", 1) MX("str", "w11", 2) MX("str", "x11", 3) MX("str", "h1", 1) MX("str", "s1", 2) MX("str", "d1", 3) MX("str", "q1", 4) MX("str", "xzr", 3) MX("ldr", "xzr", 3) MX("strh", "wzr", 1)
    MX("ldr", "x9", 3) MX("ldr", "x10", 3) MX("str", "x10", 3)
#define MB(op, r) M(op " " r ",[x9,x10]", 0) M(op " " r ",[x9,w10,uxtw]", 1) M(op " " r ",[x9,w10,sxtw]", 2) M(op " " r ",[x9,x10,lsl #0]", 0) M(op " " r ",[x9,w10,sxtw #0]", 2)
    MB("ldrb", "w11") MB("ldrsb", "x11") MB("ldrsb", "w11") MB("ldr", "b1") MB("strb", "w11") MB("str", "b1") MB("strb", "wzr")
#define MI(op, uop, r, s) M(op " " r ",[x9]", 0) M(op " " r ",[x9,#" #s "]", 0) M(op " " r ",[x9],#-9", 0) M(op " " r ",[x9,#-7]!", 0) M(op " " r ",[x9],#255", 0) M(op " " r ",[x9,#-256]!", 0) M(uop " " r ",[x9,#-3]", 0) M(uop " " r ",[x9,#253]", 0)
    MI("ldr", "ldur", "s1", 4092) MI("ldr", "ldur", "d1", 4088) MI("ldr", "ldur", "q1", 65520) MI("str", "stur", "s1", 16380) MI("str", "stur", "d1", 32760) MI("str", "stur", "q1", 4080)
    // LD1-LD4/ST1-ST4, LD1R and single lanes: every arrangement, no writeback, post-index by the size and by a register
#define MS(op, regs, size) M(op " {" regs "},[x9]", 0) M(op " {" regs "},[x9],#" #size, 0) M(op " {" regs "},[x9],x10", 0)
#define MS1(op, t, b) MS(op, "v1." t, b) M(op " {v1." t ",v2." t "},[x9]", 0) MS(op, "v1." t "-v3." t, b * 3) MS(op, "v0." t "-v3." t, b * 4) MS(op, "v1." t ",v2." t, b * 2)
#define MOFF(op, regs, off) M("add x9,x9,#" #off "\n " op " {" regs "},[x9]", 0) M("sub x9,x9,#" #off "\n " op " {" regs "},[x9]", 0)
#define MSN(op, n) MS(#op #n, REGS##n("8b"), n * 8) MS(#op #n, REGS##n("16b"), n * 16) MS(#op #n, REGS##n("4h"), n * 8) MS(#op #n, REGS##n("8h"), n * 16) MS(#op #n, REGS##n("2s"), n * 8) \
    MS(#op #n, REGS##n("4s"), n * 16) MS(#op #n, REGS##n("2d"), n * 16) MOFF(#op #n, REGS##n("4s"), 1) MOFF(#op #n, REGS##n("2d"), 7) MOFF(#op #n, REGS##n("16b"), 31) MOFF(#op #n, REGS##n("8h"), 63)
#define REGS2(t) "v1." t ",v2." t
#define REGS3(t) "v1." t "-v3." t
#define REGS4(t) "v2." t "-v5." t
    MSN(ld, 2) MSN(ld, 3) MSN(ld, 4) MSN(st, 2) MSN(st, 3) MSN(st, 4)
    MS1("ld1", "16b", 16) MS1("ld1", "8b", 8) MS1("ld1", "4s", 16) MS1("ld1", "2d", 16) MS1("ld1", "1d", 8) MS1("st1", "16b", 16) MS1("st1", "8b", 8) MS1("st1", "8h", 16) MS1("st1", "1d", 8)
    MOFF("ld1", "v0.16b-v3.16b", 1) MOFF("ld1", "v0.16b-v3.16b", 33) MOFF("st1", "v0.16b-v3.16b", 63) MOFF("st1", "v0.16b-v3.16b", 17) MOFF("ld1", "v0.2d", 9)
    MS("ld1r", "v1.8b", 1) MS("ld1r", "v1.16b", 1) MS("ld1r", "v1.4h", 2) MS("ld1r", "v1.8h", 2) MS("ld1r", "v1.2s", 4) MS("ld1r", "v1.4s", 4) MS("ld1r", "v1.1d", 8) MS("ld1r", "v1.2d", 8)
#define ML(op, e, l, b) M(op " {v1." e "}[" #l "],[x9]", 0) M(op " {v1." e "}[" #l "],[x9],#" #b, 0) M(op " {v1." e "}[" #l "],[x9],x10", 0)
#define MLS(op) ML(op, "b", 0, 1) ML(op, "b", 7, 1) ML(op, "b", 13, 1) ML(op, "h", 1, 2) ML(op, "h", 6, 2) ML(op, "s", 0, 4) ML(op, "s", 3, 4) ML(op, "d", 0, 8) ML(op, "d", 1, 8)
    MLS("ld1") MLS("st1")
    { uint64_t h = 1; for (int i = 0; i < 80; i++) { regs_t r; fill(&r);   // lists that wrap from v31 to v0
        asm volatile(LOADV "mov v30.16b,v4.16b\n mov v31.16b,v5.16b\n ld1 {v31.16b,v0.16b,v1.16b,v2.16b},[%1]\n st1 {v30.16b,v31.16b,v0.16b,v1.16b},[%1]\n ld4 {v31.4s,v0.4s,v1.4s,v2.4s},[%1]\n"
            "mov v6.16b,v31.16b\n" SAVEV :: "r"(&r), "r"(page + 65536 * 2 + 4096 - 61 + i) : "v30", "v31", CLOBV); h = hash_mem(h, &r, sizeof(r)); } printf("wrap %016llx\n", (unsigned long long) h); }
#define X1(text) { uint64_t h = 1; for (int i = 0; i < 60; i++) { regs_t r; fill(&r); uint64_t x = special(); \
        asm volatile(LOADV "mov x9,%1\n" text "\n mov %1,x9\n" SAVEV :: "r"(&r), "r"(x) : "x9", CLOBV); h = hash_mem(h, &r, sizeof(r)); } printf("x %s %016llx\n", text, (unsigned long long) h); }
#define X2(text) { uint64_t h = 1; for (int i = 0; i < 60; i++) { regs_t r; fill(&r); uint64_t x = 0; \
        asm volatile(LOADV text "\n mov %0,x9\n" : "+r"(x) : [r] "r"(&r) : "x9", CLOBV); h = hash_mem(h, &x, 8); } printf("x %s %016llx\n", text, (unsigned long long) h); }
    X1("fmov v1.d[1],x9") X1("fmov v1.d[1],xzr") X1("fmov d1,x9") X1("mov v3.d[1],x9") X1("mov v3.s[2],w9") X1("dup v2.4s,w9")
#undef LOADV
#define LOADV "ldp q0,q1,[%[r]]\n"
    X2("fmov x9,v1.d[1]") X2("fmov x9,d0") X2("smov x9,v1.b[13]") X2("smov w9,v1.h[7]") X2("smov x9,v1.s[3]") X2("umov w9,v1.b[9]") X2("mov x9,v1.d[1]")
#undef LOADV
#define LOADV "ldp q0,q1,[%0]\n ldp q2,q3,[%0,#32]\n ldp q4,q5,[%0,#64]\n ldp q6,q7,[%0,#96]\n"
#define SC(op, n) { uint64_t h = 1; for (int i = 0; i < 60; i++) { regs_t r; fill(&r); asm volatile(LOADV op " d1,d2,#" #n "\n " op " d4,d4,#" #n "\n" SAVEV :: "r"(&r) : CLOBV); h = hash_mem(h, &r, sizeof(r)); } printf("s " op " " #n " %016llx\n", (unsigned long long) h); }
#define SCN(op) SC(op, 1) SC(op, 8) SC(op, 32) SC(op, 63)
    SCN("ushr") SCN("sshr") SCN("usra") SCN("ssra") SCN("urshr") SCN("srshr") SCN("shl") SCN("sli") SCN("sri") SC("ushr", 64) SC("sri", 64) SC("shl", 0)
    SPM("ldr", "q1") SPM("ldr", "d1") SPM("ldr", "s1") SPM("str", "q1") SPM("str", "d1") SPM("str", "s1")
    return 0;
}
