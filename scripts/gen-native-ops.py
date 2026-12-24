#!/usr/bin/env python3
"""Generate asbestos/guest-arm64/gadgets-aarch64/native-ops.h.

Lists the integer vector and cryptographic instructions the interpreter runs
as one native instruction on the guest's registers (gadgets: native.S,
decoder: fast_vec_gadget in gen.c). Kept out on purpose: every instruction
that reads FPCR or sets FPSR (floating point, saturating forms), and every
reserved size/arrangement, which must raise SIGILL in the older decoder.

One entry per line: VEC(kind, hex opcode with Rm/Rn/Rd = 0)
  3 = Vd <- Vn, Vm    3d = Vd also read    2 = Vd <- Vn    2d = Vd also read
"""
import os, sys
E = {}
def add(kind, op):
    assert op not in E, hex(op)
    E[op] = kind
def arr(d_ok):   # (Q, size): every arrangement except the reserved 1D
    return [(q, s) for s in range(4 if d_ok else 3) for q in (0, 1) if not (s == 3 and q == 0)]
def same(U, op, d_ok, kind='3'):
    for q, s in arr(d_ok): add(kind, 0x0E200400 | q << 30 | U << 29 | s << 22 | op << 11)
for U, op in [(0, 0x10), (1, 0x10), (0, 0x11), (1, 0x11), (0, 6), (1, 6), (0, 7), (1, 7), (0, 8), (1, 8), (0, 0x17)]:
    same(U, op, True)                                   # add sub cmtst cmeq cmgt cmhi cmge cmhs sshl ushl addp
for op in (0x00, 0x02, 0x0C, 0x0D, 0x0E, 0x14, 0x15):   # (s/u) hadd rhadd max min abd maxp minp
    for U in (0, 1): same(U, op, False)
same(0, 0x13, False)                                    # mul
for U, op in [(0, 0x12), (1, 0x12), (0, 0x0F), (1, 0x0F)]: same(U, op, False, '3d')   # mla mls saba uaba
for q in (0, 1):
    add('3', 0x2E209C00 | q << 30)                      # pmul
    for U in (0, 1):
        for s in range(4):                              # and bic orr orn / eor bsl bit bif
            add('3d' if U and s else '3', 0x0E201C00 | q << 30 | U << 29 | s << 22)
for U, op in [(0, 0x10), (1, 0x10), (0, 0x11), (1, 0x11), (0, 6), (1, 6), (0, 7), (1, 7), (0, 8), (1, 8)]:
    add('3', 0x5EE00400 | U << 29 | op << 11)           # the same on scalar D registers
for q in (0, 1):                                        # three different
    for s in range(3):
        for U in (0, 1):
            for op in range(0x0D):
                if op in (9, 0xB): continue             # saturating
                reads_d = op in (5, 8, 0xA) or (op in (4, 6) and q)
                add('3d' if reads_d else '3', 0x0E200000 | q << 30 | U << 29 | s << 22 | op << 12)
    for s in (0, 3): add('3', 0x0E20E000 | q << 30 | s << 22)                       # pmull
    for s in range(4):
        if s == 3 and not q: continue
        for op in (1, 2, 3, 5, 6, 7): add('3', 0x0E000800 | q << 30 | s << 22 | op << 12)   # uzp trn zip
    add('3', 0x0E000000 | q << 30)                      # tbl, one table register
def misc(U, op, sizes, kind='2', qs=(0, 1), base=0x0E200800):
    for q in qs:
        for s in sizes:
            if s == 3 and not q: continue
            add(kind, base | q << 30 | U << 29 | s << 22 | op << 12)
misc(0, 0, range(3)); misc(1, 0, range(2)); misc(0, 1, [0])                         # rev64 rev32 rev16
for U in (0, 1): misc(U, 2, range(3)); misc(U, 4, range(3)); misc(U, 6, range(3), '2d')   # addlp, cls/clz, adalp
misc(0, 5, [0]); misc(1, 5, [0, 1])                                                 # cnt, not, rbit
for U, op in [(0, 8), (1, 8), (0, 9), (1, 9), (0, 0xA), (0, 0xB), (1, 0xB)]: misc(U, op, range(4))   # cm** #0, abs, neg
misc(0, 0x12, range(3), '2', (0,)); misc(0, 0x12, range(3), '2d', (1,)); misc(1, 0x13, range(3))     # xtn, xtn2, shll
for U, op in [(0, 0x1B), (0, 3), (1, 3), (0, 0xA), (1, 0xA), (0, 0x1A), (1, 0x1A)]:  # addv addlv maxv minv
    misc(U, op, (0, 1), base=0x0E300800); misc(U, op, (2,), qs=(1,), base=0x0E300800)
add('2', 0x5EF1B800)                                                                # addp d, v.2d
for q in (0, 1):                                                                    # dup v, v[i]
    for i in range(1, 32):
        if i & 7 or i & 8 and q: add('2', 0x0E000400 | q << 30 | i << 16)
for op in (4, 5): add('2d', 0x4E280800 | op << 12)                                  # aese aesd
for op in (6, 7): add('2', 0x4E280800 | op << 12)                                   # aesmc aesimc
for op in range(7): add('3d', 0x5E000000 | op << 12)                                # sha1c/p/m/su0, sha256h/h2/su1
add('2', 0x5E280800); add('2d', 0x5E281800); add('2d', 0x5E282800)                  # sha1h sha1su1 sha256su0
S = []   # LDn/STn (multiple structures), no writeback: (registers, bits, load, opcode)
for q in (0, 1):
    for L in (0, 1):
        for n, op in ((1, 7), (2, 0xA), (3, 6), (4, 2)):              # LD1/ST1: the element size does not matter
            S.append((n, n * (128 if q else 64), L, 0x0C000000 | q << 30 | L << 22 | op << 12))
        for n, op in ((2, 8), (3, 4), (4, 0)):                        # LD2-LD4/ST2-ST4; 1D is reserved
            for s in range(4 if q else 3):
                S.append((n, n * (128 if q else 64), L, 0x0C000000 | q << 30 | L << 22 | op << 12 | s << 10))
for s in range(4):
    for q in (0, 1): S.append((1, 8 << s, 1, 0x0D40C000 | q << 30 | s << 10))   # LD1R
out = ['// Generated by scripts/gen-native-ops.py. Do not edit.'] + [f'VEC({k}, {op:08x})' for op, k in sorted(E.items())]
out += ['#ifdef VSTRUCT   // VSTRUCT(registers, bits, load, opcode)'] + [f'VSTRUCT({n}, {b}, {l}, {op:08x})' for n, b, l, op in sorted(S, key=lambda e: e[3])] + ['#endif']
path = os.path.join(os.path.dirname(__file__), '../asbestos/guest-arm64/gadgets-aarch64/native-ops.h')
text = '\n'.join(out) + '\n'
if '--check' in sys.argv: sys.exit(open(path).read() != text)
open(path, 'w').write(text); print(len(E), 'instructions,', len(S), 'structure accesses')
