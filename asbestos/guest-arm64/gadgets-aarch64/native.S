/*
 * One guest instruction, one native instruction.
 *
 * The host is ARM64 too, so an integer vector or cryptographic instruction is
 * run as itself on the guest's registers, and a multiply, a rotate or an
 * indexed load as its own specialised gadget. Everything that can be decided
 * once - which registers, the width, the shift - is decided by gen.c; nothing
 * here branches on operands.
 *
 * Operands are byte offsets from the frame (_cpu), 16 bits each, as for dp3
 * (math.S): Vn is CPU_fp + 16n, Xn is CPU_x0 + 8n, XZR reads LOCAL_xzr_read
 * and discarded results go to LOCAL_xzr_sink. An address base of 31 is SP,
 * which follows x30 in the frame.
 *
 * Gadgets that cannot fault read the operand word and the next gadget's
 * address with one LDP (NOPS / NEXT). Memory gadgets must not: a guest fault
 * is attributed to an instruction by _pc, which has to stay inside it.
 */

#include "gadgets.h"

.text

/* ---- vector and cryptographic instructions (native-ops.h) ---- */
#define V_KIND_3 0
#define V_KIND_3d 1
#define V_KIND_2 2
#define V_KIND_2d 3
.macro vec_native name, kind, op
.gadget \name
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
.if \kind < 2
    ubfx x11, x8, #32, #16
.endif
    ldr q1, [_cpu, x10]
.if \kind < 2
    ldr q2, [_cpu, x11]
.endif
.if \kind & 1
    ldr q0, [_cpu, x9]
.endif
.if \kind < 2
    .inst \op | (2 << 16) | (1 << 5)
.else
    .inst \op | (1 << 5)
.endif
    str q0, [_cpu, x9]
    NEXT
.endm
#define VEC(kind, op) vec_native v_##op, V_KIND_##kind, 0x##op
#include "native-ops.h"
#undef VEC

/* AESE+AESMC and AESD+AESIMC on one register: how every AES round is written. */
.macro aes_round name, op1, op2
.gadget \name
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr q1, [_cpu, x10]
    ldr q0, [_cpu, x9]
    .inst \op1 | (1 << 5)
    .inst \op2
    str q0, [_cpu, x9]
    NEXT
.endm
aes_round aes_enc_round, 0x4e284800, 0x4e286800
aes_round aes_dec_round, 0x4e285800, 0x4e287800

/*
 * Shift by immediate: a row of equally long gadgets, one per immh:immb value,
 * NATIVE_SHIFT_STRIDE bytes apart (gen.c computes the address). Reserved
 * values assemble to whatever the encoding says and are never selected.
 */
#define NATIVE_SHIFT_STRIDE 32
.macro vshift_row name, op, first, last, reads_d
    .global NAME(gadget_\name)
    .align 5
NAME(gadget_\name) :
    .set vshift_n, \first
    .rept (\last - \first + 1)
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr q1, [_cpu, x10]
.if \reads_d
    ldr q0, [_cpu, x9]
.endif
    .inst \op | (vshift_n << 16) | (1 << 5)
    str q0, [_cpu, x9]
    NEXT
.if \reads_d == 0
    .inst 0xd503201f            // nop: keep the stride
.endif
    .set vshift_n, vshift_n + 1
    .endr
.endm
vshift_row vsh_sshr,  0x4f000400, 8, 127, 0
vshift_row vsh_ushr,  0x6f000400, 8, 127, 0
vshift_row vsh_ssra,  0x4f001400, 8, 127, 1
vshift_row vsh_usra,  0x6f001400, 8, 127, 1
vshift_row vsh_shl,   0x4f005400, 8, 127, 0
vshift_row vsh_sri,   0x6f004400, 8, 127, 1
vshift_row vsh_sli,   0x6f005400, 8, 127, 1
vshift_row vsh_sshr_d, 0x0f000400, 8, 63, 0
vshift_row vsh_ushr_d, 0x2f000400, 8, 63, 0
vshift_row vsh_shl_d,  0x0f005400, 8, 63, 0
vshift_row vsh_sshll,  0x0f00a400, 8, 63, 0
vshift_row vsh_ushll,  0x2f00a400, 8, 63, 0
vshift_row vsh_sshll2, 0x4f00a400, 8, 63, 0
vshift_row vsh_ushll2, 0x6f00a400, 8, 63, 0
vshift_row vsh_shrn,   0x0f008400, 8, 63, 0
vshift_row vsh_shrn2,  0x4f008400, 8, 63, 1
/* The same on D registers (scalar); 64-127 only. */
vshift_row ssh_sshr, 0x5f000400, 64, 127, 0
vshift_row ssh_ushr, 0x7f000400, 64, 127, 0
vshift_row ssh_ssra, 0x5f001400, 64, 127, 1
vshift_row ssh_usra, 0x7f001400, 64, 127, 1
vshift_row ssh_srshr, 0x5f002400, 64, 127, 0
vshift_row ssh_urshr, 0x7f002400, 64, 127, 0
vshift_row ssh_srsra, 0x5f003400, 64, 127, 1
vshift_row ssh_ursra, 0x7f003400, 64, 127, 1
vshift_row ssh_sri, 0x7f004400, 64, 127, 1
vshift_row ssh_shl, 0x5f005400, 64, 127, 0
vshift_row ssh_sli, 0x7f005400, 64, 127, 1

/* EXT v.16b, #0..15 */
    .global NAME(gadget_vext16)
    .align 6
NAME(gadget_vext16) :
    .set vext_n, 0
    .rept 16
    NOPS
    ubfx x10, x8, #16, #16
    ubfx x11, x8, #32, #16
    and x9, x8, #0xffff
    ldr q1, [_cpu, x10]
    ldr q2, [_cpu, x11]
    .inst 0x6e000000 | (2 << 16) | (vext_n << 11) | (1 << 5)
    str q0, [_cpu, x9]
    NEXT
    .rept 7
    .inst 0xd503201f
    .endr
    .set vext_n, vext_n + 1
    .endr

/* ---- general-register arithmetic ---- */
.macro rrr name, n
.gadget \name
    NOPS
    ubfx x10, x8, #16, #16
    ubfx x11, x8, #32, #16
    ldr x15, [_cpu, x10]
    ldr x16, [_cpu, x11]
.if \n == 4
    lsr x12, x8, #48
    ldr x17, [_cpu, x12]
.endif
    and x9, x8, #0xffff
.endm
.macro rrr_end
    str x13, [_cpu, x9]
    NEXT
.endm
rrr mul3_mul_32, 3
    mul w13, w15, w16
    rrr_end
rrr mul3_mul_64, 3
    mul x13, x15, x16
    rrr_end
rrr mul3_madd_32, 4
    madd w13, w15, w16, w17
    rrr_end
rrr mul3_madd_64, 4
    madd x13, x15, x16, x17
    rrr_end
rrr mul3_msub_32, 4
    msub w13, w15, w16, w17
    rrr_end
rrr mul3_msub_64, 4
    msub x13, x15, x16, x17
    rrr_end
rrr mul3_smaddl, 4
    smaddl x13, w15, w16, x17
    rrr_end
rrr mul3_smsubl, 4
    smsubl x13, w15, w16, x17
    rrr_end
rrr mul3_umaddl, 4
    umaddl x13, w15, w16, x17
    rrr_end
rrr mul3_umsubl, 4
    umsubl x13, w15, w16, x17
    rrr_end
rrr mul3_smulh, 3
    smulh x13, x15, x16
    rrr_end
rrr mul3_umulh, 3
    umulh x13, x15, x16
    rrr_end

/* ADD/SUB/logical (shifted register) with no shift; dp3 (math.S) has the rest. */
.macro rrr_op name, op, w
rrr \name\()_\w, 3
.if \w == 64
    \op x13, x15, x16
.else
    \op w13, w15, w16
.endif
    rrr_end
.endm
.irp w, 32, 64
rrr_op dp3n_add, add, \w
rrr_op dp3n_sub, sub, \w
rrr_op dp3n_and, and, \w
rrr_op dp3n_bic, bic, \w
rrr_op dp3n_orr, orr, \w
rrr_op dp3n_orn, orn, \w
rrr_op dp3n_eor, eor, \w
rrr_op dp3n_eon, eon, \w
.endr

/* ROR by immediate (EXTR with Rn == Rm) and the general EXTR; amount in bits 48+. */
.gadget ror_imm_32
    NOPS
    ubfx x10, x8, #16, #16
    lsr x12, x8, #48
    ldr w15, [_cpu, x10]
    and x9, x8, #0xffff
    ror w13, w15, w12
    rrr_end
.gadget ror_imm_64
    NOPS
    ubfx x10, x8, #16, #16
    lsr x12, x8, #48
    ldr x15, [_cpu, x10]
    and x9, x8, #0xffff
    ror x13, x15, x12
    rrr_end
rrr extr_imm_32, 3
    lsr x12, x8, #48
    bfi x16, x15, #32, #32      // Rn:Rm
    lsr x13, x16, x12
    mov w13, w13
    rrr_end
rrr extr_imm_64, 3
    lsr x12, x8, #48
    lsr x13, x16, x12
    eor x12, x12, #63           // Rn << (64 - n), exact for n == 0 too
    lsl x15, x15, #1
    lsl x15, x15, x12
    orr x13, x13, x15
    rrr_end

/* ADC/ADCS/SBC/SBCS, and the two-source and one-source operations. */
.macro rrr_carry name, op, flags
rrr \name\()_64, 3
    load_flags
    \op x13, x15, x16
.if \flags
    store_flags
.endif
    rrr_end
rrr \name\()_32, 3
    load_flags
    \op w13, w15, w16
.if \flags
    store_flags
.endif
    rrr_end
.endm
rrr_carry src2_adc, adc, 0
rrr_carry src2_adcs, adcs, 1
rrr_carry src2_sbc, sbc, 0
rrr_carry src2_sbcs, sbcs, 1
.irp w, 32, 64
rrr_op src2_udiv, udiv, \w
rrr_op src2_sdiv, sdiv, \w
rrr_op src2_lslv, lslv, \w
rrr_op src2_lsrv, lsrv, \w
rrr_op src2_asrv, asrv, \w
rrr_op src2_rorv, rorv, \w
.endr
.macro src1 name, op, r
.gadget src1_\name
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr x15, [_cpu, x10]
    \op \r\()13, \r\()15
    rrr_end
.endm
src1 rbit_32, rbit, w
src1 rbit_64, rbit, x
src1 rev16_32, rev16, w
src1 rev16_64, rev16, x
src1 rev_32, rev, w
src1 rev32_64, rev32, x
src1 rev_64, rev, x
src1 clz_32, clz, w
src1 clz_64, clz, x
src1 cls_32, cls, w
src1 cls_64, cls, x

/*
 * CSEL/CSINC/CSINV/CSNEG and CCMP/CCMN, one gadget per condition (0-13; AL
 * and NV stay on the older path): the host evaluates the condition, without a
 * branch. CCMP: [rn_off | (rm_off or imm5)<<16 | nzcv<<60]; the flags are the
 * comparison's or nzcv, whichever the condition picks - the other is zero.
 */
.macro cond_select cond
rrr csel_\cond\()_64, 3
    load_flags
    csel x13, x15, x16, \cond
    rrr_end
rrr csel_\cond\()_32, 3
    load_flags
    csel w13, w15, w16, \cond
    rrr_end
rrr csinc_\cond\()_64, 3
    load_flags
    csinc x13, x15, x16, \cond
    rrr_end
rrr csinc_\cond\()_32, 3
    load_flags
    csinc w13, w15, w16, \cond
    rrr_end
rrr csinv_\cond\()_64, 3
    load_flags
    csinv x13, x15, x16, \cond
    rrr_end
rrr csinv_\cond\()_32, 3
    load_flags
    csinv w13, w15, w16, \cond
    rrr_end
rrr csneg_\cond\()_64, 3
    load_flags
    csneg x13, x15, x16, \cond
    rrr_end
rrr csneg_\cond\()_32, 3
    load_flags
    csneg w13, w15, w16, \cond
    rrr_end
.endm
.macro cond_compare name, op, r, imm, cond
.gadget \name
    NOPS
    and x9, x8, #0xffff
    ubfx x10, x8, #16, #16
    ldr x15, [_cpu, x9]
.if \imm == 0
    ldr x10, [_cpu, x10]
.endif
    lsr x12, x8, #32
    load_flags
    and x12, x12, #0xf0000000
    csel x12, xzr, x12, \cond
    \op \r\()15, \r\()10, #0, \cond
    mrs x13, nzcv
    orr w13, w13, w12
    str w13, [_cpu, #CPU_nzcv]
    NEXT
.endm
.macro cond_all cond
cond_select \cond
cond_compare ccmp_\cond\()_64, ccmp, x, 0, \cond
cond_compare ccmp_\cond\()_32, ccmp, w, 0, \cond
cond_compare ccmn_\cond\()_64, ccmn, x, 0, \cond
cond_compare ccmn_\cond\()_32, ccmn, w, 0, \cond
cond_compare ccmpi_\cond\()_64, ccmp, x, 1, \cond
cond_compare ccmpi_\cond\()_32, ccmp, w, 1, \cond
cond_compare ccmni_\cond\()_64, ccmn, x, 1, \cond
cond_compare ccmni_\cond\()_32, ccmn, w, 1, \cond
.endm
cond_all eq
cond_all ne
cond_all cs
cond_all cc
cond_all mi
cond_all pl
cond_all vs
cond_all vc
cond_all hi
cond_all ls
cond_all ge
cond_all lt
cond_all gt
cond_all le

/*
 * ADD/SUB (immediate): [rd_off | rn_off<<16 | (int32) addend<<32]; without
 * flags, so register 31 is SP on both sides.
 */
.gadget addi_64
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr x15, [_cpu, x10]
    add x13, x15, x8, asr #32
    rrr_end
.gadget addi_32
    NOPS
    ubfx x10, x8, #16, #16
    lsr x12, x8, #32
    ldr w15, [_cpu, x10]
    and x9, x8, #0xffff
    add w13, w15, w12
    rrr_end

/* MOV (register): [rd_off | rm_off<<16] */
.gadget movr_64
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr x13, [_cpu, x10]
    rrr_end
.gadget movr_32
    NOPS
    ubfx x10, x8, #16, #16
    and x9, x8, #0xffff
    ldr w13, [_cpu, x10]
    rrr_end

/*
 * UBFM/SBFM as a pair of 64-bit shifts, which is what every alias (LSL, LSR,
 * ASR, UBFX, UBFIZ, SXTW, ...) comes to: left so that the field's top bit is
 * bit 63, then right to its place. [rd_off | rn_off<<16 | left<<32 | right<<48]
 */
.macro bitfield name, right, w
.gadget \name
    NOPS
    ubfx x10, x8, #16, #16
    ubfx x11, x8, #32, #16
    ldr x15, [_cpu, x10]
    lsr x12, x8, #48
    and x9, x8, #0xffff
    lsl x15, x15, x11
    \right x13, x15, x12
.if \w == 32
    mov w13, w13
.endif
    rrr_end
.endm
bitfield bitf_u, lsr, 64
bitfield bitf_s64, asr, 64
bitfield bitf_s32, asr, 32

/* BFM: [rd_off | rn_off<<16 | rd_off<<32 | rotate<<48][mask of the field in Rd] */
.macro bitfield_insert name, w, r
.gadget \name
    ldp x8, x12, [_pc], #16
    ldr x14, [_pc], #8
    ubfx x10, x8, #16, #16
    ubfx x11, x8, #32, #16
    lsr x13, x8, #48
    ldr \r\()15, [_cpu, x10]
    ldr \r\()16, [_cpu, x11]
    ror \r\()15, \r\()15, \r\()13
    and x9, x8, #0xffff
    eor x15, x15, x16
    and x15, x15, x12
    eor x13, x16, x15
    rrr_end
.endm
bitfield_insert bitf_ins_64, 64, x
bitfield_insert bitf_ins_32, 32, w

/*
 * Register-offset loads and stores, one gadget per size and index form.
 * index: lsl (X index), uxtw, sxtw; scaled by the access size or not at all.
 * Code stream: [gadget][rt_off | rn_off<<16 | rm_off<<32]
 */
.macro mem_index index, amount
    ldr x22, [_pc], #8
    ubfx x9, x22, #16, #16
    ubfx x10, x22, #32, #16
    ldr x14, [_cpu, x9]
    ldr x15, [_cpu, x10]
.ifc \index,lsl
    add _addr, x14, x15, lsl #\amount
.else
    add _addr, x14, w15, \index #\amount
.endif
    and _addr, _addr, #0xffffffffffff
.endm
.macro mem_load name, bits, insn, reg
    read_prep \bits, \name\()_1
    \insn \reg, [_addr]
    and x9, x22, #0xffff
.ifc \reg,w0
    str x0, [_cpu, x9]
.else
.ifc \reg,x0
    str x0, [_cpu, x9]
.else
    str q0, [_cpu, x9]          // the load zeroed the rest of the register
.endif
.endif
    gret
    read_bullshit \bits, \name\()_1
.endm
.macro index_loads_as ix, name, bits, amount, insn, reg
.gadget \name\()_\ix\()_0
    mem_index \ix, 0
    mem_load \name\()_\ix\()_0, \bits, \insn, \reg
.if \amount
.gadget \name\()_\ix\()_s
    mem_index \ix, \amount
    mem_load \name\()_\ix\()_s, \bits, \insn, \reg
.endif
.endm
.macro index_loads name, bits, amount, insn, reg
    index_loads_as lsl,  \name, \bits, \amount, \insn, \reg
    index_loads_as uxtw, \name, \bits, \amount, \insn, \reg
    index_loads_as sxtw, \name, \bits, \amount, \insn, \reg
.endm
/*
 * The store's value register must survive write_prep's miss path, which calls
 * C: x23 for general registers, q8 (callee-saved low half) is not enough for
 * a Q register, so vector stores reload the value after the translation.
 */
.macro index_stores_as ix, name, bits, amount, insn, reg, vec
.gadget \name\()_\ix\()_0
    mem_index \ix, 0
    index_store_body \name\()_\ix\()_0, \bits, \insn, \reg, \vec
.if \amount
.gadget \name\()_\ix\()_s
    mem_index \ix, \amount
    index_store_body \name\()_\ix\()_s, \bits, \insn, \reg, \vec
.endif
.endm
.macro index_stores name, bits, amount, insn, reg, vec
    index_stores_as lsl,  \name, \bits, \amount, \insn, \reg, \vec
    index_stores_as uxtw, \name, \bits, \amount, \insn, \reg, \vec
    index_stores_as sxtw, \name, \bits, \amount, \insn, \reg, \vec
.endm
.macro index_store_body name, bits, insn, reg, vec
    mov x24, _addr
    write_prep \bits, \name\()_1
    and x9, x22, #0xffff
.if \vec
    ldr q0, [_cpu, x9]
.else
    ldr x0, [_cpu, x9]
.endif
    \insn \reg, [_addr]
    write_done \bits, \name\()_1
    gret
    write_bullshit \bits, \name\()_1
.endm

index_loads  ldx_8,     8,   0, ldrb,  w0
index_loads  ldx_16,    16,  1, ldrh,  w0
index_loads  ldx_32,    32,  2, ldr,   w0
index_loads  ldx_64,    64,  3, ldr,   x0
index_loads  ldx_8s64,  8,   0, ldrsb, x0
index_loads  ldx_16s64, 16,  1, ldrsh, x0
index_loads  ldx_32s64, 32,  2, ldrsw, x0
index_loads  ldx_8s32,  8,   0, ldrsb, w0
index_loads  ldx_16s32, 16,  1, ldrsh, w0
index_loads  ldx_v8,    8,   0, ldr,   b0
index_loads  ldx_v16,   16,  1, ldr,   h0
index_loads  ldx_v32,   32,  2, ldr,   s0
index_loads  ldx_v64,   64,  3, ldr,   d0
index_loads  ldx_v128,  128, 4, ldr,   q0
index_stores stx_8,     8,   0, strb,  w0, 0
index_stores stx_16,    16,  1, strh,  w0, 0
index_stores stx_32,    32,  2, str,   w0, 0
index_stores stx_64,    64,  3, str,   x0, 0
index_stores stx_v8,    8,   0, str,   b0, 1
index_stores stx_v16,   16,  1, str,   h0, 1
index_stores stx_v32,   32,  2, str,   s0, 1
index_stores stx_v64,   64,  3, str,   d0, 1
index_stores stx_v128,  128, 4, str,   q0, 1

/*
 * Vector loads and stores with an immediate offset: mode 0 [Xn, #i],
 * 1 pre-index, 2 post-index.
 * Code stream: [gadget][vt_off | rn_off<<16 | (int32) offset<<32]
 */
.macro vmem name, load, bits, reg, mode
.gadget \name\()_m\mode
    ldr x22, [_pc], #8
    ubfx x9, x22, #16, #16
    ldr x14, [_cpu, x9]
.if \mode == 2
    and _addr, x14, #0xffffffffffff
.else
    add _addr, x14, x22, asr #32
    and _addr, _addr, #0xffffffffffff
.endif
    mov x24, _addr
.if \load
    read_prep \bits, \name\()_m\mode\()_1
    ldr \reg, [_addr]
    and x9, x22, #0xffff
    str q0, [_cpu, x9]
.else
    write_prep \bits, \name\()_m\mode\()_1
    and x9, x22, #0xffff
    ldr q0, [_cpu, x9]
    str \reg, [_addr]
    write_done \bits, \name\()_m\mode\()_1
.endif
.if \mode
    ubfx x9, x22, #16, #16
.if \mode == 1
    str x24, [_cpu, x9]
.else
    add x24, x24, x22, asr #32
    and x24, x24, #0xffffffffffff
    str x24, [_cpu, x9]
.endif
.endif
    gret
.if \load
    read_bullshit \bits, \name\()_m\mode\()_1
.else
    write_bullshit \bits, \name\()_m\mode\()_1
.endif
.endm
.irp m, 0, 1, 2
vmem vld_32,  1, 32,  s0, \m
vmem vld_64,  1, 64,  d0, \m
vmem vld_128, 1, 128, q0, \m
vmem vst_32,  0, 32,  s0, \m
vmem vst_64,  0, 64,  d0, \m
vmem vst_128, 0, 128, q0, \m
.endr

/*
 * LD1-LD4/ST1-ST4 (multiple structures) and LD1R: the same instruction on the
 * translated address, to or from v0-v3, and one LD1/ST1 for the guest's
 * registers, which are neighbours in the frame (gen.c keeps the lists that
 * wrap from v31 to v0 on the older path). _p: post-index, by an immediate.
 * Code stream: [gadget][vt_off | rn_off<<16 | increment<<32]
 */
.macro vstruct_frame n, ld
.if \n == 1
    .inst 0x4c007000 | (\ld << 22) | (9 << 5)
.elseif \n == 2
    .inst 0x4c00a000 | (\ld << 22) | (9 << 5)
.elseif \n == 3
    .inst 0x4c006000 | (\ld << 22) | (9 << 5)
.else
    .inst 0x4c002000 | (\ld << 22) | (9 << 5)
.endif
.endm
.macro vstruct_as name, n, bits, load, op, post
.gadget \name
    ldr x22, [_pc], #8
    ubfx x9, x22, #16, #16
    ldr x14, [_cpu, x9]
    and _addr, x14, #0xffffffffffff
    mov x24, _addr
.if \load
    read_prep \bits, \name\()_1
    .inst \op | (7 << 5)            // ld* {v0...}, [x7]
    and x9, x22, #0xffff
    add x9, _cpu, x9
    vstruct_frame \n, 0
.else
    write_prep \bits, \name\()_1
    and x9, x22, #0xffff
    add x9, _cpu, x9
    vstruct_frame \n, 1
    .inst \op | (7 << 5)
    write_done \bits, \name\()_1
.endif
.if \post
    ubfx x9, x22, #16, #16
    add x24, x24, x22, lsr #32
    and x24, x24, #0xffffffffffff
    str x24, [_cpu, x9]
.endif
    gret
.if \load
    read_bullshit \bits, \name\()_1
.else
    write_bullshit \bits, \name\()_1
.endif
.endm
.macro vstruct name, n, bits, load, op
    vstruct_as \name, \n, \bits, \load, \op, 0
    vstruct_as \name\()_p, \n, \bits, \load, \op, 1
.endm
#define VEC(kind, op)
#define VSTRUCT(n, bits, load, op) vstruct vs_##op, n, bits, load, 0x##op
#include "native-ops.h"
#undef VEC
#undef VSTRUCT
