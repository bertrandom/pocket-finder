#include "cdisk.h"
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static int receive_fd(int sock) {
    char byte[64];
    struct iovec iov = {.iov_base = byte, .iov_len = sizeof(byte)};
    union {
        struct cmsghdr align;
        char buf[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr msg = {0};
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.buf;
    msg.msg_controllen = sizeof(control.buf);

    ssize_t n;
    do { n = recvmsg(sock, &msg, 0); } while (n < 0 && errno == EINTR);
    if (n < 0) return -errno;
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    if (!c || c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) return -ECANCELED;
    int fd;
    memcpy(&fd, CMSG_DATA(c), sizeof(fd));
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

int cdisk_authopen(const char *path, int readOnly) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return -errno;
    fcntl(pair[0], F_SETFD, FD_CLOEXEC);
    fcntl(pair[1], F_SETFD, FD_CLOEXEC);

    char flags[16];
    snprintf(flags, sizeof(flags), "%d", (readOnly ? O_RDONLY : O_RDWR) | O_EXLOCK | O_NONBLOCK);
    char *argv[] = {"/usr/libexec/authopen", "-stdoutpipe", "-o", flags, (char *)path, NULL};

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pair[1], STDOUT_FILENO);
    pid_t pid;
    int err = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pair[1]);
    if (err) { close(pair[0]); return -err; }

    int fd = receive_fd(pair[0]);
    close(pair[0]);
    int status;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return fd;
}

int64_t cdisk_size(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -errno;
    if (S_ISREG(st.st_mode)) return st.st_size;
    uint64_t count;
    uint32_t size;
    if (ioctl(fd, DKIOCGETBLOCKCOUNT, &count) != 0) return -errno;
    if (ioctl(fd, DKIOCGETBLOCKSIZE, &size) != 0) return -errno;
    return (int64_t)(count * size);
}

int cdisk_block_size(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -errno;
    if (S_ISREG(st.st_mode)) return 512;
    uint32_t size;
    if (ioctl(fd, DKIOCGETBLOCKSIZE, &size) != 0) return -errno;
    return (int)size;
}

int cdisk_sync(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -errno;
    if (S_ISREG(st.st_mode)) return fsync(fd) == 0 ? 0 : -errno;
    if (ioctl(fd, DKIOCSYNCHRONIZECACHE) == 0) return 0;
    // Some USB bridges don't implement the command; raw writes have already gone out.
    return (errno == ENOTTY || errno == ENOTSUP || errno == EINVAL) ? 0 : -errno;
}
