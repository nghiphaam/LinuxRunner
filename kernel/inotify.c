// inotify(7): programs that wait for file changes instead of looking again and
// again. `tail -f` depends on it (Ubuntu 26.04's and GNU's: they get a watch and
// then only wait), as do editors, development servers and desktops.
#include <stdlib.h>
#include <string.h>
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "fs/inode.h"
#include "fs/inotify.h"
#include "fs/path.h"
#include "fs/poll.h"

#define IN_CLOEXEC_ O_CLOEXEC_
#define IN_NONBLOCK_ O_NONBLOCK_
#define IN_ONLYDIR_ 0x01000000
#define IN_DONT_FOLLOW_ 0x02000000
#define IN_EXCL_UNLINK_ 0x04000000
#define IN_MASK_CREATE_ 0x10000000
#define IN_MASK_ADD_ 0x20000000
#define IN_ONESHOT_ 0x80000000
#define MAX_QUEUED_EVENTS 16384 // Linux's default fs.inotify.max_queued_events

static const struct fd_ops inotify_ops;

struct inotify_event_ {
    sdword_t wd;
    dword_t mask;
    dword_t cookie;
    dword_t len;
};
struct event {
    struct list queue;
    struct inotify_event_ head;
    char name[]; // head.len bytes, zero padded
};
struct inotify {
    struct list events; // locked by fd->lock, with the two counters
    unsigned count;
    size_t bytes;
    struct list watches; // watches_lock
    int last_wd;
};
// A watch names its object by filesystem and inode number and does not keep it
// open: a deleted file has to go away although it is watched.
struct watch {
    struct list chain; // by inode
    struct list owned;
    struct fd *owner;  // alive: closing it removes its watches first
    struct mount *mount;
    ino_t inode;
    int wd;
    uint32_t mask;
    bool directory;
    bool unlinked; // no name left; ends when the last description is closed
};

// Taken after inodes_lock and before an inotify fd's own locks. No filesystem
// call is made while it is held.
static lock_t watches_lock = LOCK_INITIALIZER;
#define WATCH_BUCKETS 256
static struct list buckets[WATCH_BUCKETS];
atomic_uint inotify_watch_count;
static atomic_uint directory_watches;
static atomic_uint names_changed; // a remembered parent directory may be wrong now
static atomic_uint next_cookie;

static struct list *bucket(ino_t inode) {
    struct list *list = &buckets[inode % WATCH_BUCKETS];
    if (list_null(list)) list_init(list);
    return list;
}

// ---- Events ----------------------------------------------------------------

static void push_event(struct fd *fd, int wd, uint32_t mask, uint32_t cookie, const char *name) {
    struct inotify *in = fd->data;
    size_t len = name ? (strlen(name) + 1 + sizeof(struct inotify_event_) - 1) / sizeof(struct inotify_event_) * sizeof(struct inotify_event_) : 0;
    lock(&fd->lock);
    if (in->count >= MAX_QUEUED_EVENTS) {
        // One overflow event at the end says that some are missing.
        struct event *last = list_entry(in->events.prev, struct event, queue);
        if (last->head.mask == IN_Q_OVERFLOW_) goto out;
        wd = -1; mask = IN_Q_OVERFLOW_; cookie = 0; len = 0;
    } else if (!list_empty(&in->events)) {
        struct event *last = list_entry(in->events.prev, struct event, queue);
        if (last->head.wd == wd && last->head.mask == mask && last->head.cookie == cookie && last->head.len == len &&
                (len == 0 || strcmp(last->name, name) == 0))
            goto out; // the same thing again and nobody has read the first
    }
    struct event *event = calloc(1, sizeof(*event) + len);
    if (event == NULL) goto out;
    event->head = (struct inotify_event_) {.wd = wd, .mask = mask, .cookie = cookie, .len = len};
    if (len) strcpy(event->name, name);
    list_add_tail(&in->events, &event->queue);
    in->count++;
    in->bytes += sizeof(event->head) + len;
    notify(&fd->cond);
    unlock(&fd->lock);
    poll_wakeup(fd, POLL_READ);
    return;
out:
    unlock(&fd->lock);
}

static void watch_free(struct watch *watch) {
    list_remove(&watch->chain);
    list_remove(&watch->owned);
    if (watch->directory) atomic_fetch_sub(&directory_watches, 1);
    atomic_fetch_sub(&inotify_watch_count, 1);
    free(watch);
}
static void watch_end(struct watch *watch) {
    push_event(watch->owner, watch->wd, IN_IGNORED_, 0, NULL);
    watch_free(watch);
}

static void deliver(struct mount *mount, ino_t inode, uint32_t mask, uint32_t cookie, const char *name) {
    struct watch *watch, *next;
    list_for_each_entry_safe(bucket(inode), watch, next, chain) {
        if (watch->inode != inode || watch->mount != mount || !(watch->mask & mask & IN_ALL_EVENTS_)) continue;
        push_event(watch->owner, watch->wd, mask, cookie, name);
        if (watch->mask & IN_ONESHOT_) watch_end(watch);
    }
}

static void deliver_gone(struct mount *mount, ino_t inode) {
    struct watch *watch, *next;
    list_for_each_entry_safe(bucket(inode), watch, next, chain) {
        if (watch->inode != inode || watch->mount != mount) continue;
        if (watch->mask & IN_DELETE_SELF_) push_event(watch->owner, watch->wd, IN_DELETE_SELF_, 0, NULL);
        watch_end(watch);
    }
}

// ---- What the filesystem reports ---------------------------------------------

// Splits a path inside a mount; the root itself has no entry anywhere.
static bool split_path(const char *path, char *parent, const char **name) {
    const char *slash = strrchr(path, '/');
    if (slash == NULL || slash[1] == '\0') return false;
    *name = slash + 1;
    memcpy(parent, path, slash - path);
    parent[slash - path] = '\0';
    return true;
}
static bool parent_inode(struct mount *mount, const char *parent, ino_t *inode) {
    struct statbuf stat;
    if (mount->fs->stat == NULL || mount->fs->stat(mount, parent, &stat) < 0) return false;
    *inode = stat.inode;
    return true;
}

void inotify_target(struct mount *mount, const char *path, struct inotify_target *target) {
    struct statbuf stat;
    *target = (struct inotify_target) {0};
    if (!inotify_active() || mount->fs->stat == NULL || mount->fs->stat(mount, path, &stat) < 0) return;
    *target = (struct inotify_target) {true, stat.inode, stat.mode, stat.nlink};
}

void inotify_path_event(struct mount *mount, const char *path, const struct inotify_target *target,
        uint32_t entry_mask, uint32_t inode_mask) {
    if (!inotify_active() || !target->valid) return;
    char parent[MAX_PATH];
    const char *name;
    ino_t directory;
    bool entry = entry_mask && atomic_load(&directory_watches) && split_path(path, parent, &name) &&
        parent_inode(mount, parent, &directory);
    uint32_t type = S_ISDIR(target->mode) ? IN_ISDIR_ : 0;
    lock(&watches_lock);
    if (entry) deliver(mount, directory, entry_mask | type, 0, name);
    if (inode_mask) deliver(mount, target->inode, inode_mask | type, 0, NULL);
    unlock(&watches_lock);
}

void inotify_unlinked(struct mount *mount, const char *path, const struct inotify_target *target) {
    atomic_fetch_add(&names_changed, 1);
    if (!inotify_active() || !target->valid) return;
    bool last = S_ISDIR(target->mode) || target->nlink <= 1;
    if (!last) {
        inotify_path_event(mount, path, target, 0, IN_ATTRIB_);
    } else {
        // Open elsewhere: it lives on without a name until that is closed.
        lock(&inodes_lock);
        bool open = inode_is_open(mount, target->inode);
        lock(&watches_lock);
        if (open) {
            deliver(mount, target->inode, IN_ATTRIB_, 0, NULL);
            struct watch *watch;
            list_for_each_entry(bucket(target->inode), watch, chain)
                if (watch->inode == target->inode && watch->mount == mount) watch->unlinked = true;
        } else {
            deliver(mount, target->inode, IN_ATTRIB_, 0, NULL);
            deliver_gone(mount, target->inode);
        }
        unlock(&watches_lock);
        unlock(&inodes_lock);
    }
    inotify_path_event(mount, path, target, IN_DELETE_, 0);
}

void inotify_renamed(struct mount *mount, const char *from, const char *to,
        const struct inotify_target *moved, const struct inotify_target *replaced) {
    atomic_fetch_add(&names_changed, 1);
    if (!inotify_active() || !moved->valid) return;
    char from_parent[MAX_PATH], to_parent[MAX_PATH];
    const char *from_name, *to_name;
    ino_t from_inode = 0, to_inode = 0;
    bool out = split_path(from, from_parent, &from_name) && parent_inode(mount, from_parent, &from_inode);
    bool in = split_path(to, to_parent, &to_name) && parent_inode(mount, to_parent, &to_inode);
    uint32_t type = S_ISDIR(moved->mode) ? IN_ISDIR_ : 0;
    uint32_t cookie = atomic_fetch_add(&next_cookie, 1) + 1;
    lock(&watches_lock);
    if (out) deliver(mount, from_inode, IN_MOVED_FROM_ | type, cookie, from_name);
    if (in) deliver(mount, to_inode, IN_MOVED_TO_ | type, cookie, to_name);
    deliver(mount, moved->inode, IN_MOVE_SELF_ | type, 0, NULL);
    unlock(&watches_lock);
    if (replaced->valid && replaced->inode != moved->inode) {
        // The object that had the new name lost it. Its directory saw the move.
        struct inotify_target gone = *replaced;
        inotify_unlinked(mount, "", &gone);
    }
}

void inotify_inode_released(struct mount *mount, ino_t inode) {
    if (!inotify_active()) return;
    lock(&watches_lock);
    struct watch *watch;
    bool gone = false;
    list_for_each_entry(bucket(inode), watch, chain)
        if (watch->inode == inode && watch->mount == mount && watch->unlinked) gone = true;
    if (gone) deliver_gone(mount, inode);
    unlock(&watches_lock);
}

// The directory and name an open file was found under, looked up once and again
// only after something was renamed or removed.
struct inotify_parent {
    unsigned names_changed;
    bool known;
    ino_t inode;
    char name[MAX_NAME + 1];
};
static bool fd_parent(struct fd *fd, struct inotify_parent *parent) {
    unsigned now = atomic_load(&names_changed);
    lock(&watches_lock);
    bool cached = fd->inotify_parent && fd->inotify_parent->names_changed == now;
    if (cached) *parent = *fd->inotify_parent;
    unlock(&watches_lock);
    if (cached) return parent->known;

    char path[MAX_PATH], directory[MAX_PATH];
    const char *name;
    *parent = (struct inotify_parent) {.names_changed = now};
    if (fd->mount->fs->getpath && fd->mount->fs->getpath(fd, path) >= 0 && split_path(path, directory, &name) &&
            strlen(name) <= MAX_NAME && parent_inode(fd->mount, directory, &parent->inode)) {
        strcpy(parent->name, name);
        // The name must still lead to this file: a deleted one has none.
        struct statbuf stat;
        parent->known = fd->mount->fs->stat(fd->mount, path, &stat) >= 0 && stat.inode == fd->inode->number;
    }
    struct inotify_parent *copy = malloc(sizeof(*copy));
    if (copy) {
        *copy = *parent;
        lock(&watches_lock);
        struct inotify_parent *old = fd->inotify_parent;
        fd->inotify_parent = copy;
        unlock(&watches_lock);
        free(old);
    }
    return parent->known;
}

void inotify_fd_event(struct fd *fd, uint32_t mask) {
    if (fd->inode == NULL || fd->mount == NULL || fd_is_path_only(fd)) return;
    struct inotify_parent parent;
    bool entry = atomic_load(&directory_watches) && fd->mount->fs != &procfs && fd->mount->fs != &sysfs && fd_parent(fd, &parent);
    if (S_ISDIR(fd->type)) mask |= IN_ISDIR_;
    lock(&watches_lock);
    if (entry) deliver(fd->mount, parent.inode, mask, 0, parent.name);
    deliver(fd->mount, fd->inode->number, mask, 0, NULL);
    unlock(&watches_lock);
}

void inotify_fd_closing(struct fd *fd) {
    if (inotify_active() && fd->inode && !fd_is_path_only(fd)) {
        bool writable = (fd->flags & O_ACCMODE_) != O_RDONLY_;
        inotify_fd_event(fd, writable ? IN_CLOSE_WRITE_ : IN_CLOSE_NOWRITE_);
    }
    free(fd->inotify_parent);
    fd->inotify_parent = NULL;
}

// ---- System calls --------------------------------------------------------------

fd_t sys_inotify_init1(int_t flags) {
    STRACE("inotify_init1(%#x)", flags);
    if (flags & ~(IN_CLOEXEC_|IN_NONBLOCK_))
        return _EINVAL;
    struct inotify *in = calloc(1, sizeof(*in));
    if (in == NULL)
        return _ENOMEM;
    struct fd *fd = adhoc_fd_create(&inotify_ops);
    if (fd == NULL) {
        free(in);
        return _ENOMEM;
    }
    list_init(&in->events);
    list_init(&in->watches);
    fd->data = in;
    return f_install(fd, flags);
}

fd_t sys_inotify_init(void) {
    return sys_inotify_init1(0);
}

int_t sys_inotify_add_watch(fd_t inotify_f, addr_t path_addr, uint_t mask) {
    char path[MAX_PATH];
    if (user_read_string(path_addr, path, sizeof(path)))
        return _EFAULT;
    STRACE("inotify_add_watch(%d, \"%s\", %#x)", inotify_f, path, mask);
    if (!(mask & IN_ALL_EVENTS_) || ((mask & IN_MASK_ADD_) && (mask & IN_MASK_CREATE_)))
        return _EINVAL;
    struct fd *fd = f_get_retain(inotify_f);
    if (fd == NULL)
        return _EBADF;
    struct fd *target = NULL;
    int_t result = _EINVAL;
    if (fd->ops != &inotify_ops)
        goto out;
    result = generic_accessat(AT_PWD, path, 0);
    if (result == 0 && !superuser() && !(mask & IN_DONT_FOLLOW_))
        result = generic_accessat(AT_PWD, path, AC_R);
    if (result < 0 && !(mask & IN_DONT_FOLLOW_))
        goto out;
    target = generic_open(path, O_PATH_ | (mask & IN_DONT_FOLLOW_ ? O_NOFOLLOW_ : 0) | (mask & IN_ONLYDIR_ ? O_DIRECTORY_ : 0), 0);
    if (IS_ERR(target)) {
        result = PTR_ERR(target);
        target = NULL;
        goto out;
    }
    result = _EINVAL;
    if (target->inode == NULL || target->mount == NULL)
        goto out;

    struct inotify *in = fd->data;
    lock(&watches_lock);
    struct watch *watch;
    list_for_each_entry(&in->watches, watch, owned) {
        if (watch->inode != target->inode->number || watch->mount != target->mount || watch->unlinked) continue;
        if (mask & IN_MASK_CREATE_) {
            result = _EEXIST;
        } else {
            if (mask & IN_MASK_ADD_) watch->mask |= mask;
            else watch->mask = mask;
            result = watch->wd;
        }
        goto unlock;
    }
    result = _ENOMEM;
    watch = malloc(sizeof(*watch));
    if (watch == NULL)
        goto unlock;
    *watch = (struct watch) {.owner = fd, .mount = target->mount, .inode = target->inode->number,
        .wd = ++in->last_wd, .mask = mask, .directory = S_ISDIR(target->type)};
    list_add_tail(bucket(watch->inode), &watch->chain);
    list_add_tail(&in->watches, &watch->owned);
    if (watch->directory) atomic_fetch_add(&directory_watches, 1);
    atomic_fetch_add(&inotify_watch_count, 1);
    result = watch->wd;
unlock:
    unlock(&watches_lock);
out:
    if (target) fd_close(target);
    fd_close(fd);
    return result;
}

int_t sys_inotify_rm_watch(fd_t inotify_f, int_t wd) {
    STRACE("inotify_rm_watch(%d, %d)", inotify_f, wd);
    struct fd *fd = f_get_retain(inotify_f);
    if (fd == NULL)
        return _EBADF;
    int_t result = _EINVAL;
    if (fd->ops == &inotify_ops) {
        struct inotify *in = fd->data;
        lock(&watches_lock);
        struct watch *watch;
        list_for_each_entry(&in->watches, watch, owned) {
            if (watch->wd != wd) continue;
            watch_end(watch);
            result = 0;
            break;
        }
        unlock(&watches_lock);
    }
    fd_close(fd);
    return result;
}

static ssize_t inotify_read(struct fd *fd, void *buf, size_t bufsize) {
    struct inotify *in = fd->data;
    lock(&fd->lock);
    while (list_empty(&in->events)) {
        if (fd->flags & O_NONBLOCK_) {
            unlock(&fd->lock);
            return _EAGAIN;
        }
        if (wait_for(&fd->cond, &fd->lock, NULL)) {
            unlock(&fd->lock);
            return _EINTR;
        }
    }
    size_t used = 0;
    while (!list_empty(&in->events)) {
        struct event *event = list_first_entry(&in->events, struct event, queue);
        size_t size = sizeof(event->head) + event->head.len;
        if (size > bufsize - used) break;
        memcpy((char *) buf + used, &event->head, size);
        used += size;
        list_remove(&event->queue);
        in->count--;
        in->bytes -= size;
        free(event);
    }
    unlock(&fd->lock);
    return used ? (ssize_t) used : _EINVAL; // not even the first event fits
}

static int inotify_poll(struct fd *fd) {
    struct inotify *in = fd->data;
    lock(&fd->lock);
    int types = list_empty(&in->events) ? 0 : POLL_READ;
    unlock(&fd->lock);
    return types;
}

static int inotify_close(struct fd *fd) {
    struct inotify *in = fd->data;
    struct watch *watch, *next_watch;
    lock(&watches_lock);
    list_for_each_entry_safe(&in->watches, watch, next_watch, owned)
        watch_free(watch);
    unlock(&watches_lock);
    struct event *event, *next_event;
    list_for_each_entry_safe(&in->events, event, next_event, queue)
        free(event);
    free(in);
    return 0;
}

static ssize_t inotify_ioctl_size(int cmd) {
    return cmd == FIONREAD_ ? (ssize_t) sizeof(dword_t) : -1;
}
static int inotify_ioctl(struct fd *fd, int UNUSED(cmd), void *arg) {
    struct inotify *in = fd->data;
    lock(&fd->lock);
    *(dword_t *) arg = in->bytes;
    unlock(&fd->lock);
    return 0;
}

static const struct fd_ops inotify_ops = {
    .read = inotify_read,
    .poll = inotify_poll,
    .poll_announces = true,
    .close = inotify_close,
    .ioctl_size = inotify_ioctl_size,
    .ioctl = inotify_ioctl,
};
