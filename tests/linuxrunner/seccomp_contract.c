// seccomp filters through prctl, as OpenSSH's sshd installs them. The same
// program passes on a Linux PC (arm64 or x86-64), except where noted.
#define _GNU_SOURCE
#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__aarch64__)
#define ARCH AUDIT_ARCH_AARCH64
#else
#define ARCH AUDIT_ARCH_X86_64
#endif
static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); failures++; } } while (0)
#define ST(c, k) BPF_STMT(c, k)
#define J(c, k, t, f) BPF_JUMP(c, k, t, f)
#define LOAD(field) ST(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define RET(v) ST(BPF_RET | BPF_K, v)
static int install(struct sock_filter *f, unsigned n) {
    struct sock_fprog p = {.len = n, .filter = f};
    errno = 0; return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &p);
}
#define INSTALL(...) ({ struct sock_filter f_[] = {__VA_ARGS__}; install(f_, sizeof f_ / sizeof *f_); })
static int child(void (*run)(void)) {
    fflush(stdout); pid_t p = fork();
    if (p == 0) { failures = 0; prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); run(); fflush(stdout); _exit(failures ? 99 : 0); }
    int st; waitpid(p, &st, 0); return st;
}
static void answers(void) {
    CHECK(INSTALL(LOAD(arch), J(BPF_JMP | BPF_JEQ | BPF_K, ARCH, 1, 0), RET(SECCOMP_RET_KILL_PROCESS), LOAD(nr),
        J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getppid, 0, 1), RET(SECCOMP_RET_ERRNO | 77),
        J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getpgid, 0, 3), LOAD(args[0]), J(BPF_JMP | BPF_JGT | BPF_K, 1000000, 0, 1),
        RET(SECCOMP_RET_ERRNO | EPERM), RET(SECCOMP_RET_ALLOW)) == 0, "install: %s", strerror(errno));
    CHECK(prctl(PR_GET_SECCOMP) == 2, "PR_GET_SECCOMP");
    errno = 0; CHECK(syscall(__NR_getppid) == -1 && errno == 77, "ERRNO answer: %d", errno);
    CHECK(getpgid(0) > 0, "getpgid(0)");
    errno = 0; CHECK(getpgid(2000000) == -1 && errno == EPERM, "argument test: %d", errno);
    // The strictest filter wins, whatever the order; children inherit both.
    CHECK(INSTALL(LOAD(nr), J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getppid, 0, 1), RET(SECCOMP_RET_ALLOW),
        J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getsid, 0, 1), RET(SECCOMP_RET_ERRNO | 5), RET(SECCOMP_RET_ALLOW)) == 0, "second: %s", strerror(errno));
    pid_t p = fork();
    if (p == 0) { errno = 0; int a = syscall(__NR_getppid) == -1 && errno == 77; errno = 0; int b = getsid(0) == -1 && errno == 5; _exit(a && b ? 7 : 8); }
    int st; waitpid(p, &st, 0); CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 7, "inherited: %#x", st);
    p = fork();
    if (p == 0) { execl("/bin/sh", "sh", "-c", "exit 9", NULL); _exit(8); }
    waitpid(p, &st, 0); CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 9, "exec with filters: %#x", st);
}
static void computes(void) {
    // Arithmetic, scratch memory and register jumps, checked through the errno.
    CHECK(INSTALL(LOAD(nr), J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getppid, 1, 0), RET(SECCOMP_RET_ALLOW),
        ST(BPF_LD | BPF_IMM, 100), ST(BPF_ALU | BPF_DIV | BPF_K, 7), ST(BPF_ALU | BPF_LSH | BPF_K, 3), ST(BPF_ALU | BPF_XOR | BPF_K, 1),
        ST(BPF_ST, 5), ST(BPF_LDX | BPF_W | BPF_MEM, 5), ST(BPF_LD | BPF_W | BPF_LEN, 0), ST(BPF_ALU | BPF_ADD | BPF_X, 0),
        ST(BPF_ALU | BPF_SUB | BPF_K, 64), J(BPF_JMP | BPF_JEQ | BPF_X, 0, 0, 1), RET(SECCOMP_RET_ERRNO | 113), RET(SECCOMP_RET_ERRNO | 1)) == 0, "install: %s", strerror(errno));
    errno = 0; CHECK(syscall(__NR_getppid) == -1 && errno == 113, "computed answer: %d", errno);
}
static void refused(void) {
    CHECK(INSTALL(LOAD(nr)) == -1 && errno == EINVAL, "no return");
    CHECK(INSTALL(ST(BPF_LD | BPF_W | BPF_ABS, 64), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "outside the data");
    CHECK(INSTALL(ST(BPF_LD | BPF_W | BPF_ABS, 2), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "unaligned");
    CHECK(INSTALL(ST(BPF_LD | BPF_B | BPF_ABS, 0), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "byte load");
    CHECK(INSTALL(J(BPF_JMP | BPF_JA, 1, 0, 0), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "jump out");
    CHECK(INSTALL(J(BPF_JMP | BPF_JEQ | BPF_K, 1, 0, 1), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "branch out");
    CHECK(INSTALL(ST(BPF_STX, 16), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "scratch out");
    CHECK(INSTALL(ST(BPF_ALU | BPF_DIV | BPF_K, 0), RET(SECCOMP_RET_ALLOW)) == -1 && errno == EINVAL, "divide by zero");
    CHECK(install(NULL, 0) == -1 && errno == EINVAL, "empty");
    CHECK(install((void *) 8, 4) == -1 && errno == EFAULT, "bad address: %d", errno);
#ifdef LINUXRUNNER_ONLY   // answers LinuxRunner refuses instead of ignoring
    CHECK(INSTALL(RET(SECCOMP_RET_TRAP)) == -1 && errno == EINVAL, "TRAP");
    CHECK(prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, NULL) == -1 && errno == EINVAL, "probe");
#endif
}
static void killed(void) {
    INSTALL(LOAD(nr), J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getppid, 0, 1), RET(SECCOMP_RET_KILL_PROCESS), RET(SECCOMP_RET_ALLOW));
    syscall(__NR_getppid);
}
static void *one_thread(void *unused) {
    INSTALL(LOAD(nr), J(BPF_JMP | BPF_JEQ | BPF_K, __NR_getppid, 0, 1), RET(SECCOMP_RET_KILL_THREAD), RET(SECCOMP_RET_ALLOW));
    syscall(__NR_getppid); return (void *) 1;
}
static void thread_only(void) {
    pthread_t t; pthread_create(&t, NULL, one_thread, NULL); pthread_join(t, NULL);
    CHECK(syscall(__NR_getppid) > 0, "a filter belongs to its thread");
    CHECK(prctl(PR_GET_SECCOMP) != 2, "no filter here");
}
int main(void) {
    int st = child(answers); CHECK(st == 0, "answers: %#x", st);
    st = child(computes); CHECK(st == 0, "computes: %#x", st);
    st = child(refused); CHECK(st == 0, "refused: %#x", st);
    st = child(killed); CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGSYS, "killed: %#x", st);
    st = child(thread_only); CHECK(st == 0, "thread: %#x", st);
    fflush(stdout); pid_t p = fork();   // without no_new_privs an ordinary user may not
    if (p == 0) { if (setuid(65534)) _exit(0); _exit(INSTALL(RET(SECCOMP_RET_ALLOW)) == -1 && errno == EACCES ? 0 : 1); }
    waitpid(p, &st, 0); CHECK(st == 0, "needs no_new_privs");
    puts(failures ? "FAIL seccomp" : "PASS seccomp"); return failures != 0;
}
