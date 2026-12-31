// SPDX-License-Identifier: GPL-3.0-only
// Isolated to the pinned OpenJDK Net.o. No process-wide socket interposition.
#include <sys/socket.h>
#include <errno.h>
#include <time.h>

__attribute__((visibility("hidden")))
int TVBoxNioAccept(int fd, struct sockaddr *address, socklen_t *length);

#ifdef TVBOX_NIO_FORWARDER
// Linked *only* into Net.o and then made local. The guard itself must be
// compiled separately, so its accept() continues to call libSystem.
int TVBoxNetLocal(int fd, struct sockaddr *address, socklen_t *length) {
    return TVBoxNioAccept(fd, address, length);
}
#else

// OpenJDK Zero retries ECONNABORTED unconditionally inside native Net.accept.
// Keep the common path at one syscall. A persistent failure must yield even if
// the selector immediately reports readability again. Return EAGAIN so the
// original Java NIO code can leave the native loop and handle close/cancel.
int TVBoxNioAccept(int fd, struct sockaddr *address, socklen_t *length) {
    const socklen_t capacity = length ? *length : 0;
    for (int attempt = 0; attempt < 3; ++attempt) {
        int client = accept(fd, address, length);
        if (client >= 0 || errno != ECONNABORTED) return client;
        if (length) *length = capacity;
    }
    struct timespec pause = { .tv_nsec = 40 * 1000 * 1000 };
    struct timespec remaining;
    while (nanosleep(&pause, &remaining) < 0 && errno == EINTR) pause = remaining;
    errno = EAGAIN;
    return -1;
}
#endif
