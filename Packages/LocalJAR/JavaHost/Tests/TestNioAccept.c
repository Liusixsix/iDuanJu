// SPDX-License-Identifier: GPL-3.0-only
// Standalone, no JVM or network required. Model retries from an eager selector.
#include <assert.h>
#include <sys/socket.h>
#include <errno.h>
#include <stdio.h>
#include <time.h>

static int attempts, aborts, result;
static socklen_t expected;
static int nextAccept(int fd, struct sockaddr *address, socklen_t *length) {
    assert(fd == 9);
    if (length) {
        assert(address && *length == expected);
        *length = 1; // force length restoration before the next syscall
    }
    if (++attempts <= aborts) { errno = ECONNABORTED; return -1; }
    if (result < 0) { errno = -result; return -1; }
    return result;
}
#define accept nextAccept
#include "../../NioAccept.c"
#undef accept

static void test(int failures, int answer, int calls) {
    struct sockaddr address;
    socklen_t length = expected = sizeof(address);
    attempts = 0;
    aborts = failures;
    result = answer;
    int value = TVBoxNioAccept(9, &address, &length);
    if (answer < 0) assert(value == -1 && errno == -answer);
    else assert(value == answer && length == 1);
    assert(attempts == calls);
}

static double elapsed(void) {
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return now.tv_sec + now.tv_nsec / 1e9;
}

int main(void) {
    test(0, 0, 1); // 0 is a valid accepted descriptor
    test(1, 17, 2);
    test(2, 42, 3);
    test(0, -EAGAIN, 1);
    test(0, -EINTR, 1);
    test(1, -EBADF, 2);
    test(2, -EMFILE, 3);

    attempts = 0;
    aborts = 1000000;
    double start = elapsed();
    clock_t cpu = clock();
    for (int i = 0; i < 10; ++i) {
        assert(TVBoxNioAccept(9, NULL, NULL) == -1 && errno == EAGAIN);
        assert(attempts == (i + 1) * 3);
    }
    double duration = elapsed() - start;
    printf("%d aborted accepts in %.1f ms, %.2f ms CPU\n",
           attempts, duration * 1000, 1000.0 * (clock() - cpu) / CLOCKS_PER_SEC);
    assert(duration >= 0.390);
    test(0, 19, 1); // a subsequent healthy listener succeeds immediately
    return 0;
}
