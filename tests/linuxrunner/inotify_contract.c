// inotify(7) as Linux delivers it: the same program passes on a Linux PC.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
static int in, failures;
static char dir[] = "/tmp/inotify-XXXXXX", got[8192];
static uint32_t cookies[2];

static const char *drain(void) {
    static const struct { uint32_t bit; const char *name; } bits[] = {
        {IN_ACCESS, "ACCESS"}, {IN_MODIFY, "MODIFY"}, {IN_ATTRIB, "ATTRIB"}, {IN_CLOSE_WRITE, "CLOSE_WRITE"},
        {IN_CLOSE_NOWRITE, "CLOSE_NOWRITE"}, {IN_OPEN, "OPEN"}, {IN_MOVED_FROM, "MOVED_FROM"}, {IN_MOVED_TO, "MOVED_TO"},
        {IN_CREATE, "CREATE"}, {IN_DELETE, "DELETE"}, {IN_DELETE_SELF, "DELETE_SELF"}, {IN_MOVE_SELF, "MOVE_SELF"},
        {IN_IGNORED, "IGNORED"}, {IN_Q_OVERFLOW, "OVERFLOW"}, {IN_ISDIR, "+DIR"}};
    char buf[65536] __attribute__((aligned(8)));
    got[0] = 0;
    struct pollfd p = {.fd = in, .events = POLLIN};
    while (poll(&p, 1, 150) == 1) {
        int available = 0; ioctl(in, FIONREAD, &available);
        ssize_t n = read(in, buf, sizeof buf);
        if (n <= 0) break;
        if (available != n) strcat(got, "(wrong FIONREAD) ");
        for (char *at = buf; at < buf + n; ) {
            struct inotify_event *e = (void *) at;
            for (unsigned i = 0; i < sizeof bits / sizeof *bits; i++)
                if (e->mask & bits[i].bit) { if (bits[i].name[0] == '+' && *got) got[strlen(got) - 1] = 0; strcat(got, bits[i].name); strcat(got, " "); }
            if (e->mask & IN_MOVED_FROM) cookies[0] = e->cookie;
            if (e->mask & IN_MOVED_TO) cookies[1] = e->cookie;
            if (e->len) { got[strlen(got) - 1] = ':'; strcat(got, e->name); strcat(got, " "); }
            if (strlen(got) > sizeof got - 600) return got;
            at += sizeof *e + e->len;
        }
    }
    return got;
}
static void expect(const char *what, const char *want) {
    const char *have = drain();
    size_t n = strlen(have); if (n && have[n - 1] == ' ') got[n - 1] = 0;
    int ok = !strcmp(have, want);
    printf("%s %s%s%s%s%s\n", ok ? "ok" : "FAIL", what, ok ? "" : ": got \"", ok ? "" : have, ok ? "" : "\" want \"", ok ? "" : want);
    failures += !ok;
}
static void check(const char *what, int ok) { printf("%s %s\n", ok ? "ok" : "FAIL", what); failures += !ok; }
static void append(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0 || write(fd, text, strlen(text)) < 0) perror(path);
    close(fd);
}
static void *late(void *path) { usleep(300000); append(path, "x"); return NULL; }

int main(void) {
    setbuf(stdout, NULL); alarm(60);
    if (!mkdtemp(dir) || chdir(dir)) return 1;
    in = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    char buf[4096];
    check("empty queue is EAGAIN", read(in, buf, sizeof buf) == -1 && errno == EAGAIN);

    // One file, what tail -f does.
    append("log", "1\n"); mkdir("sub", 0755);
    int wd = inotify_add_watch(in, "log", IN_MODIFY | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF);
    check("first watch is 1", wd == 1);
    append("log", "2\n"); expect("append", "MODIFY");
    append("log", "3\n"); append("log", "4\n"); expect("equal events join", "MODIFY");
    if (truncate("log", 0)) return 1; expect("truncate", "MODIFY");
    chmod("log", 0600); expect("chmod", "ATTRIB");
    int fd = open("log", O_WRONLY); if (ftruncate(fd, 5) || pwrite(fd, "a", 1, 0) != 1) return 1;
    close(fd); expect("ftruncate and pwrite", "MODIFY");
    check("same path, same watch", inotify_add_watch(in, "sub/../log", IN_MODIFY | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF) == wd);
    rename("log", "log.1"); expect("rename of the watched file", "MOVE_SELF");
    append("log.1", "5\n"); expect("the watch follows the file", "MODIFY");
    fd = open("log.1", O_RDONLY);
    unlink("log.1"); expect("deleted while open", "ATTRIB");
    close(fd); expect("and closed", "DELETE_SELF IGNORED");
    check("its watch is gone", inotify_rm_watch(in, wd) == -1 && errno == EINVAL);

    // A directory, what editors and development servers do.
    wd = inotify_add_watch(in, ".", IN_ALL_EVENTS & ~(IN_ACCESS | IN_OPEN | IN_CLOSE_NOWRITE));
    check("a new number", wd == 2);
    append("a", "x"); expect("new file", "CREATE:a MODIFY:a CLOSE_WRITE:a");
    append("a", "y"); expect("change", "MODIFY:a CLOSE_WRITE:a");
    mkdir("d", 0755); expect("mkdir", "CREATE+DIR:d");
    append("d/deep", "x"); expect("not recursive", "");
    if (symlink("a", "s")) return 1; expect("symlink", "CREATE:s");
    if (link("a", "h")) return 1; expect("hard link", "CREATE:h");
    unlink("h"); expect("remove one link", "DELETE:h");
    rename("a", "b"); expect("rename", "MOVED_FROM:a MOVED_TO:b"); check("same cookie", cookies[0] == cookies[1] && cookies[0]);
    append("t", "new"); drain(); rename("t", "b"); expect("replace, as editors save", "MOVED_FROM:t MOVED_TO:b");
    rename("b", "d/b"); expect("moved out", "MOVED_FROM:b"); rename("d/b", "b"); expect("moved in", "MOVED_TO:b");
    chmod("b", 0600); expect("chmod of an entry", "ATTRIB:b");
    unlink("s"); unlink("d/deep"); rmdir("d"); expect("remove", "DELETE:s DELETE+DIR:d");
    fd = open("b", O_WRONLY | O_TRUNC); close(fd); expect("open with O_TRUNC", "MODIFY:b CLOSE_WRITE:b");
    fd = open("b", O_RDWR); rename("b", "c"); drain(); if (write(fd, "z", 1) != 1) return 1; close(fd); expect("written under the new name", "MODIFY:c CLOSE_WRITE:c");
    fd = open("c", O_WRONLY); if (dup2(fd, 50) != 50) return 1; close(fd); expect("a duplicate is still open", ""); close(50); expect("last close", "CLOSE_WRITE:c");

    check("remove the watch", inotify_rm_watch(in, wd) == 0); expect("removed", "IGNORED");
    append("c", "x"); expect("silent afterwards", "");

    inotify_add_watch(in, "c", IN_MODIFY | IN_ONESHOT);
    append("c", "1"); append("c", "2"); expect("one shot", "MODIFY IGNORED");
    wd = inotify_add_watch(in, "c", IN_MODIFY);
    check("IN_MASK_CREATE", inotify_add_watch(in, "c", IN_MODIFY | IN_MASK_CREATE) == -1 && errno == EEXIST);
    check("IN_MASK_ADD", inotify_add_watch(in, "c", IN_ATTRIB | IN_MASK_ADD) == wd);
    chmod("c", 0644); append("c", "x"); expect("both masks", "ATTRIB MODIFY"); inotify_rm_watch(in, wd); drain();
    wd = inotify_add_watch(in, "c", IN_OPEN | IN_ACCESS | IN_CLOSE);
    fd = open("c", O_RDONLY); if (read(fd, buf, 1) != 1) return 1; close(fd); expect("reading", "OPEN ACCESS CLOSE_NOWRITE"); inotify_rm_watch(in, wd); drain();
    wd = inotify_add_watch(in, "sub", IN_DELETE_SELF | IN_CREATE); rmdir("sub"); expect("directory removed", "DELETE_SELF IGNORED");

    check("missing file", inotify_add_watch(in, "nope", IN_MODIFY) == -1 && errno == ENOENT);
    check("no events asked for", inotify_add_watch(in, "c", 0) == -1 && errno == EINVAL);
    check("IN_ONLYDIR", inotify_add_watch(in, "c", IN_MODIFY | IN_ONLYDIR) == -1 && errno == ENOTDIR);
    check("not an inotify descriptor", inotify_add_watch(0, "c", IN_MODIFY) == -1 && errno == EINVAL);
    wd = inotify_add_watch(in, ".", IN_CREATE); append("name", "x");
    check("buffer too small", (poll(&(struct pollfd) {in, POLLIN, 0}, 1, 1000), read(in, buf, 16)) == -1 && errno == EINVAL); expect("nothing lost", "CREATE:name");

    // Waiting: epoll, a blocking read, and another process.
    int ep = epoll_create1(0); struct epoll_event ev = {.events = EPOLLIN | EPOLLET};
    epoll_ctl(ep, EPOLL_CTL_ADD, in, &ev);
    if (fork() == 0) { usleep(200000); append("child", "x"); _exit(0); }
    check("epoll wakes", epoll_wait(ep, &ev, 1, 5000) == 1); wait(NULL); expect("from another process", "CREATE:child");
    int blocking = inotify_init(); inotify_add_watch(blocking, "c", IN_MODIFY);
    pthread_t thread; pthread_create(&thread, NULL, late, "c");
    check("a blocking read wakes", read(blocking, buf, sizeof buf) == sizeof(struct inotify_event)); pthread_join(thread, NULL); close(blocking);
    append("c", "after close");

    // More events than the queue holds.
    inotify_rm_watch(in, wd); drain();
    inotify_add_watch(in, "c", IN_ATTRIB | IN_MODIFY); fd = open("c", O_WRONLY);
    for (int i = 0; i < 9000; i++) { fchmod(fd, 0600); if (write(fd, "x", 1) != 1) return 1; }
    close(fd);
    unsigned count = 0, overflow = 0; ssize_t n; static char big[1 << 16];
    while ((n = read(in, big, sizeof big)) > 0) for (char *at = big; at < big + n; at += sizeof(struct inotify_event)) { count++; overflow += !!(((struct inotify_event *) at)->mask & IN_Q_OVERFLOW); }
    check("overflow is reported once", overflow == 1 && count >= 16384 && count < 18000);

    if (chdir("/")) return 1; char command[64]; snprintf(command, sizeof command, "rm -rf %s", dir); if (system(command)) return 1;
    printf(failures ? "%d FAILED\n" : "PASS\n", failures); return !!failures;
}
