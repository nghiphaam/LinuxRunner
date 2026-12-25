// Sleeping system calls must end at once when something happens, however long
// the engine lets the thread sleep. Signals are aimed at the moment a thread
// goes to sleep; one that is missed shows as a long delay, because a second
// signal of the same kind does not wake again. Passes on Linux.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/futex.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <time.h>
#include <unistd.h>
#define LIMIT_MS 800   // a missed wake-up takes a second or more
static int failures, rounds = 1500;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); failures++; } } while (0)
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
static void nap(long us) { struct timespec t = {us / 1000000, us % 1000000 * 1000}; nanosleep(&t, NULL); }
static void handler(int s) { (void) s; }
static int pipes[2], pair[2], listener, epfd, efd; static unsigned word; static pid_t sleeper;
static long op_futex(void) { return syscall(__NR_futex, &word, FUTEX_WAIT_PRIVATE, 0, NULL, NULL, 0); }
static long op_futex_long(void) { struct timespec t = {60, 0}; return syscall(__NR_futex, &word, FUTEX_WAIT_PRIVATE, 0, &t, NULL, 0); }
static long op_pipe(void) { char c; return read(pipes[0], &c, 1); }
static long op_recv(void) { char c; return recv(pair[0], &c, 1, 0); }
static long op_accept(void) { return accept(listener, NULL, NULL); }
static long op_poll(void) { struct pollfd p[2] = {{pipes[0], POLLIN, 0}, {pair[0], POLLIN, 0}}; return poll(p, 2, -1); }
static long op_poll_event(void) { struct pollfd p[2] = {{pipes[0], POLLIN, 0}, {efd, POLLIN, 0}}; return poll(p, 2, -1); }
static long op_select(void) { fd_set s; FD_ZERO(&s); FD_SET(pipes[0], &s); return select(pipes[0] + 1, &s, NULL, NULL, NULL); }
static long op_epoll(void) { struct epoll_event e; return epoll_wait(epfd, &e, 1, -1); }
static long op_eventfd(void) { uint64_t v; return read(efd, &v, 8); }
static long op_wait(void) { return waitpid(sleeper, NULL, 0); }
static long op_nanosleep(void) { struct timespec t = {60, 0}; return nanosleep(&t, NULL); }
static struct { const char *name; long (*run)(void); } ops[] = {{"futex", op_futex}, {"futex with timeout", op_futex_long},
    {"pipe read", op_pipe}, {"recv", op_recv}, {"accept", op_accept}, {"poll", op_poll}, {"poll with eventfd", op_poll_event}, {"select", op_select},
    {"epoll_wait", op_epoll}, {"eventfd read", op_eventfd}, {"waitpid", op_wait}, {"nanosleep", op_nanosleep}};
static atomic_int done_count, stop, wrong;
static void *blocker(void *arg) {
    long (*run)(void) = arg;
    while (!stop) { errno = 0; long r = run(); if (r != -1 || errno != EINTR) { wrong = errno ? errno : 9999; } done_count++; }
    return NULL;
}
static void signals(int which) {
    pthread_t t; done_count = stop = wrong = 0; unsigned seed = which + 1; double worst = 0;
    pthread_create(&t, NULL, blocker, (void *) ops[which].run);
    for (int i = 0; i < rounds; i++) {
        int seen = done_count; double start = now(); nap(rand_r(&seed) % 60);
        while (done_count == seen && now() - start < 15000) { pthread_kill(t, SIGUSR1); nap(200); }
        double took = now() - start; if (took > worst) worst = took;
        if (took > LIMIT_MS) break;
    }
    stop = 1; while (pthread_tryjoin_np(t, NULL)) { pthread_kill(t, SIGUSR1); nap(1000); }
    CHECK(worst < LIMIT_MS && !wrong, "%s: a signal took %.0f ms (error %d)", ops[which].name, worst, wrong);
    if (getenv("SHOW")) printf("%-20s worst %.1f ms\n", ops[which].name, worst);
}
static void *run_forever(void *arg) { long (*run)(void) = arg; for (;;) run(); return NULL; }
static void exits(int which) {   // exit_group while threads sleep in the call
    double worst = 0;
    for (int i = 0; i < 25; i++) {
        double start = now(); pid_t p = fork();
        if (p == 0) { pthread_t t; for (int k = 0; k < 3; k++) pthread_create(&t, NULL, run_forever, (void *) ops[which].run); nap(i * 400); _exit(3); }
        int st; waitpid(p, &st, 0); double took = now() - start; if (took > worst) worst = took;
        CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 3, "%s exit status %#x", ops[which].name, st);
    }
    CHECK(worst < LIMIT_MS + 1500, "%s: exit took %.0f ms", ops[which].name, worst);
    if (getenv("SHOW")) printf("%-20s exit worst %.1f ms\n", ops[which].name, worst);
}
static void *epoll_one(void *arg) { struct epoll_event e; int n = epoll_wait(*(int *) arg, &e, 1, 8000); return (void *) (long) n; }
static void events(void) {
    // Two threads in one epoll: each accepts one of two waiting messages.
    int p[2], ep = epoll_create1(0); if (pipe(p)) return;
    struct epoll_event e = {.events = EPOLLIN}; epoll_ctl(ep, EPOLL_CTL_ADD, p[0], &e);
    for (int i = 0; i < 20; i++) {
        pthread_t a, b; pthread_create(&a, NULL, epoll_one, &ep); nap(i * 300); pthread_create(&b, NULL, epoll_one, &ep); nap(20000);
        double start = now(); if (write(p[1], "xy", 2) != 2) break;
        void *ra, *rb; pthread_join(a, &ra); pthread_join(b, &rb); double took = now() - start;
        CHECK(ra == (void *) 1 && rb == (void *) 1 && took < LIMIT_MS, "level-triggered, two waiters: %ld %ld, %.0f ms", (long) ra, (long) rb, took);
        char c[2]; if (read(p[0], c, 2) != 2) break;
    }
    // A blocked signal reported by a signalfd in epoll.
    sigset_t set; sigemptyset(&set); sigaddset(&set, SIGUSR2); pthread_sigmask(SIG_BLOCK, &set, NULL);
    int sfd = signalfd(-1, &set, SFD_NONBLOCK), es = epoll_create1(0); epoll_ctl(es, EPOLL_CTL_ADD, sfd, &e);
    for (int i = 0; i < 5; i++) {
        pid_t child = fork(); if (child == 0) { nap(60000 + i * 1000); kill(getppid(), SIGUSR2); _exit(0); }
        double start = now(); struct epoll_event got; int n; while ((n = epoll_wait(es, &got, 1, 8000)) < 0 && errno == EINTR) {}
        CHECK(n == 1 && now() - start < LIMIT_MS, "signalfd: %d after %.0f ms", n, now() - start);
        struct signalfd_siginfo si; if (read(sfd, &si, sizeof si) != sizeof si) CHECK(0, "signalfd read"); waitpid(child, NULL, 0);
    }
    // The other side of a terminal goes away.
    int m = posix_openpt(O_RDWR | O_NOCTTY); grantpt(m); unlockpt(m); char name[64]; if (ptsname_r(m, name, sizeof name)) CHECK(0, "ptsname");
    pid_t child = fork(); if (child == 0) { setsid(); int s = open(name, O_RDWR); ioctl(s, TIOCSCTTY, 0); close(m); nap(300000); _exit(0); }
    nap(100000); double start = now(); struct pollfd pm = {m, POLLIN, 0}; int n; while ((n = poll(&pm, 1, 8000)) < 0 && errno == EINTR) {}
    CHECK(n == 1 && (pm.revents & POLLHUP) && now() - start < LIMIT_MS + 300, "terminal closed: %d %#x after %.0f ms", n, pm.revents, now() - start);
    waitpid(child, NULL, 0);
}
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc > 1) rounds = atoi(argv[1]);
    struct sigaction sa = {.sa_handler = handler}; sigaction(SIGUSR1, &sa, NULL);
    if (pipe(pipes) || socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return 1;
    listener = socket(AF_INET, SOCK_STREAM, 0); struct sockaddr_in in = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    bind(listener, (void *) &in, sizeof in); listen(listener, 5); efd = eventfd(0, 0); epfd = epoll_create1(0);
    struct epoll_event e = {.events = EPOLLIN}; epoll_ctl(epfd, EPOLL_CTL_ADD, pair[0], &e); epoll_ctl(epfd, EPOLL_CTL_ADD, efd, &e);
    if (!(sleeper = fork())) { for (;;) pause(); }
    for (unsigned i = 0; i < sizeof ops / sizeof *ops; i++) { signals(i); if (ops[i].run != op_wait) exits(i); }
    events();
    kill(sleeper, SIGKILL);
    puts(failures ? "FAIL sleep_wakeup" : "PASS sleep_wakeup"); return failures != 0;
}
