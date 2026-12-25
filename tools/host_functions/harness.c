// Runs the functions of asbestos/host_functions.c on memory given on stdin, for
// find.py. Build it for ARM64 with the engine's compiler options (they are in
// build/compile_commands.json) and -I. from the repository's root:
//   cc $OPTIONS -I. -O2 -o harness tools/host_functions/harness.c
#include <assert.h>
#include <stdio.h>
#include "asbestos/host_functions.c"

#define HEAP 0x50000000ull
#define SIZE 65536
static char mem[SIZE];
__thread page_t tlb_filling_page;
volatile addr_t g_watch_page_val;
void c_watch_write_hit(addr_t addr, const char *caller) { (void) addr; (void) caller; }
void asbestos_flush_dirty_page(struct tlb *tlb) { (void) tlb; }
bool __tlb_read_cross_page(struct tlb *tlb, addr_t addr, char *out, unsigned size) { (void) tlb; (void) addr; (void) out; (void) size; return false; }
void *tlb_handle_miss(struct tlb *tlb, addr_t addr, int type) {
    (void) tlb; (void) type;
    return addr < HEAP || addr >= HEAP + SIZE ? NULL : mem + (addr - HEAP);
}

int main(void) {
    static struct tlb tlb;
    static struct mmu mmu;
    static struct cpu_state cpu;
    tlb.mmu = &mmu;
    for (int i = 0; i < TLB_SIZE; i++) tlb.entries[i].page = tlb.entries[i].page_if_writable = 1;
    for (char name[32]; fread(name, sizeof name, 1, stdin) == 1;) {
        if (fread(cpu.regs, 8, 9, stdin) != 9 || fread(mem, SIZE, 1, stdin) != 1) return 1;
        unsigned i = 0;
        while (i < HF_COUNT && strcmp(names[i], name)) i++;
        assert(i < HF_COUNT);
        struct ctx c = {&cpu, &tlb, 0, &copying};
        char ok = host_functions[i](&c);
        fwrite(&ok, 1, 1, stdout); fwrite(cpu.regs, 8, 9, stdout); fwrite(mem, SIZE, 1, stdout);
    }
    return 0;
}
