// Blocks decoded in one process are reused as templates by later ones. The same
// address holds different code here in process after process, is changed after
// it ran, and ends at a page boundary with different second pages: every result
// must come from the code that is there now. Also: signals and stop/continue
// reach a process that only makes system calls.
#define _GNU_SOURCE
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define BASE ((uint32_t *) 0x5500000000ul)
static uint32_t movz(unsigned rd, unsigned v) { return 0xD2800000u | v << 5 | rd; }
static uint32_t add_imm(unsigned rd, unsigned v) { return 0x91000000u | v << 10 | rd << 5 | rd; }
#define RET 0xD65F03C0u

static void put(uint32_t *at, const uint32_t *code, unsigned n) {
    for (unsigned i = 0; i < n; i++) at[i] = code[i];
    __builtin___clear_cache((char *) at, (char *) (at + n));
}
static int child(unsigned variant) {
    if (mmap(BASE, 8192, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) != BASE) return 2;
    uint64_t (*volatile near)(void) = (void *) BASE, (*volatile across)(void) = (void *) (BASE + 1022);
    // the first instruction is the same in every variant, the rest is not
    put(BASE, (uint32_t[]) {movz(0, 7), add_imm(0, variant), RET}, 3);
    put(BASE + 1022, (uint32_t[]) {movz(0, 9), add_imm(0, 1), add_imm(0, variant * 3), RET}, 4);
    for (int i = 0; i < 100; i++)
        if (near() != 7 + variant || across() != 10 + variant * 3) return 3;
    put(BASE, (uint32_t[]) {movz(0, 7), add_imm(0, variant + 100), RET}, 3);          // the same start again, changed
    put(BASE + 1024, (uint32_t[]) {add_imm(0, variant + 200), RET}, 2);               // only the second page
    for (int i = 0; i < 100; i++)
        if (near() != 107 + variant || across() != 210 + variant) return 4;
    return 0;
}

static volatile sig_atomic_t signals;
static void on_usr1(int sig) { (void) sig; signals++; }

int main(void) {
    for (unsigned round = 0; round < 60; round++) {
        pid_t pid = fork();
        if (pid == 0) _exit(child(round % 5));
        int status;
        if (waitpid(pid, &status, 0) != pid || status) { printf("FAIL code round=%u status=%#x\n", round, status); return 1; }
    }
    int fds[2];
    if (pipe(fds)) return 1;
    pid_t pid = fork();
    if (pid == 0) {
        struct sigaction action = {.sa_handler = on_usr1};
        sigaction(SIGUSR1, &action, NULL);
        char ready = 1;
        if (write(fds[1], &ready, 1) != 1) _exit(1);
        int told = 0;
        while (signals < 50) {
            syscall(SYS_getppid);
            if (signals > told) { told++; if (write(fds[1], &ready, 1) != 1) _exit(1); }
        }
        _exit(42);
    }
    char byte;
    int status;
    if (read(fds[0], &byte, 1) != 1) return 1;
    alarm(40);
    for (int i = 0; i < 50; i++) {
        kill(pid, SIGUSR1);
        if (i < 49 && read(fds[0], &byte, 1) != 1) { printf("FAIL signal %d\n", i); return 1; }
        if (i == 25) {
            kill(pid, SIGSTOP);
            if (waitpid(pid, &status, WUNTRACED) != pid || !WIFSTOPPED(status)) { printf("FAIL stop\n"); return 1; }
            kill(pid, SIGCONT);
        }
    }
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 42) { printf("FAIL signals status=%#x\n", status); return 1; }
    printf("PASS code_template_contract\n");
    return 0;
}
