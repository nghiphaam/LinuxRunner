#ifndef ASBESTOS_HOST_FUNCTIONS_H
#define ASBESTOS_HOST_FUNCTIONS_H

#include "emu/tlb.h"

// Some guest functions are pure computation that the engine would work through
// one instruction at a time: the elliptic curves, ChaCha20 and Poly1305 of an
// SSH connection, copying and searching memory. When a program is about to run
// such a function, and its code is one that was looked at beforehand
// (host_functions_table.h), the engine runs its own compiled version instead.
//
// Nothing is guessed from names or symbols, and nothing changes for a function
// that is not known: another build of a library runs as before.
struct cpu_state;
// The number of the host version of the function that starts at ip, or 0.
// *end: the guest address after its last instruction.
unsigned host_function_find(addr_t ip, struct tlb *tlb, addr_t *end);
// Called by gadget_host_function. 0: run the guest's code; 1: done, return to
// the caller; 2: done, go on at end.
unsigned long host_function_call(struct cpu_state *cpu, struct tlb *tlb, unsigned long number, addr_t end, uintptr_t sp);
// For the signal handler: nonzero if the fault came from a host function's
// access to guest memory. It then goes on at host_function_faulted with this sp.
uintptr_t host_function_fault(void);
void host_function_faulted(void);
#endif
