#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>
#include "kernel/calls.h"
#include "kernel/task.h"
#include "kernel/ipc.h"
#include "kernel/capture_shm.h"

#define PRCTL_SET_KEEPCAPS_ 8
#define PRCTL_SET_NAME_ 15

// seccomp(2) filters: classic BPF over the system call's number and arguments.
// OpenSSH 10.4 and later end every connection when this cannot be set up.
// Installed with prctl only. Not implemented, and refused when installed: the
// actions that hand a call to a handler, tracer or supervisor (TRAP, TRACE,
// USER_NOTIF), so programs that need those keep running without a filter.
// Probing with a NULL program also stays EINVAL ("no seccomp here"): browsers
// would otherwise go on to a sandbox that needs namespaces as well.
struct seccomp_insn { uint16_t code; uint8_t jt, jf; uint32_t k; };
struct seccomp_filter {
    atomic_uint refs;
    struct seccomp_filter *previous;   // every filter runs; the strictest answer counts
    unsigned count;
    struct seccomp_insn insns[];
};
struct seccomp_data { int32_t nr; uint32_t arch; uint64_t pc, args[6]; };
#define SECCOMP_ARCH_AARCH64 0xc00000b7u
#define SECCOMP_MAX_INSNS 4096
#define SECCOMP_MAX_FILTERS 32
#define SECCOMP_RET_KILL_PROCESS_ 0x80000000u
#define SECCOMP_RET_KILL_THREAD_ 0u
#define SECCOMP_RET_ERRNO_ 0x00050000u
#define SECCOMP_RET_LOG_ 0x7ffc0000u
#define SECCOMP_RET_ALLOW_ 0x7fff0000u

static bool seccomp_action_supported(uint32_t value) {
    switch (value & 0xffff0000u) {
        case SECCOMP_RET_KILL_PROCESS_: case SECCOMP_RET_KILL_THREAD_:
        case SECCOMP_RET_ERRNO_: case SECCOMP_RET_LOG_: case SECCOMP_RET_ALLOW_: return true;
    }
    return false;
}

// Everything Linux allows in a filter, and nothing else: afterwards the program
// can only move forward, ends in a return and stays inside data and scratch.
static bool seccomp_program_valid(const struct seccomp_insn *in, unsigned count) {
    for (unsigned i = 0; i < count; i++) {
        uint32_t k = in[i].k;
        switch (in[i].code) {
            case 0x20: // ld [k]
                if (k >= sizeof(struct seccomp_data) || k % 4) return false;
                break;
            case 0x60: case 0x61: case 0x02: case 0x03: // ld/ldx/st/stx M[k]
                if (k >= 16) return false;
                break;
            case 0x34: // div #k
                if (k == 0) return false;
                break;
            case 0x64: case 0x74: // lsh, rsh #k
                if (k >= 32) return false;
                break;
            case 0x05: // ja
                if (k >= count - i - 1) return false;
                break;
            case 0x15: case 0x1d: case 0x25: case 0x2d: case 0x35: case 0x3d: case 0x45: case 0x4d: // jeq, jgt, jge, jset
                if (in[i].jt >= count - i - 1 || in[i].jf >= count - i - 1) return false;
                break;
            case 0x06: // ret #k
                if (!seccomp_action_supported(k)) return false;
                break;
            case 0x16: // ret a
            case 0x00: case 0x01: case 0x80: case 0x81: // ld/ldx #k, len
            case 0x04: case 0x0c: case 0x14: case 0x1c: case 0x24: case 0x2c: case 0x3c: // add, sub, mul, div
            case 0x44: case 0x4c: case 0x54: case 0x5c: case 0x6c: case 0x7c: case 0x84: case 0xa4: case 0xac: // or, and, shifts, neg, xor
            case 0x07: case 0x87: // tax, txa
                break;
            default: return false;
        }
    }
    return count && (in[count - 1].code == 0x06 || in[count - 1].code == 0x16);
}

static uint32_t seccomp_run(const struct seccomp_filter *f, const struct seccomp_data *data) {
    uint32_t a = 0, x = 0, m[16] = {0}, word;
    for (const struct seccomp_insn *in = f->insns;; in++) {
        uint32_t k = in->k;
        switch (in->code) {
            case 0x20: memcpy(&word, (const char *) data + k, 4); a = word; break;
            case 0x00: a = k; break;
            case 0x01: x = k; break;
            case 0x80: a = sizeof(*data); break;
            case 0x81: x = sizeof(*data); break;
            case 0x60: a = m[k]; break;
            case 0x61: x = m[k]; break;
            case 0x02: m[k] = a; break;
            case 0x03: m[k] = x; break;
            case 0x07: x = a; break;
            case 0x87: a = x; break;
            case 0x04: a += k; break;
            case 0x0c: a += x; break;
            case 0x14: a -= k; break;
            case 0x1c: a -= x; break;
            case 0x24: a *= k; break;
            case 0x2c: a *= x; break;
            case 0x34: a /= k; break;
            case 0x3c: if (x == 0) return SECCOMP_RET_KILL_THREAD_; a /= x; break;
            case 0x44: a |= k; break;
            case 0x4c: a |= x; break;
            case 0x54: a &= k; break;
            case 0x5c: a &= x; break;
            case 0x64: a <<= k; break;
            case 0x6c: a = x < 32 ? a << x : 0; break;
            case 0x74: a >>= k; break;
            case 0x7c: a = x < 32 ? a >> x : 0; break;
            case 0x84: a = -a; break;
            case 0xa4: a ^= k; break;
            case 0xac: a ^= x; break;
            case 0x05: in += k; break;
            case 0x15: in += a == k ? in->jt : in->jf; break;
            case 0x1d: in += a == x ? in->jt : in->jf; break;
            case 0x25: in += a > k ? in->jt : in->jf; break;
            case 0x2d: in += a > x ? in->jt : in->jf; break;
            case 0x35: in += a >= k ? in->jt : in->jf; break;
            case 0x3d: in += a >= x ? in->jt : in->jf; break;
            case 0x45: in += a & k ? in->jt : in->jf; break;
            case 0x4d: in += a & x ? in->jt : in->jf; break;
            case 0x06: return k;
            case 0x16: return seccomp_action_supported(a) ? a : SECCOMP_RET_KILL_PROCESS_;
            default: return SECCOMP_RET_KILL_PROCESS_;
        }
    }
}

struct seccomp_filter *seccomp_retain(struct seccomp_filter *filter) {
    if (filter) atomic_fetch_add_explicit(&filter->refs, 1, memory_order_relaxed);
    return filter;
}
void seccomp_release(struct seccomp_filter *filter) {
    while (filter && atomic_fetch_sub_explicit(&filter->refs, 1, memory_order_acq_rel) == 1) {
        struct seccomp_filter *previous = filter->previous;
        free(filter);
        filter = previous;
    }
}

static int_t seccomp_install(addr_t program_addr) {
    struct { uint16_t count; uint16_t pad[3]; uint64_t insns; } program;
    if (program_addr == 0) return _EINVAL;
    if (user_get(program_addr, program)) return _EFAULT;
    if (program.count == 0 || program.count > SECCOMP_MAX_INSNS) return _EINVAL;
    if (!current->no_new_privs && !ns_capable(21)) return _EACCES;   // CAP_SYS_ADMIN
    unsigned installed = 0;
    for (struct seccomp_filter *f = current->seccomp; f; f = f->previous) installed++;
    if (installed >= SECCOMP_MAX_FILTERS) return _ENOMEM;
    size_t size = program.count * sizeof(struct seccomp_insn);
    struct seccomp_filter *filter = malloc(sizeof(*filter) + size);
    if (filter == NULL) return _ENOMEM;
    if (user_read(program.insns, filter->insns, size)) { free(filter); return _EFAULT; }
    if (!seccomp_program_valid(filter->insns, program.count)) { free(filter); return _EINVAL; }
    atomic_init(&filter->refs, 1);
    filter->count = program.count;
    filter->previous = current->seccomp;   // takes over the task's reference
    current->seccomp = filter;
    return 0;
}

// Returns 1 if the call may run, otherwise its result (0 or a negative errno).
// Does not return when the filter ends the process.
int seccomp_check(unsigned nr, struct cpu_state *cpu) {
    struct seccomp_data data = {.nr = (int32_t) nr, .arch = SECCOMP_ARCH_AARCH64, .pc = cpu->pc};
    memcpy(data.args, cpu->regs, sizeof(data.args));
    uint32_t answer = SECCOMP_RET_ALLOW_;
    for (struct seccomp_filter *f = current->seccomp; f; f = f->previous) {
        uint32_t r = seccomp_run(f, &data);
        // Linux compares the action as a signed number: KILL_PROCESS is lowest.
        if ((int32_t) (r & 0xffff0000u) < (int32_t) (answer & 0xffff0000u)) answer = r;
    }
    switch (answer & 0xffff0000u) {
        case SECCOMP_RET_ALLOW_: case SECCOMP_RET_LOG_: return 1;
        case SECCOMP_RET_ERRNO_: {
            unsigned error = answer & 0xffff;
            return -(int) (error > 4095 ? 4095 : error);
        }
    }
    printk("%d(%s) seccomp: system call %u not allowed\n", current->pid, current->comm, nr);
    lock(&pids_lock);
    bool only_thread = current->group->threads.next->next == &current->group->threads;
    unlock(&pids_lock);
    if ((answer & 0xffff0000u) == SECCOMP_RET_KILL_THREAD_ && !only_thread)
        do_exit(SIGSYS_);
    do_exit_group(SIGSYS_);
}

int_t sys_prctl(dword_t option, addr_t arg2, addr_t arg3, addr_t arg4, addr_t arg5) {
    switch (option) {
        case LR_PR_CAPTURE_SHM:
            if (arg2 != LR_CAPTURE_SHM_VERSION || arg3 || arg4 || arg5) return _EINVAL;
            return ipc_capture_shm_enable();
        case 1: // PR_SET_PDEATHSIG
            if (arg2 >= NUM_SIGS) return _EINVAL;   // 0 clears
            current->pdeath_signal = (int) arg2;
            return 0;
        case 2: { // PR_GET_PDEATHSIG
            int_t signal = current->pdeath_signal;
            if (user_put(arg2, signal)) return _EFAULT;
            return 0;
        }
        case 3: // PR_GET_DUMPABLE
            return current->mm ? atomic_load(&current->mm->dumpable) : 0;
        case 4: // PR_SET_DUMPABLE
            if (arg2 > 1) return _EINVAL;
            mm_set_dumpable(current->mm, arg2);
            return 0;
        case 38: // PR_SET_NO_NEW_PRIVS
            if (arg2 != 1 || arg3 || arg4 || arg5) return _EINVAL;
            current->no_new_privs = true;
            return 0;
        case 39: // PR_GET_NO_NEW_PRIVS
            if (arg2 || arg3 || arg4 || arg5) return _EINVAL;
            return current->no_new_privs;
        case 21: // PR_GET_SECCOMP
            return current->seccomp ? 2 : _EINVAL;
        case 22: // PR_SET_SECCOMP
            return arg2 == 2 /* SECCOMP_MODE_FILTER */ ? seccomp_install(arg3) : _EINVAL;
        case PRCTL_SET_KEEPCAPS_:
            if (arg2 > 1) return _EINVAL;
            current->keep_caps = arg2;
            return 0;
        case 7: // PR_GET_KEEPCAPS
            return current->keep_caps;
        case 23: // PR_CAPBSET_READ
            if (arg2 > 40) return _EINVAL;
            return (current->cap_bounding >> arg2) & 1;
        case 24: // PR_CAPBSET_DROP (one-way, inherited by fork and exec)
            if (arg2 > 40) return _EINVAL;
            if (!ns_capable(8)) return _EPERM; // CAP_SETPCAP
            current->cap_bounding &= ~(1ull << arg2);
            return 0;
        case PRCTL_SET_NAME_: {
            char name[16];
            if (user_read_string(arg2, name, sizeof(name) - 1))
                return _EFAULT;
            name[sizeof(name) - 1] = '\0';
            STRACE("prctl(PRCTL_SET_NAME, \"%s\")", name);
            strcpy(current->comm, name);
            return 0;
        }
        default:
            STRACE("prctl(%#x)", option);
            return _EINVAL;
    }
}

int_t sys_arch_prctl(int_t code, addr_t addr) {
    STRACE("arch_prctl(%#x, %#x)", code, addr);
    return _EINVAL;
}

#define MEMBARRIER_CMD_QUERY 0
#define MEMBARRIER_CMD_GLOBAL (1 << 0)
#define MEMBARRIER_CMD_GLOBAL_EXPEDITED (1 << 1)
#define MEMBARRIER_CMD_REGISTER_GLOBAL_EXPEDITED (1 << 2)
#define MEMBARRIER_CMD_PRIVATE_EXPEDITED (1 << 3)
#define MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED (1 << 4)
#define MEMBARRIER_CMD_PRIVATE_EXPEDITED_SYNC_CORE (1 << 5)
#define MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED_SYNC_CORE (1 << 6)
#define MEMBARRIER_CMD_PRIVATE_EXPEDITED_RSEQ (1 << 7)
#define MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED_RSEQ (1 << 8)

#define MEMBARRIER_SUPPORTED_CMDS \
    (MEMBARRIER_CMD_GLOBAL | \
     MEMBARRIER_CMD_GLOBAL_EXPEDITED | \
     MEMBARRIER_CMD_REGISTER_GLOBAL_EXPEDITED | \
     MEMBARRIER_CMD_PRIVATE_EXPEDITED | \
     MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED | \
     MEMBARRIER_CMD_PRIVATE_EXPEDITED_SYNC_CORE | \
     MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED_SYNC_CORE)

int_t sys_membarrier(int_t cmd, dword_t flags, int_t cpu_id) {
    STRACE("membarrier(%#x, %#x, %d)", cmd, flags, cpu_id);
    if (cmd == MEMBARRIER_CMD_QUERY)
        return MEMBARRIER_SUPPORTED_CMDS;
    if (flags != 0)
        return _EINVAL;
    if (!(cmd & MEMBARRIER_SUPPORTED_CMDS) || (cmd & ~MEMBARRIER_SUPPORTED_CMDS))
        return _EINVAL;
    (void)cpu_id;
    atomic_thread_fence(memory_order_seq_cst);
    return 0;
}

#define RSEQ_FLAG_UNREGISTER 1
#define RSEQ_ABI_SIZE 32

int_t sys_rseq(addr_t rseq_addr, dword_t rseq_len, int_t flags, dword_t sig) {
    STRACE("rseq(%#llx, %u, %#x, %#x)", (unsigned long long)rseq_addr, rseq_len, flags, sig);
    if (flags & ~RSEQ_FLAG_UNREGISTER)
        return _EINVAL;

    if (flags & RSEQ_FLAG_UNREGISTER) {
        if (!current->rseq_registered || current->rseq_addr != rseq_addr || current->rseq_sig != sig)
            return _EINVAL;
        current->rseq_addr = 0;
        current->rseq_len = 0;
        current->rseq_sig = 0;
        current->rseq_registered = false;
        return 0;
    }

    if (current->rseq_registered || rseq_addr == 0 || rseq_len < RSEQ_ABI_SIZE)
        return _EINVAL;

    dword_t cpu = 0;
    qword_t rseq_cs = 0;
    dword_t abi_flags = 0;
    if (user_put(rseq_addr, cpu) ||
        user_put(rseq_addr + 4, cpu) ||
        user_put(rseq_addr + 8, rseq_cs) ||
        user_put(rseq_addr + 16, abi_flags))
        return _EFAULT;

    current->rseq_addr = rseq_addr;
    current->rseq_len = rseq_len;
    current->rseq_sig = sig;
    current->rseq_registered = true;
    return 0;
}

#define REBOOT_MAGIC1 0xfee1dead
#define REBOOT_MAGIC2 672274793
#define REBOOT_MAGIC2A 85072278
#define REBOOT_MAGIC2B 369367448
#define REBOOT_MAGIC2C 537993216

#define REBOOT_CMD_CAD_OFF 0
#define REBOOT_CMD_CAD_ON 0x89abcdef

int_t sys_reboot(int_t magic, int_t magic2, int_t cmd) {
    STRACE("reboot(%#x, %d, %d)", magic, magic2, cmd);
    if (!superuser())
        return _EPERM;
    if (magic != (int) REBOOT_MAGIC1 ||
            (magic2 != REBOOT_MAGIC2 &&
             magic2 != REBOOT_MAGIC2A &&
             magic2 != REBOOT_MAGIC2B &&
             magic2 != REBOOT_MAGIC2C))
        return _EINVAL;

    switch (cmd) {
        case REBOOT_CMD_CAD_ON:
        case REBOOT_CMD_CAD_OFF:
            return 0;
        default:
            return _EPERM;
    }
}
