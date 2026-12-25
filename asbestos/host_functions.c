// Host versions of guest library functions (host_functions.h).
//
// Each one computes what the guest function computes, from the same arguments
// in the same registers, and leaves the other registers alone. It returns false,
// having changed nothing, whenever something is out of the ordinary (memory that
// is not there or not writable, a size out of range): the guest's own code then
// runs from its first instruction and does whatever it does.
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <stddef.h>
#include "asbestos/asbestos.h"
#include "asbestos/host_functions.h"
#include "emu/cpu.h"
#include "emu/tlb.h"
#ifdef __aarch64__
#include <arm_neon.h>

typedef __uint128_t u128;
typedef uint64_t u64;
typedef uint32_t u32;
typedef uint8_t u8;

// ---- guest memory

struct ctx { struct cpu_state *cpu; struct tlb *tlb; addr_t end; bool volatile *copying; };   // end: after the guest's version
// Where to go on if guest memory faults on the host, while it is being touched.
static __thread uintptr_t volatile call_sp;
static __thread bool volatile copying;
static void copy(struct ctx *c, void *to, const void *from, size_t size) {
    bool volatile *flag = c->copying;
    *flag = true;
    __asm__ volatile("" : : : "memory");
    memmove(to, from, size);
    __asm__ volatile("" : : : "memory");
    *flag = false;
}
#define ARG(n) (c->cpu->regs[n])

static void fill(struct ctx *c, void *to, int byte, size_t size) {
    bool volatile *flag = c->copying;
    *flag = true;
    __asm__ volatile("" : : : "memory");
    memset(to, byte, size);
    __asm__ volatile("" : : : "memory");
    *flag = false;
}

static bool in(struct ctx *c, void *to, addr_t from, size_t size) {
    for (char *p = to; size;) {
        size_t part = PAGE_SIZE - PGOFFSET(from);
        if (part > size) part = size;
        const void *host = __tlb_read_ptr(c->tlb, from);
        if (!host) return false;
        copy(c, p, host, part);
        p += part; from += part; size -= part;
    }
    return true;
}
static bool tlb_page_changes(const struct tlb *tlb, addr_t to) { return tlb->dirty_page != TLB_PAGE_EMPTY && tlb->dirty_page != TLB_PAGE(to); }
static bool writable(struct ctx *c, addr_t to, size_t size) {
    if (!size) return true;
    for (addr_t page = TLB_PAGE(to); page <= TLB_PAGE(to + size - 1); page += PAGE_SIZE) {
        if (!__tlb_write_ptr(c->tlb, page)) return false;
        asbestos_flush_dirty_page(c->tlb);
    }
    return true;
}
// Only after writable(): a write is all or nothing.
static bool out(struct ctx *c, addr_t to, const void *from, size_t size) {
    for (const char *p = from; size;) {
        size_t part = PAGE_SIZE - PGOFFSET(to);
        if (part > size) part = size;
        void *host = __tlb_write_ptr(c->tlb, to);
        if (!host) return false;
        copy(c, host, p, part);
        p += part; to += part; size -= part;
        if (size) asbestos_flush_dirty_page(c->tlb);
    }
    return true;
}
static bool put(struct ctx *c, addr_t to, const void *from, size_t size) {
    return PGOFFSET(to) + size <= PAGE_SIZE ? out(c, to, from, size) : writable(c, to, size) && out(c, to, from, size);
}
static void wipe(void *p, size_t size) { memset(p, 0, size); __asm__ volatile("" : : "r"(p) : "memory"); }

// ---- arithmetic modulo 2^255 - 19, five limbs of 51 bits, constant time

#define M51 (((u64) 1 << 51) - 1)
typedef struct { u64 v[5]; } fe;   // limbs below 2^52 after every operation

static u64 load64(const u8 *p) { u64 v; memcpy(&v, p, 8); return v; }
// All 256 bits count, as in OpenSSH's reference code.
static fe fe_load(const u8 b[32]) {
    u64 a = load64(b), d = load64(b + 8), e = load64(b + 16), f = load64(b + 24);
    fe r = {{(a & M51) + 19 * (f >> 63), (a >> 51 | d << 13) & M51, (d >> 38 | e << 26) & M51, (e >> 25 | f << 39) & M51, f >> 12 & M51}};
    return r;
}
static fe fe_carry(fe a) {
    u64 c = 0;
    for (int i = 0; i < 5; i++) { a.v[i] += c; c = a.v[i] >> 51; a.v[i] &= M51; }
    a.v[0] += 19 * c;
    return a;
}
static void fe_store(u8 b[32], fe a) {
    a = fe_carry(fe_carry(a));
    u64 q = (a.v[0] + 19) >> 51;
    for (int i = 1; i < 5; i++) q = (a.v[i] + q) >> 51;
    a.v[0] += 19 * q;
    for (int i = 0; i < 4; i++) { a.v[i + 1] += a.v[i] >> 51; a.v[i] &= M51; }
    a.v[4] &= M51;
    u64 w[4] = {a.v[0] | a.v[1] << 51, a.v[1] >> 13 | a.v[2] << 38, a.v[2] >> 26 | a.v[3] << 25, a.v[3] >> 39 | a.v[4] << 12};
    memcpy(b, w, 32);
}
static fe fe_add(fe a, fe b) { for (int i = 0; i < 5; i++) a.v[i] += b.v[i]; return fe_carry(a); }
static fe fe_sub(fe a, fe b) {   // + 8p keeps every limb positive
    a.v[0] += (M51 - 18) * 8 - b.v[0];
    for (int i = 1; i < 5; i++) a.v[i] += M51 * 8 - b.v[i];
    return fe_carry(a);
}
static fe fe_reduce(const u128 t[5]) {
    fe r; u128 c = 0;
    for (int i = 0; i < 5; i++) { c += t[i]; r.v[i] = (u64) c & M51; c >>= 51; }
    c = c * 19 + r.v[0];
    r.v[0] = (u64) c & M51; r.v[1] += (u64) (c >> 51);
    return r;
}
static fe fe_mul(fe a, fe b) {
    u64 a0 = a.v[0], a1 = a.v[1], a2 = a.v[2], a3 = a.v[3], a4 = a.v[4], b0 = b.v[0], b1 = b.v[1], b2 = b.v[2], b3 = b.v[3], b4 = b.v[4];
    u64 c1 = 19 * b1, c2 = 19 * b2, c3 = 19 * b3, c4 = 19 * b4;
    u128 t[5] = {
        (u128) a0 * b0 + (u128) a1 * c4 + (u128) a2 * c3 + (u128) a3 * c2 + (u128) a4 * c1,
        (u128) a0 * b1 + (u128) a1 * b0 + (u128) a2 * c4 + (u128) a3 * c3 + (u128) a4 * c2,
        (u128) a0 * b2 + (u128) a1 * b1 + (u128) a2 * b0 + (u128) a3 * c4 + (u128) a4 * c3,
        (u128) a0 * b3 + (u128) a1 * b2 + (u128) a2 * b1 + (u128) a3 * b0 + (u128) a4 * c4,
        (u128) a0 * b4 + (u128) a1 * b3 + (u128) a2 * b2 + (u128) a3 * b1 + (u128) a4 * b0,
    };
    return fe_reduce(t);
}
static fe fe_sq(fe a) {
    u64 a0 = a.v[0], a1 = a.v[1], a2 = a.v[2], a3 = a.v[3], a4 = a.v[4], d0 = 2 * a0, d1 = 2 * a1, d2 = 2 * a2, d3 = 2 * a3, e3 = 19 * a3, e4 = 19 * a4;
    u128 t[5] = {
        (u128) a0 * a0 + (u128) d1 * e4 + (u128) d2 * e3,
        (u128) d0 * a1 + (u128) d2 * e4 + (u128) a3 * e3,
        (u128) d0 * a2 + (u128) a1 * a1 + (u128) d3 * e4,
        (u128) d0 * a3 + (u128) d1 * a2 + (u128) a4 * e4,
        (u128) d0 * a4 + (u128) d1 * a3 + (u128) a2 * a2,
    };
    return fe_reduce(t);
}
static fe fe_sqn(fe a, int n) { while (n--) a = fe_sq(a); return a; }
static fe fe_small(fe a, u32 k) { u128 t[5]; for (int i = 0; i < 5; i++) t[i] = (u128) a.v[i] * k; return fe_reduce(t); }
static fe fe_pow250(fe z, fe *z11) {   // z^(2^250 - 1)
    fe z2 = fe_sq(z), z9 = fe_mul(fe_sqn(z2, 2), z);
    *z11 = fe_mul(z9, z2);
    fe a = fe_mul(fe_sq(*z11), z9), b = fe_mul(fe_sqn(a, 5), a), d = fe_mul(fe_sqn(b, 10), b);
    d = fe_mul(fe_sqn(d, 20), d);
    d = fe_mul(fe_sqn(d, 10), b);
    fe e = fe_mul(fe_sqn(d, 50), d);
    e = fe_mul(fe_sqn(e, 100), e);
    return fe_mul(fe_sqn(e, 50), d);
}
static fe fe_invert(fe z) { fe z11, a = fe_pow250(z, &z11); return fe_mul(fe_sqn(a, 5), z11); }
static void fe_cswap(fe *a, fe *b, u64 swap) {
    for (int i = 0; i < 5; i++) { u64 x = (0 - swap) & (a->v[i] ^ b->v[i]); a->v[i] ^= x; b->v[i] ^= x; }
}

// crypto_scalarmult_curve25519(q, n, p)
static bool hf_x25519(struct ctx *c) {
    u8 n[32], p[32], q[32];
    if (!in(c, n, ARG(1), 32) || !in(c, p, ARG(2), 32)) return false;
    n[0] &= 248; n[31] = (n[31] & 127) | 64;
    fe x1 = fe_carry(fe_load(p)), x2 = {{1}}, z2 = {{0}}, x3 = x1, z3 = {{1}};
    u64 swap = 0;
    for (int t = 254; t >= 0; t--) {
        u64 bit = n[t >> 3] >> (t & 7) & 1;
        fe_cswap(&x2, &x3, swap ^ bit); fe_cswap(&z2, &z3, swap ^ bit);
        swap = bit;
        fe a = fe_add(x2, z2), b = fe_sub(x2, z2), aa = fe_sq(a), bb = fe_sq(b), e = fe_sub(aa, bb);
        fe da = fe_mul(fe_sub(x3, z3), a), cb = fe_mul(fe_add(x3, z3), b);
        x3 = fe_sq(fe_add(da, cb)); z3 = fe_mul(x1, fe_sq(fe_sub(da, cb)));
        x2 = fe_mul(aa, bb); z2 = fe_mul(e, fe_add(aa, fe_small(e, 121665)));
    }
    fe_cswap(&x2, &x3, swap); fe_cswap(&z2, &z3, swap);
    fe_store(q, fe_mul(x2, fe_invert(z2)));
    bool ok = put(c, ARG(0), q, 32);
    wipe(n, sizeof n); wipe(&x2, sizeof x2); wipe(&z2, sizeof z2);
    if (ok) ARG(0) = 0;
    return ok;
}

// ---- Ed25519, OpenSSH's reference code: a field element is 32 bytes, each in
// a u32, not always carried through

static fe fe_unlimb(const u32 v[32]) {
    uint32x4_t x[8], any = vdupq_n_u32(0);
    for (int i = 0; i < 8; i++) { x[i] = vld1q_u32(v + 4 * i); any = vorrq_u32(any, x[i]); }
    u8 b[32];
    if (vmaxvq_u32(any) < 256) {
        for (int i = 0; i < 2; i++) {
            uint16x8_t lo = vcombine_u16(vmovn_u32(x[4 * i]), vmovn_u32(x[4 * i + 1])), hi = vcombine_u16(vmovn_u32(x[4 * i + 2]), vmovn_u32(x[4 * i + 3]));
            vst1q_u8(b + 16 * i, vcombine_u8(vmovn_u16(lo), vmovn_u16(hi)));
        }
        return fe_load(b);
    }
    u64 carry = 0;
    for (int i = 0; i < 32; i++) { carry += v[i]; b[i] = (u8) carry; carry >>= 8; }
    fe r = fe_load(b);
    r.v[0] += 38 * carry;
    return fe_carry(r);
}
static void fe_limb(u32 v[32], fe a) {
    u8 b[32];
    fe_store(b, a);
    for (int i = 0; i < 2; i++) {
        uint8x16_t x = vld1q_u8(b + 16 * i);
        uint16x8_t lo = vmovl_u8(vget_low_u8(x)), hi = vmovl_u8(vget_high_u8(x));
        vst1q_u32(v + 16 * i, vmovl_u16(vget_low_u16(lo))); vst1q_u32(v + 16 * i + 4, vmovl_u16(vget_high_u16(lo)));
        vst1q_u32(v + 16 * i + 8, vmovl_u16(vget_low_u16(hi))); vst1q_u32(v + 16 * i + 12, vmovl_u16(vget_high_u16(hi)));
    }
}
static bool fe_in(struct ctx *c, fe *r, addr_t from, int n) {
    u32 v[4][32];
    if (!in(c, v, from, (size_t) n * 128)) return false;
    for (int i = 0; i < n; i++) r[i] = fe_unlimb(v[i]);
    return true;
}
static bool fe_out(struct ctx *c, addr_t to, const fe *a, int n) {
    u32 v[4][32];
    for (int i = 0; i < n; i++) fe_limb(v[i], a[i]);
    return put(c, to, v, (size_t) n * 128);
}
#define FE1(name, expression) static bool hf_##name(struct ctx *c) { \
    fe a; if (!fe_in(c, &a, ARG(1), 1)) return false; \
    fe r = expression; return fe_out(c, ARG(0), &r, 1); }
#define FE2(name, expression) static bool hf_##name(struct ctx *c) { \
    fe a, b; if (!fe_in(c, &a, ARG(1), 1) || !fe_in(c, &b, ARG(2), 1)) return false; \
    fe r = expression; return fe_out(c, ARG(0), &r, 1); }
FE2(fe25519_mul, fe_mul(a, b))
FE2(fe25519_add, fe_add(a, b))
FE2(fe25519_sub, fe_sub(a, b))
FE1(fe25519_square, fe_sq(a))

// The carry chains by themselves (reduce_add_sub, reduce_mul, freeze) work on r in place.
static bool hf_fe25519_carry(struct ctx *c) {
    fe a; if (!fe_in(c, &a, ARG(0), 1)) return false;
    return fe_out(c, ARG(0), &a, 1);
}

// Points: X Y Z T in memory (ge25519_p3); a sum not yet multiplied out: X Z Y T (p1p1)
typedef struct { fe x, y, z, t; } p3;
typedef struct { fe x, z, y, t; } p1;
static const fe ed_2d = {{0x69b9426b2f159, 0x35050762add7a, 0x3cf44c0038052, 0x6738cc7407977, 0x2406d9dc56dff}};
static p1 ge_dbl(const p3 *p) {
    fe a = fe_sq(p->x), b = fe_sq(p->y), cc = fe_sq(p->z), d = fe_sub((fe) {{0}}, a);
    p1 r;
    r.x = fe_sub(fe_sub(fe_sq(fe_add(p->x, p->y)), a), b);
    r.z = fe_add(d, b);
    r.t = fe_sub(r.z, fe_add(cc, cc));
    r.y = fe_sub(d, b);
    return r;
}
static p1 ge_add(const p3 *p, const p3 *q) {
    fe a = fe_mul(fe_sub(p->y, p->x), fe_sub(q->y, q->x)), b = fe_mul(fe_add(p->x, p->y), fe_add(q->x, q->y));
    fe cc = fe_mul(fe_mul(p->t, q->t), ed_2d), d = fe_mul(p->z, q->z);
    d = fe_add(d, d);
    return (p1) {.x = fe_sub(b, a), .t = fe_sub(d, cc), .z = fe_add(d, cc), .y = fe_add(b, a)};
}
static p3 ge_p3(const p1 *p) { return (p3) {fe_mul(p->x, p->t), fe_mul(p->y, p->z), fe_mul(p->z, p->t), fe_mul(p->x, p->y)}; }

static bool hf_ge25519_dbl_p1p1(struct ctx *c) {
    p3 p; if (!fe_in(c, &p.x, ARG(1), 3)) return false;
    p1 r = ge_dbl(&p); return fe_out(c, ARG(0), &r.x, 4);
}
static bool hf_ge25519_add_p1p1(struct ctx *c) {
    p3 p, q; if (!fe_in(c, &p.x, ARG(1), 4) || !fe_in(c, &q.x, ARG(2), 4)) return false;
    p1 r = ge_add(&p, &q); return fe_out(c, ARG(0), &r.x, 4);
}
// ge25519_pack(r, p)
static bool hf_ge25519_pack(struct ctx *c) {
    fe p[3]; if (!fe_in(c, p, ARG(1), 3)) return false;
    fe z = fe_invert(p[2]);
    u8 x[32], y[32];
    fe_store(x, fe_mul(p[0], z)); fe_store(y, fe_mul(p[1], z));
    y[31] ^= (u8) (x[0] << 7);
    return put(c, ARG(0), y, 32);
}
// ge25519_scalarmult_base(r, s): the guest adds up a table of 425 points. Here
// four bits at a time from 16 multiples, picked in constant time.
static const p3 ed_base = {
    {{0x62d608f25d51a, 0x412a4b4f6592a, 0x75b7171a4b31d, 0x1ff60527118fe, 0x216936d3cd6e5}},
    {{0x6666666666658, 0x4cccccccccccc, 0x1999999999999, 0x3333333333333, 0x6666666666666}},
    {{1}},
    {{0x68ab3a5b7dda3, 0x00eea2a5eadbb, 0x2af8df483c27e, 0x332b375274732, 0x67875f0fd78b7}},
};
static bool hf_ge25519_scalarmult_base(struct ctx *c) {
    u32 limb[32];
    if (!in(c, limb, ARG(1), sizeof limb)) return false;
    for (int i = 0; i < 32; i++) if (limb[i] > 255) return false;
    p3 table[16];
    memset(table, 0, sizeof table[0]);
    table[0].y.v[0] = table[0].z.v[0] = 1; table[1] = ed_base;
    for (int i = 2; i < 16; i++) { p1 s = ge_add(&table[i - 1], &ed_base); table[i] = ge_p3(&s); }
    p3 r = table[0];
    for (int i = 63; i >= 0; i--) {
        if (i != 63) for (int k = 0; k < 4; k++) { p1 d = ge_dbl(&r); r = ge_p3(&d); }
        u32 digit = limb[i >> 1] >> (i & 1 ? 4 : 0) & 15;
        p3 q; memset(&q, 0, sizeof q);
        for (u32 k = 0; k < 16; k++) {
            u64 mask = 0 - (u64) (((digit ^ k) - 1) >> 31);
            const u64 *from = &table[k].x.v[0]; u64 *to = &q.x.v[0];
            for (int j = 0; j < 20; j++) to[j] |= from[j] & mask;
        }
        p1 s = ge_add(&r, &q); r = ge_p3(&s);
    }
    wipe(limb, sizeof limb);
    return fe_out(c, ARG(0), &r.x, 4);
}

// ---- Poly1305 and ChaCha20, the default SSH cipher

struct poly { u64 r0, r1, h0, h1, h2, s0, s1; };
static void poly_key(struct poly *p, const u8 k[32]) {
    *p = (struct poly) {load64(k) & 0x0ffffffc0fffffff, load64(k + 8) & 0x0ffffffc0ffffffc, 0, 0, 0, load64(k + 16), load64(k + 24)};
}
static void poly_blocks(struct poly *p, const u8 *m, size_t blocks, u64 pad) {
    u64 r0 = p->r0, r1 = p->r1, s1 = r1 + (r1 >> 2), h0 = p->h0, h1 = p->h1, h2 = p->h2;
    for (; blocks--; m += 16) {
        u128 d = (u128) h0 + load64(m);
        h0 = (u64) d; d = (u128) h1 + (u64) (d >> 64) + load64(m + 8);
        h1 = (u64) d; h2 += (u64) (d >> 64) + pad;
        // r1 is a multiple of four, so 2^128 r1 = 5/4 r1 (mod 2^130 - 5)
        u128 d0 = (u128) h0 * r0 + (u128) h1 * s1, d1 = (u128) h0 * r1 + (u128) h1 * r0 + (u128) h2 * s1;
        u64 d2 = h2 * r0;
        h0 = (u64) d0; d1 += (u64) (d0 >> 64);
        h1 = (u64) d1; d2 += (u64) (d1 >> 64);
        u64 c = (d2 >> 2) + (d2 & ~(u64) 3);
        h2 = d2 & 3;
        d = (u128) h0 + c; h0 = (u64) d;
        d = (u128) h1 + (u64) (d >> 64); h1 = (u64) d; h2 += (u64) (d >> 64);
    }
    p->h0 = h0; p->h1 = h1; p->h2 = h2;
}
static void poly_end(struct poly *p, u8 tag[16]) {
    u128 d = (u128) p->h0 + 5; u64 g0 = (u64) d;
    d = (u128) p->h1 + (u64) (d >> 64); u64 g1 = (u64) d;
    u64 mask = 0 - ((p->h2 + (u64) (d >> 64)) >> 2);   // h >= 2^130 - 5
    u64 h0 = (p->h0 & ~mask) | (g0 & mask), h1 = (p->h1 & ~mask) | (g1 & mask);
    d = (u128) h0 + p->s0; h0 = (u64) d; h1 += p->s1 + (u64) (d >> 64);
    memcpy(tag, &h0, 8); memcpy(tag + 8, &h1, 8);
}
#define BULK_MAX (16u << 20)   // larger requests stay with the guest: a signal should not wait long
// poly1305_auth(out, m, inlen, key)
static bool hf_poly1305_auth(struct ctx *c) {
    addr_t m = ARG(1); size_t left = ARG(2);
    u8 key[32], tag[16], buffer[1024];
    if (left > BULK_MAX || !in(c, key, ARG(3), 32)) return false;
    struct poly p; poly_key(&p, key);
    while (left) {
        size_t n = left < sizeof buffer ? left : sizeof buffer;
        if (!in(c, buffer, m, n)) return false;
        m += n; left -= n;
        poly_blocks(&p, buffer, n / 16, 1);
        if (n % 16) {
            u8 last[16] = {0};
            memcpy(last, buffer + n / 16 * 16, n % 16);
            last[n % 16] = 1;
            poly_blocks(&p, last, 1, 0);
        }
    }
    poly_end(&p, tag);
    bool ok = put(c, ARG(0), tag, 16);
    wipe(&p, sizeof p); wipe(key, sizeof key);
    return ok;
}

#define ROL(x, n) vsriq_n_u32(vshlq_n_u32(x, n), x, 32 - (n))
#define ROL16(x) vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(x)))
#define QUARTER(a, b, d, e) \
    a = vaddq_u32(a, b); e = veorq_u32(e, a); e = ROL16(e); d = vaddq_u32(d, e); b = veorq_u32(b, d); b = ROL(b, 12); \
    a = vaddq_u32(a, b); e = veorq_u32(e, a); e = ROL(e, 8); d = vaddq_u32(d, e); b = veorq_u32(b, d); b = ROL(b, 7)
// Four blocks at once.
static void chacha_xor4(u8 *b, const u32 key[8], const u32 counter[4]) {
    static const u32 sigma[4] = {0x61707865, 0x3320646e, 0x79622d32, 0x6b206574}, step[4] = {0, 1, 2, 3};
    uint32x4_t s[16], x[16];
    for (int i = 0; i < 4; i++) { s[i] = vdupq_n_u32(sigma[i]); s[12 + i] = vdupq_n_u32(counter[i]); }
    for (int i = 0; i < 8; i++) s[4 + i] = vdupq_n_u32(key[i]);
    s[12] = vaddq_u32(s[12], vld1q_u32(step));
    memcpy(x, s, sizeof x);
    for (int i = 0; i < 10; i++) {
        QUARTER(x[0], x[4], x[8], x[12]); QUARTER(x[1], x[5], x[9], x[13]); QUARTER(x[2], x[6], x[10], x[14]); QUARTER(x[3], x[7], x[11], x[15]);
        QUARTER(x[0], x[5], x[10], x[15]); QUARTER(x[1], x[6], x[11], x[12]); QUARTER(x[2], x[7], x[8], x[13]); QUARTER(x[3], x[4], x[9], x[14]);
    }
    for (int i = 0; i < 16; i += 4) {
        for (int k = i; k < i + 4; k++) x[k] = vaddq_u32(x[k], s[k]);
        uint32x4x2_t p = vtrnq_u32(x[i], x[i + 1]), q = vtrnq_u32(x[i + 2], x[i + 3]);
        uint32x4_t r[4] = {
            vcombine_u32(vget_low_u32(p.val[0]), vget_low_u32(q.val[0])), vcombine_u32(vget_low_u32(p.val[1]), vget_low_u32(q.val[1])),
            vcombine_u32(vget_high_u32(p.val[0]), vget_high_u32(q.val[0])), vcombine_u32(vget_high_u32(p.val[1]), vget_high_u32(q.val[1])),
        };
        for (int k = 0; k < 4; k++) { u8 *at = b + 64 * k + 4 * i; vst1q_u8(at, veorq_u8(vld1q_u8(at), vreinterpretq_u8_u32(r[k]))); }
    }
}
// ChaCha20_ctr32(out, in, len, key, counter)
static bool hf_chacha20_ctr32(struct ctx *c) {
    addr_t to = ARG(0), from = ARG(1); size_t left = ARG(2);
    u32 key[8], counter[4]; u8 buffer[1024];
    if (left > BULK_MAX || !in(c, key, ARG(3), 32) || !in(c, counter, ARG(4), 16)) return false;
    if (counter[0] + (left >> 6) + 1 < counter[0] || (to != from && to < from + left && from < to + left)) return false;
    if (left > sizeof buffer) {   // in place, so nothing may fail half way
        for (addr_t page = TLB_PAGE(from); page < from + left; page += PAGE_SIZE) if (!__tlb_read_ptr(c->tlb, page)) return false;
        if (!writable(c, to, left)) return false;
    }
    while (left) {
        size_t n = left < sizeof buffer ? left : sizeof buffer;
        if (!in(c, buffer, from, n)) return false;
        for (size_t i = 0; i < n; i += 256) { chacha_xor4(buffer + i, key, counter); counter[0] += 4; }
        if (!put(c, to, buffer, n)) return false;
        to += n; from += n; left -= n;
    }
    wipe(key, sizeof key);
    return true;
}

// chacha20_cipher(ctx, out, in, len) of libcrypto's provider: any length, the
// rest of a key stream block kept in ctx for the next call. An SSH packet is
// mostly smaller than a block.
// OpenSSL counts a block that is begun when it is used up; since 3.6 at once.
static bool chacha20_cipher(struct ctx *c, bool at_once) {
    enum { KEY = 192, COUNTER = 224, BUFFER = 240, PARTIAL = 304 };   // in ctx
    struct { u32 key[8], counter[4]; u8 buffer[64]; u32 partial; } s;
    _Static_assert(sizeof s == PARTIAL + 4 - KEY, "layout");
    addr_t ctx = ARG(0), to = ARG(1), from = ARG(2); size_t left = ARG(3);
    u8 data[1024];
    if (left > BULK_MAX || !in(c, &s, ctx + KEY, sizeof s) || s.partial > 64) return false;
    if (s.counter[0] + (left >> 6) + 1 < s.counter[0] || (to != from && to < from + left && from < to + left)) return false;
    if (!writable(c, ctx + KEY, sizeof s)) return false;
    if (left > sizeof data) {
        for (addr_t page = TLB_PAGE(from); page < from + left; page += PAGE_SIZE) if (!__tlb_read_ptr(c->tlb, page)) return false;
        if (!writable(c, to, left)) return false;
    }
    while (left) {
        // Whole blocks until the last piece, except to use up the one begun.
        // One used up counts as done only when more is wanted.
        if (s.partial == 64) { s.partial = 0; s.counter[0] += !at_once; }
        size_t n = s.partial ? 64 - s.partial : sizeof data;
        if (n > left) n = left;
        if (!in(c, data, from, n)) return false;
        if (s.partial) {
            for (size_t i = 0; i < n; i++) data[i] ^= s.buffer[s.partial + i];
            s.partial += (u32) n;
        } else {
            size_t whole = n & ~(size_t) 63, rest = n & 63, i = 0;
            for (; i + 256 <= whole; i += 256) { chacha_xor4(data + i, s.key, s.counter); s.counter[0] += 4; }
            if (i < n) {
                u8 stream[256] = {0};
                chacha_xor4(stream, s.key, s.counter);
                for (size_t k = i; k < n; k++) data[k] ^= stream[k - i];
                s.counter[0] += (u32) (whole - i) / 64 + (rest && at_once);
                if (rest) memcpy(s.buffer, stream + (whole - i), 64);
                s.partial = (u32) rest;
            }
        }
        if (!put(c, to, data, n)) return false;
        to += n; from += n; left -= n;
    }
    bool ok = out(c, ctx + KEY, &s, sizeof s);
    wipe(&s, sizeof s);
    if (ok) ARG(0) = 1;
    return ok;
}

static bool hf_chacha20_cipher(struct ctx *c) { return chacha20_cipher(c, false); }
static bool hf_chacha20_cipher2(struct ctx *c) { return chacha20_cipher(c, true); }

// ---- memory

#define COPY_MAX (256u << 20)
static bool readable(struct ctx *c, addr_t from, size_t size) {
    for (addr_t page = TLB_PAGE(from); page < from + size; page += PAGE_SIZE) if (!__tlb_read_ptr(c->tlb, page)) return false;
    return true;
}
// The part of memcpy and memmove for more than about a hundred bytes: x0, x1
// and x2 as they were passed.
static bool hf_memmove(struct ctx *c) {
    addr_t to = ARG(0), from = ARG(1); size_t left = ARG(2);
    if (left > COPY_MAX || to + left < to || from + left < from) return false;
    if (!readable(c, from, left) || !writable(c, to, left)) return false;
    bool backwards = to > from && to < from + left;
    if (backwards) { to += left; from += left; }
    while (left) {
        size_t a, b;
        if (backwards) { a = PGOFFSET(to - 1) + 1; b = PGOFFSET(from - 1) + 1; }
        else { a = PAGE_SIZE - PGOFFSET(to); b = PAGE_SIZE - PGOFFSET(from); }
        size_t n = a < b ? a : b;
        if (n > left) n = left;
        if (backwards) { to -= n; from -= n; }
        const void *source = __tlb_read_ptr(c->tlb, from);
        void *target = __tlb_write_ptr(c->tlb, to);
        // Making the target writable can have replaced the page of the source.
        if (PAGE(from) == PAGE(to)) source = __tlb_read_ptr(c->tlb, from);
        if (!source || !target) return false;
        copy(c, target, source, n);
        if (!backwards) { to += n; from += n; }
        left -= n;
        if (left) asbestos_flush_dirty_page(c->tlb);
    }
    return true;
}
static bool hf_memset(struct ctx *c) {
    addr_t to = ARG(0); size_t left = ARG(2);
    if (left > COPY_MAX || to + left < to || !writable(c, to, left)) return false;
    while (left) {
        size_t n = PAGE_SIZE - PGOFFSET(to);
        if (n > left) n = left;
        void *target = __tlb_write_ptr(c->tlb, to);
        if (!target) return false;
        fill(c, target, (u8) ARG(1), n);
        to += n; left -= n;
        if (left) asbestos_flush_dirty_page(c->tlb);
    }
    return true;
}

// The dynamic loader's loop over relative relocations (25,000 in libcrypto),
// from its first instruction to the one after its last. This one is recognised
// by what it does, with any registers: every glibc has it in this form.
#define RELATIVE_WORDS 7
static bool relative_loop(const u32 w[RELATIVE_WORDS]) {
    unsigned a = w[0] & 31, at = w[0] >> 5 & 31, b = w[2] & 31, base = w[4] >> 16 & 31, last = w[5] >> 5 & 31;
    u32 all = 1u << a | 1u << at | 1u << b | 1u << base | 1u << last;
    return !(all >> 31) && __builtin_popcount(all) == 5 &&
        w[0] == (0xf9400000 | at << 5 | a) &&                        // ldr a, [at]
        w[1] == (0x91006000 | at << 5 | at) &&                       // add at, at, #24
        w[2] == (0xf85f8000 | at << 5 | b) &&                        // ldur b, [at, #-8]
        w[3] == (0x8b000000 | base << 16 | b << 5 | b) &&            // add b, b, base
        w[4] == (0xf8206800 | base << 16 | a << 5 | b) &&            // str b, [a, base]
        w[5] == (0xeb00001f | at << 16 | last << 5) &&               // cmp last, at
        w[6] == 0x54ffff48;                                          // b.hi to the start
}
// Done up to some entry is as good as done: the guest goes on from there.
static bool hf_relative_relocations(struct ctx *c) {
    u32 w[RELATIVE_WORDS];
    if (!tlb_read_exec(c->tlb, c->end - sizeof w, w, sizeof w)) return false;
    unsigned a = w[0] & 31, at = w[0] >> 5 & 31, b = w[2] & 31, base = w[4] >> 16 & 31, last = w[5] >> 5 & 31;
    addr_t cursor = ARG(at), end = ARG(last); u64 add = ARG(base);
    bool done = false;
    while (!done) {
        u64 entry[3];
        if (!in(c, entry, cursor, sizeof entry)) break;
        u64 value = entry[2] + add;
        if (tlb_page_changes(c->tlb, entry[0] + add)) asbestos_flush_dirty_page(c->tlb);
        if (!put(c, entry[0] + add, &value, 8)) break;
        cursor += sizeof entry;
        ARG(at) = cursor; ARG(a) = entry[0]; ARG(b) = value;
        done = end <= cursor;
    }
    if (done) arm64_set_nzcv(c->cpu, (end < cursor ? 8u : end == cursor ? 4u : 0u) << 28 | (end >= cursor ? 2u : 0u) << 28);
    return done;
}

// ---- _dl_lookup_symbol_x of the dynamic loader: a program with its libraries
// asks some thousand times at each start

// Offsets in struct link_map, the same from glibc 2.39 to 2.43 at least. A
// build is only in the table when they were seen to be these.
enum {
    L_ADDR = 0, L_REAL = 40, L_INFO_STRTAB = 64 + 8 * 5, L_INFO_SYMTAB = 64 + 8 * 6, L_VERSIONS = 816,
    L_NBUCKETS = 828, L_BITMASK_IDXBITS = 832, L_SHIFT = 836, L_BITMASK = 840, L_BUCKETS = 848, L_CHAIN_ZERO = 856,
    L_TYPE = 868, L_FLAGS = 870, L_FLAGS2 = 871, L_VERSYMS = 904, L_USED = 1052,
};
#define GET(to, at) do { if (!in(c, &(to), (at), sizeof (to))) return false; } while (0)
struct dl_sym { u32 name; u8 info, other; uint16_t shndx; u64 value, size; };
struct dl_version { u64 name; u32 hash; int hidden; u64 filename; };

// -1: not readable
static int same_string(struct ctx *c, addr_t at, const char *want, size_t with_nul) {
    while (with_nul) {
        size_t n = PAGE_SIZE - PGOFFSET(at);
        if (n > with_nul) n = with_nul;
        const char *host = __tlb_read_ptr(c->tlb, at);
        if (!host) return -1;
        *c->copying = true;
        __asm__ volatile("" : : : "memory");
        size_t i = 0;
        while (i < n && host[i] == want[i]) i++;   // never reads past the end of the shorter one
        __asm__ volatile("" : : : "memory");
        *c->copying = false;
        if (i < n) return 0;
        at += n; want += n; with_nul -= n;
    }
    return 1;
}
static int get_string(struct ctx *c, addr_t at, char *to, size_t room) {   // length, or -1
    for (size_t done = 0; done < room;) {
        size_t n = PAGE_SIZE - PGOFFSET(at);
        if (n > room - done) n = room - done;
        if (n > 32) n = 32;
        if (!in(c, to + done, at, n)) return -1;
        const char *nul = memchr(to + done, 0, n);
        if (nul) return (int) (nul - to);
        done += n; at += n;
    }
    return -1;
}

// Everything that is not the plain case is left to the guest: errors, dlopen
// adding a dependency, protected and unique symbols, objects being unloaded.
static bool hf_dl_lookup_symbol(struct ctx *c) {
    addr_t undef_map = ARG(1), ref_at = ARG(2), scope = ARG(3), version_at = ARG(4);
    u32 type_class = (u32) ARG(5), flags = (u32) ARG(6);
    if (ARG(7) || (version_at && flags & 2)) return false;
    char name[256], version_name[64];
    int name_size = get_string(c, ARG(0), name, sizeof name);
    if (name_size < 0) return false;
    u32 hash = 5381;
    for (int i = 0; i < name_size; i++) hash = hash * 33 + (u8) name[i];
    addr_t ref; GET(ref, ref_at);
    struct dl_sym ref_sym = {0};
    if (ref) { GET(ref_sym, ref); if ((ref_sym.other & 3) == 3) return false; }
    struct dl_version version = {0};
    int version_size = 0;
    if (version_at) {
        GET(version, version_at);
        if ((version_size = get_string(c, version.name, version_name, sizeof version_name)) < 0) return false;
    }
    struct dl_sym sym;
    for (;; scope += 8) {
        addr_t list_at; GET(list_at, scope);
        if (!list_at) break;
        struct { u64 list; u32 count, pad; } list; GET(list, list_at);
        for (u32 i = 0; i < list.count; i++) {
            addr_t map; GET(map, list.list + 8 * (addr_t) i); GET(map, map + L_REAL);
            struct { u64 versions; u32 versions_count, nbuckets, idxbits, shift; u64 bitmask, buckets, chain; u32 spare; uint16_t type; u8 flags, flags2; } m;
            _Static_assert(offsetof(__typeof__(m), nbuckets) == L_NBUCKETS - L_VERSIONS && offsetof(__typeof__(m), bitmask) == L_BITMASK - L_VERSIONS &&
                           offsetof(__typeof__(m), type) == L_TYPE - L_VERSIONS && offsetof(__typeof__(m), flags2) == L_FLAGS2 - L_VERSIONS, "layout");
            GET(m, map + L_VERSIONS);
            if (type_class & 2 && !(m.type & 3)) continue;   // a copy relocation does not look in the program itself
            if (m.flags & 4 || (m.nbuckets && !m.bitmask)) return false;
            if (!m.nbuckets) continue;
            u64 word; GET(word, m.bitmask + 8 * (addr_t) (hash >> 6 & m.idxbits));
            if (!(word >> (hash & 63) & word >> (hash >> (m.shift & 31) & 63) & 1)) continue;
            u32 index; GET(index, m.buckets + 4 * (addr_t) (hash % m.nbuckets));
            if (!index) continue;
            addr_t base = 0, symbols, strings, versions_of;
            GET(symbols, map + L_INFO_SYMTAB); GET(symbols, symbols + 8);
            GET(strings, map + L_INFO_STRTAB); GET(strings, strings + 8);
            GET(versions_of, map + L_VERSYMS);
            if (m.flags & 32) GET(base, map + L_ADDR);
            symbols += base; strings += base;
            addr_t found = 0, versioned = 0;
            unsigned candidates = 0;
            for (u32 h = 0; !found && !(h & 1); index++) {
                GET(h, m.chain + 4 * (addr_t) index);
                if ((h ^ hash) >> 1) continue;
                addr_t at = symbols + 24 * (addr_t) index;
                GET(sym, at);
                unsigned type = sym.info & 15;
                if (!sym.value && sym.shndx != 0xfff1 && type != 6) continue;
                if ((!sym.shndx && type_class & 1) || (0xfffffb98u >> type & 1)) continue;
                if (at != ref) {
                    int same = same_string(c, strings + sym.name, name, (size_t) name_size + 1);
                    if (same < 0) return false;
                    if (!same) continue;
                }
                if (versions_of) {
                    uint16_t v; GET(v, versions_of + 2 * (addr_t) index);
                    if (version_at) {
                        struct dl_version has; GET(has, m.versions + 24 * (addr_t) (v & 0x7fff));
                        int same = has.hash == version.hash ? same_string(c, has.name, version_name, (size_t) version_size + 1) : 0;
                        if (same < 0) return false;
                        if (!same) {
                            char first;
                            if (version.hidden) continue;
                            GET(first, has.name);
                            if (!first && !(v & 0x8000) && !candidates++) versioned = at;
                            continue;
                        }
                    } else if ((v & 0x7fff) >= (flags & 2 ? 2 : 3)) {
                        if (!(v & 0x8000) && !candidates++) versioned = at;
                        continue;
                    }
                }
                found = at;
            }
            if (!found && candidates == 1) { found = versioned; GET(sym, found); }
            if (!found) continue;
            unsigned visibility = sym.other & 3, bind = sym.info >> 4;
            if (visibility == 1 || visibility == 2) continue;
            if (visibility == 3 || bind == 10) return false;
            if (bind != 1 && bind != 2) continue;
            // Found.
            if ((m.type & 3) == 2 && map != undef_map && flags & 1 && !(m.flags2 & 1)) return false;
            u32 used; GET(used, map + L_USED);
            if (!used) { used = 1; if (!put(c, map + L_USED, &used, 4)) return false; asbestos_flush_dirty_page(c->tlb); }
            if (!put(c, ref_at, &found, 8)) return false;
            ARG(0) = map;
            return true;
        }
    }
    if (!ref || ref_sym.info >> 4 != 2) return false;   // an error, unless weak
    ref = 0;
    if (!put(c, ref_at, &ref, 8)) return false;
    ARG(0) = 0;
    return true;
}
// Not when the loader was asked to report what it does (LD_DEBUG) or to look
// further than the first weak symbol (LD_DYNAMIC_WEAK). It reads both from the
// environment before the first lookup, so asking once, when a process first
// comes here, is enough. Where they are is in the code: the one place that
// tests bit 2 of a word at a fixed address.
static bool dl_lookup_plain(struct tlb *tlb, addr_t ip, u32 words) {
    u32 load = 0, w; addr_t page[32] = {0};
    for (u32 i = 0; i < words; i++) {
        if (!tlb_read_exec(tlb, ip + 4 * (addr_t) i, &w, 4)) return false;
        if ((w & 0x9f000000) == 0x90000000) {
            int64_t pages = (int64_t) ((u64) ((w >> 5 & 0x7ffff) << 2 | (w >> 29 & 3)) << 43) >> 43;
            page[w & 31] = TLB_PAGE(ip + 4 * (addr_t) i) + (u64) pages * 4096;
        }
        u32 base = load >> 5 & 31;
        if ((w & 0xfff80000) == 0x37100000 && (load & 0xffc00000) == 0xb9400000 && (load & 31) == (w & 31) && page[base]) {
            u32 debug, weak; addr_t at = page[base] + (load >> 10 & 0xfff) * 4;
            return tlb_read(tlb, at, &debug, 4) && tlb_read(tlb, at + 84, &weak, 4) && !debug && !weak;
        }
        load = w;
    }
    return false;
}

// ---- Keccak-f[1600] (SHA-3, SHAKE, ML-KEM)

static void keccak(u64 a[25]) {
    static const u64 rc[24] = {
        0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000, 0x000000000000808b, 0x0000000080000001,
        0x8000000080008081, 0x8000000000008009, 0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
        0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003, 0x8000000000008002, 0x8000000000000080,
        0x000000000000800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    };
#define R64(x, n) ((x) << (n) | (x) >> (64 - (n)))
    for (int round = 0; round < 24; round++) {
        u64 c[5], d[5], b[25];
        for (int i = 0; i < 5; i++) c[i] = a[i] ^ a[i + 5] ^ a[i + 10] ^ a[i + 15] ^ a[i + 20];
        for (int i = 0; i < 5; i++) d[i] = c[(i + 4) % 5] ^ R64(c[(i + 1) % 5], 1);
        for (int i = 0; i < 25; i++) a[i] ^= d[i % 5];
        b[0] = a[0]; b[1] = R64(a[6], 44); b[2] = R64(a[12], 43); b[3] = R64(a[18], 21); b[4] = R64(a[24], 14);
        b[5] = R64(a[3], 28); b[6] = R64(a[9], 20); b[7] = R64(a[10], 3); b[8] = R64(a[16], 45); b[9] = R64(a[22], 61);
        b[10] = R64(a[1], 1); b[11] = R64(a[7], 6); b[12] = R64(a[13], 25); b[13] = R64(a[19], 8); b[14] = R64(a[20], 18);
        b[15] = R64(a[4], 27); b[16] = R64(a[5], 36); b[17] = R64(a[11], 10); b[18] = R64(a[17], 15); b[19] = R64(a[23], 56);
        b[20] = R64(a[2], 62); b[21] = R64(a[8], 55); b[22] = R64(a[14], 39); b[23] = R64(a[15], 41); b[24] = R64(a[21], 2);
        for (int y = 0; y < 25; y += 5) for (int x = 0; x < 5; x++) a[y + x] = b[y + x] ^ (~b[y + (x + 1) % 5] & b[y + (x + 2) % 5]);
        a[0] ^= rc[round];
    }
}
static bool hf_keccak(struct ctx *c) {
    u64 a[25];
    if (!in(c, a, ARG(0), sizeof a)) return false;
    keccak(a);
    return put(c, ARG(0), a, sizeof a);
}

// ---- the table

#define HOST_FUNCTIONS(X) \
    X(x25519) X(fe25519_mul) X(fe25519_square) X(fe25519_add) X(fe25519_sub) X(fe25519_carry) \
    X(ge25519_dbl_p1p1) X(ge25519_add_p1p1) X(ge25519_pack) X(ge25519_scalarmult_base) \
    X(poly1305_auth) X(chacha20_ctr32) X(chacha20_cipher) X(chacha20_cipher2) X(keccak) \
    X(memmove) X(memset) X(relative_relocations) X(dl_lookup_symbol)
enum {
#define X(name) HF_##name,
    HOST_FUNCTIONS(X)
#undef X
    HF_COUNT
};
static bool (*const host_functions[])(struct ctx *) = {
#define X(name) hf_##name,
    HOST_FUNCTIONS(X)
#undef X
};

unsigned long host_function_call(struct cpu_state *cpu, struct tlb *tlb, unsigned long number, addr_t end, uintptr_t sp) {
    struct ctx c = {cpu, tlb, end, &copying};
    call_sp = sp;
    if (!host_functions[number - 1](&c)) return 0;
    return number == HF_relative_relocations + 1 ? 2 : 1;
}
uintptr_t host_function_fault(void) {
    if (!copying) return 0;
    copying = false;
    return call_sp;
}

static const char *const names[] = {
#define X(name) #name,
    HOST_FUNCTIONS(X)
#undef X
};

struct known { uint32_t start; uint16_t two, words, function; uint64_t hash; };
static const struct known known[] = {
#define F(start, two, words, hash, name) {start, two, words, HF_##name + 1, hash},
#include "asbestos/host_functions_table.h"
#undef F
};
#define KNOWN (sizeof known / sizeof known[0])
#define START_WORDS 8   // enough to tell nearly all other code apart

// What does not count in a comparison: distances to things outside the
// function, which differ between two programs with the same function in them.
// tools/host_functions/signature.py does the same.
struct mask { uint32_t pages; };   // registers that hold a page address (ADRP)
static uint32_t masked(struct mask *m, uint32_t w, uint32_t at, uint32_t words) {
    unsigned rd = w & 31, rn = w >> 5 & 31;
    if ((w & 0x1f000000) == 0x10000000) {   // ADR, ADRP
        if (w >> 31) m->pages |= 1u << rd;
        return w & 0x9f00001f;
    }
    if ((w & 0xfc000000) == 0x94000000) return 0x94000000;   // BL
    int32_t distance = 0; uint32_t field = 0;
    if ((w & 0xfc000000) == 0x14000000) { field = 0x03ffffff; distance = (int32_t) (w << 6) >> 6; }   // B
    else if ((w & 0xff000000) == 0x54000000 || (w & 0x7e000000) == 0x34000000) { field = 0x00ffffe0; distance = (int32_t) (w << 8) >> 13; }   // B.cond, CBZ
    else if ((w & 0x7e000000) == 0x36000000) { field = 0x0007ffe0; distance = (int32_t) (w << 13) >> 18; }   // TBZ
    if (field) return (int64_t) at + distance >= 0 && (int64_t) at + distance < words ? w : w & ~field;
    if (rn != 31 && m->pages >> rn & 1) {
        if ((w & 0xffc00000) == 0x91000000) {   // ADD Xd, Xn, #offset
            if (rd == rn) m->pages &= ~(1u << rn);
            return w & ~0x003ffc00u;
        }
        if ((w & 0x3b000000) == 0x39000000) {   // load or store, unsigned offset
            if (rd == rn && !(w >> 26 & 1) && (w >> 22 & 3)) m->pages &= ~(1u << rn);
            return w & ~0x003ffc00u;
        }
    }
    return w;
}
static uint64_t mix(uint64_t h, uint32_t w) { h = (h ^ w) * 0x9e3779b97f4a7c15u; return h ^ h >> 29; }

unsigned host_function_find(addr_t ip, struct tlb *tlb, addr_t *end) {
    static int enabled = -1;
    static uint32_t first[128];   // which first two instructions occur at all: nearly all blocks stop here
    if (enabled < 0) {
        const char *v = getenv("ISH_HOST_FUNCTIONS");
        for (size_t i = 0; i < KNOWN; i++) { uint32_t t = known[i].two; first[t >> 5] |= 1u << (t & 31); }
        enabled = !v ? 1 : atoi(v);   // 0: off, 2: say which ones are found
    }
    uint32_t w[START_WORDS];
    if (!enabled || !tlb_read_exec(tlb, ip, w, 8)) return 0;
    if ((w[1] & 0xfffffc00) == 0x91006000 && tlb_read_exec(tlb, ip, w, sizeof w) && relative_loop(w)) {
        *end = ip + 4 * RELATIVE_WORDS;
        return HF_relative_relocations + 1;
    }
    struct mask m = {0};
    uint64_t start = mix(mix(0, masked(&m, w[0], 0, START_WORDS)), masked(&m, w[1], 1, START_WORDS));
    uint32_t t = (uint32_t) (start >> 52);
    if (!(first[t >> 5] >> (t & 31) & 1) || !tlb_read_exec(tlb, ip, w, sizeof w)) return 0;
    for (uint32_t i = 2; i < START_WORDS; i++) start = mix(start, masked(&m, w[i], i, START_WORDS));
    uint32_t s = (uint32_t) (start >> 32);
    size_t low = 0, high = KNOWN;
    while (low < high) { size_t mid = (low + high) / 2; if (known[mid].start < s) low = mid + 1; else high = mid; }
    for (; low < KNOWN && known[low].start == s; low++) {
        const struct known *k = &known[low];
        uint64_t hash = 0;
        m.pages = 0;
        for (uint32_t i = 0; i < k->words; ) {
            uint32_t part[64], n = k->words - i < 64 ? k->words - i : 64;
            if (!tlb_read_exec(tlb, ip + 4 * (addr_t) i, part, n * 4)) return 0;
            for (uint32_t j = 0; j < n; j++, i++) hash = mix(hash, masked(&m, part[j], i, k->words));
        }
        if (hash == k->hash) {
            if (k->function == HF_dl_lookup_symbol + 1 && !dl_lookup_plain(tlb, ip, k->words)) return 0;
            *end = ip + 4 * (addr_t) k->words;
            if (enabled == 2) fprintf(stderr, "HOST_FUNCTION %s at %#llx\n", names[k->function - 1], (unsigned long long) ip);
            return k->function;
        }
    }
    return 0;
}
#else
unsigned host_function_find(addr_t ip, struct tlb *tlb, addr_t *end) { (void) ip; (void) tlb; (void) end; return 0; }
unsigned long host_function_call(struct cpu_state *cpu, struct tlb *tlb, unsigned long number, addr_t end, uintptr_t sp) { (void) cpu; (void) tlb; (void) number; (void) end; (void) sp; return 0; }
uintptr_t host_function_fault(void) { return 0; }
#endif
