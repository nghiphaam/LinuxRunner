#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/clonefile.h>
#include <sys/param.h>
#else
#include <linux/fs.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#endif
#include "kernel/fs.h"
#include "fs/fake-db.h"
#include "fs/fake-snapshot.h"

struct copy {
    const char *skip;
    bool (*progress)(void *, uint64_t);
    void *arg;
    uint64_t entries;
    int src, dst;       // the two data directories
    bool again;         // second pass: only what differs
};

#ifdef __APPLE__
#define MTIME(st) ((st).st_mtimespec)
#else
#define MTIME(st) ((st).st_mtim)
#endif
static bool same_time(const struct stat *a, const struct stat *b) {
    return MTIME(*a).tv_sec == MTIME(*b).tv_sec && MTIME(*a).tv_nsec == MTIME(*b).tv_nsec;
}

static int remove_entry(int dir, const char *name) {
    if (unlinkat(dir, name, 0) == 0 || errno == ENOENT) return 0;
    int fd = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -errno;
    DIR *d = fdopendir(fd);
    if (!d) { int e = errno; close(fd); return -e; }
    int err = 0;
    for (struct dirent *e; !err && (e = readdir(d));)
        if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..")) err = remove_entry(dirfd(d), e->d_name);
    closedir(d);
    if (!err && unlinkat(dir, name, AT_REMOVEDIR) != 0) err = -errno;
    return err;
}

// One regular file or symbolic link; the destination does not exist.
static int copy_file(int src, int dst, const char *name, const struct stat *st) {
#ifdef __APPLE__
    (void) st;
    return clonefileat(src, name, dst, name, CLONE_NOFOLLOW) == 0 ? 0 : -errno;
#else
    if (S_ISLNK(st->st_mode)) {
        char target[4097];
        ssize_t n = readlinkat(src, name, target, sizeof(target) - 1);
        if (n < 0) return -errno;
        target[n] = 0;
        return symlinkat(target, dst, name) == 0 ? 0 : -errno;
    }
    int in = openat(src, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (in < 0) return -errno;
    int out = openat(dst, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, st->st_mode & 0777);
    if (out < 0) { int e = errno; close(in); return -e; }
    int err = 0;
    if (ioctl(out, FICLONE, in) != 0) {
        static _Thread_local char buf[1 << 16];
        for (ssize_t n; !err && (n = read(in, buf, sizeof buf)) != 0;) {
            if (n < 0) err = -errno;
            else if (write(out, buf, (size_t) n) != n) err = errno ? -errno : -ENOSPC;
        }
    }
    struct timespec t[2] = {st->st_atim, st->st_mtim};
    if (!err && futimens(out, t) != 0) err = -errno;
    close(in); close(out);
    return err;
#endif
}

static int make_fifo(int dst, const char *name, mode_t mode) {
#ifdef __APPLE__
    char path[MAXPATHLEN + 256];   // mkfifoat() needs iOS 16
    if (fcntl(dst, F_GETPATH, path) != 0) return -errno;
    size_t n = strlen(path);
    if ((size_t) snprintf(path + n, sizeof path - n, "/%s", name) >= sizeof path - n) return -ENAMETOOLONG;
    return mkfifo(path, mode) == 0 ? 0 : -errno;
#else
    return mkfifoat(dst, name, mode) == 0 ? 0 : -errno;
#endif
}

static int copy_dir(struct copy *c, int src, int dst, const char *path) {
    struct stat dir, had;
    if (fstat(src, &dir) != 0 || fstat(dst, &had) != 0) return -errno;
    int fd = openat(src, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);   // own position for readdir
    DIR *d = fd < 0 ? NULL : fdopendir(fd);
    if (!d) { int e = errno; if (fd >= 0) close(fd); return -e; }
    bool leave_files = c->skip && strcmp(path, c->skip) == 0;
    int err = 0;
    for (struct dirent *e; !err;) {
        errno = 0;
        if (!(e = readdir(d))) { err = -errno; break; }
        const char *name = e->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        if (++c->entries % 512 == 0 && c->progress && !c->progress(c->arg, c->entries)) { err = -ECANCELED; break; }
        struct stat s, t;
        if (fstatat(src, name, &s, AT_SYMLINK_NOFOLLOW) != 0) { if (errno != ENOENT) err = -errno; continue; }
        bool have = fstatat(dst, name, &t, AT_SYMLINK_NOFOLLOW) == 0;
        if (have && (s.st_mode & S_IFMT) != (t.st_mode & S_IFMT)) { if ((err = remove_entry(dst, name))) break; have = false; }
        if (S_ISDIR(s.st_mode)) {
            // Searchable and writable while it is being filled; Linux
            // permissions live in the database, not here.
            if (!have && mkdirat(dst, name, (s.st_mode & 0777) | 0700) != 0) { err = -errno; break; }
            int a = openat(src, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (a < 0) { if (errno != ENOENT) err = -errno; continue; }
            int b = openat(dst, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (b < 0) { err = -errno; close(a); break; }
            char *sub = NULL;
            if (c->skip) {   // only while still above the skipped directory
                size_t n = strlen(path) + strlen(name) + 2;
                if ((sub = malloc(n))) snprintf(sub, n, "%s%s%s", path, *path ? "/" : "", name);
            }
            err = copy_dir(c, a, b, sub ? sub : "/");
            free(sub); close(a); close(b);
        } else if (S_ISREG(s.st_mode) || S_ISLNK(s.st_mode)) {
            if (leave_files) { if (have) err = remove_entry(dst, name); continue; }
            if (have && s.st_size == t.st_size && same_time(&s, &t)) continue;
            if (have && (err = remove_entry(dst, name))) break;
            err = copy_file(src, dst, name, &s);
            if (err == -ENOENT) err = 0;   // deleted meanwhile
        } else if (S_ISFIFO(s.st_mode)) {
            if (!have) err = make_fifo(dst, name, s.st_mode & 0777);
        }   // a socket's file means nothing once its program has ended
    }
    closedir(d);
    // Names that are gone: only where the directory changed since it was copied.
    if (!err && c->again && !same_time(&dir, &had)) {
        fd = openat(dst, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        d = fd < 0 ? NULL : fdopendir(fd);
        if (!d) { err = -errno; if (fd >= 0) close(fd); return err; }
        for (struct dirent *e; !err && (e = readdir(d));) {
            struct stat s;
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            if (fstatat(src, e->d_name, &s, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT) err = remove_entry(dst, e->d_name);
        }
        closedir(d);
    }
    // As it was when this pass began, so a later change shows.
    struct timespec t[2] = {MTIME(dir), MTIME(dir)};
    if (!err && futimens(dst, t) != 0) err = -errno;
    return err;
}

static int second_pass(void *arg) {
    struct copy *c = arg;
    c->again = true;
    c->progress = NULL;   // path operations are waiting: finish
    return copy_dir(c, c->src, c->dst, "");
}

static int snapshot(struct mount *mount, const char *dst, const char *skip, bool (*progress)(void *, uint64_t), void *arg) {
    char path[4096];
    if ((size_t) snprintf(path, sizeof path, "%s/data", dst) >= sizeof path) return -ENAMETOOLONG;
    if (mkdir(path, 0755) != 0) return -errno;
    struct copy c = {.skip = skip, .progress = progress, .arg = arg, .src = mount->root_fd};
    c.dst = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (c.dst < 0) return -errno;
    int err = copy_dir(&c, c.src, c.dst, "");
    if (!err && progress && !progress(arg, c.entries)) err = -ECANCELED;
    snprintf(path, sizeof path, "%s/meta.db", dst);
    if (!err) err = fakefs_db_snapshot(&mount->fakefs, path, second_pass, &c);
    if (!err) {
        // The database names files by inode, and the copies have new ones.
        // Rebuild that now: at the next start it would hold up the launch.
        struct fakefs_db *copy = calloc(1, sizeof(*copy));
        if (!copy) err = -ENOMEM;
        else if (fake_db_init(copy, path, c.dst) < 0) err = -EIO;
        else if (fake_db_deinit(copy) != 0) err = -EIO;
        free(copy);
    }
    close(c.dst);
    if (!err) {
        // On stable storage before anyone relies on it.
        sync();
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return -errno;
#ifdef __APPLE__
        if (fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0) err = -errno;
#else
        if (fsync(fd) != 0) err = -errno;
#endif
        close(fd);
    }
    return err;
}

int fakefs_snapshot(const char *dst, const char *skip, bool (*progress)(void *, uint64_t), void *arg) {
    lock(&mounts_lock);
    bool running = !list_empty(&mounts);
    unlock(&mounts_lock);
    if (!running) return -ENODEV;
    char root[] = "";
    struct mount *mount = mount_find(root);
    if (!mount) return -ENODEV;
    int err = mount->fs == &fakefs ? snapshot(mount, dst, skip, progress, arg) : -ENOTSUP;
    mount_release(mount);
    return err;
}

int fakefs_exchange(const char *a, const char *b) {
#ifdef __APPLE__
    return renamex_np(a, b, RENAME_SWAP) == 0 ? 0 : -errno;
#else
    return syscall(SYS_renameat2, AT_FDCWD, a, AT_FDCWD, b, 2 /* RENAME_EXCHANGE */) == 0 ? 0 : -errno;
#endif
}
