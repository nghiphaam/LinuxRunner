#ifndef FS_FAKE_SNAPSHOT_H
#define FS_FAKE_SNAPSHOT_H
#include <stdbool.h>
#include <stdint.h>

// Copies the running root filesystem (data directory and its database) into
// the existing, empty directory `dst`, as a second environment. Files are
// cloned where the volume can (APFS), so the copy takes no space of its own
// until one side changes. The first pass runs beside Linux; a second one picks
// up what changed meanwhile while path operations wait (a second or two), so
// files and database agree, like after a power cut at that moment.
// `skip` names a directory whose regular files are left out ("var/cache/apt/
// archives"), or NULL. `progress` (may be NULL) returns false to cancel.
// Returns 0 or a negative host errno. A failed copy is left for the caller.
int fakefs_snapshot(const char *dst, const char *skip, bool (*progress)(void *arg, uint64_t entries), void *arg);

// Exchanges two directories on one volume in a single step: whatever
// interrupts it, each name has a complete directory. Returns 0 or -errno.
int fakefs_exchange(const char *a, const char *b);
#endif
