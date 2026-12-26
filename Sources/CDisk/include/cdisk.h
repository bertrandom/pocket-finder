#pragma once
#include <stdint.h>

/// Opens `path` read/write (or read-only) with an exclusive lock, through /usr/libexec/authopen, which shows the
/// system authorization prompt. Returns a file descriptor, or -errno
/// (-ECANCELED if authopen exited without handing one over).
int cdisk_authopen(const char *path, int readOnly);

/// Size in bytes of a disk device or regular file, or -errno.
int64_t cdisk_size(int fd);

/// Logical block size (512 for regular files), or -errno.
int cdisk_block_size(int fd);

/// Flushes the drive's write cache. Returns 0 or -errno.
int cdisk_sync(int fd);
