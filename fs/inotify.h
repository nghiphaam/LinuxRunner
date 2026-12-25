#ifndef FS_INOTIFY_H
#define FS_INOTIFY_H
#include <stdatomic.h>
#include <stdbool.h>
#include <sys/types.h>
#include "misc.h"

struct fd;
struct mount;

#define IN_ACCESS_        0x00000001
#define IN_MODIFY_        0x00000002
#define IN_ATTRIB_        0x00000004
#define IN_CLOSE_WRITE_   0x00000008
#define IN_CLOSE_NOWRITE_ 0x00000010
#define IN_OPEN_          0x00000020
#define IN_MOVED_FROM_    0x00000040
#define IN_MOVED_TO_      0x00000080
#define IN_CREATE_        0x00000100
#define IN_DELETE_        0x00000200
#define IN_DELETE_SELF_   0x00000400
#define IN_MOVE_SELF_     0x00000800
#define IN_ALL_EVENTS_    0x00000fff
#define IN_Q_OVERFLOW_    0x00004000
#define IN_IGNORED_       0x00008000
#define IN_ISDIR_         0x40000000

// File change notification (kernel/inotify.c). The filesystem code reports what
// guest programs do through the calls below. Changes made outside the guest, for
// example to a shared folder by the Files app, are not seen.
//
// Without a watch each report costs one load of this counter.
extern atomic_uint inotify_watch_count;
#define inotify_active() (atomic_load_explicit(&inotify_watch_count, memory_order_relaxed) != 0)

void inotify_fd_event(struct fd *fd, uint32_t mask);
// The object a path names, before a call changes or removes it.
struct inotify_target { bool valid; ino_t inode; mode_t_ mode; unsigned nlink; };
void inotify_target(struct mount *mount, const char *path, struct inotify_target *target);
// Something happened to an entry of a directory. path is inside mount, as the
// filesystem operations take it. inode_mask: events for the object's own watches.
void inotify_path_event(struct mount *mount, const char *path, const struct inotify_target *target,
        uint32_t entry_mask, uint32_t inode_mask);
void inotify_renamed(struct mount *mount, const char *from, const char *to,
        const struct inotify_target *moved, const struct inotify_target *replaced);
// One name of the object was removed.
void inotify_unlinked(struct mount *mount, const char *path, const struct inotify_target *target);
// The last open description of an inode is gone. inodes_lock is held.
void inotify_inode_released(struct mount *mount, ino_t inode);
void inotify_fd_closing(struct fd *fd);

static inline void inotify_note_fd(struct fd *fd, uint32_t mask) {
    if (inotify_active()) inotify_fd_event(fd, mask);
}
#endif
