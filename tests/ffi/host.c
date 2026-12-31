// Test client for the generated C ABI. In pipe mode the same Python driver can compare all
// three readers without crossing an Apple app's UI or using a particular font installation.
#include "Bloodletter.h"
#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *independent_sessions(void *unused) {
    (void)unused;
    assert(blood_thread_enter() == 0);
    for (int i = 0; i < 256; ++i) {
        uint64_t handle = ichor_reader_create();
        assert(handle && !blood_last_trap_code());
        uint32_t size = 0;
        uint8_t reply[4096];
        assert(ichor_reader_request(handle, 'D', (const uint8_t *)"{", 1, &size) == 'E');
        assert(size && size < sizeof(reply));
        assert(ichor_reader_copy(handle, reply, size));
        assert(ichor_reader_destroy(handle) && !blood_last_trap_code());
    }
    blood_thread_leave();
    return NULL;
}

static void *submit(void *arg) {
    assert(blood_thread_enter() == 0);
    uint64_t handle = *(uint64_t *)arg;
    uint32_t length = 0;
    uint8_t kind = ichor_reader_request(handle, 'D', (const uint8_t *)"{", 1, &length);
    assert(!blood_last_trap_code());
    assert((kind == 'E' && length) || (!kind && !length));
    blood_thread_leave();
    return (void *)(uintptr_t)length;
}

static void stress(void) {
    // Exercise initialization and slot recycling before any other entry uses the table.
    pthread_t workers[8];
    for (size_t i = 0; i < 8; ++i) assert(pthread_create(&workers[i], NULL, independent_sessions, NULL) == 0);
    for (size_t i = 0; i < 8; ++i) assert(pthread_join(workers[i], NULL) == 0);

    uint8_t bytes[4096];
    uint32_t size = 0;
    assert(!ichor_reader_request(0, 'D', NULL, 0, &size));
    assert(!ichor_reader_destroy(0));
    uint64_t previous = 0;
    for (int n = 0; n < 10000; ++n) {
        uint64_t handle = ichor_reader_create();
        assert(handle && handle != previous && !blood_last_trap_code());
        assert(!ichor_reader_destroy(previous));
        previous = handle;
        assert(!ichor_reader_copy(handle, NULL, 0));
        assert(ichor_reader_request(handle, 'D', NULL, 0, &size) == 'E');
        assert(size > 0 && size < sizeof(bytes));
        assert(!ichor_reader_copy(handle, bytes, size - 1));
        if (n & 1) {
            assert(ichor_reader_copy(handle, bytes, size));
            assert(!ichor_reader_copy(handle, bytes, size));
        }
        // Destruction must also free an unread reply.
        assert(ichor_reader_destroy(handle));
        assert(!ichor_reader_request(handle, 'D', NULL, 0, &size));
        assert(!blood_last_trap_code());
    }

    uint64_t handle = ichor_reader_create();
    assert(handle);
    // NULL for a nonempty borrowed slice is a documented boundary trap. It must recover
    // before a session lease is acquired. The very next valid entry clears the trap state.
    assert(!ichor_reader_request(handle, 'D', NULL, 1, &size));
    assert(blood_last_trap_code() != 0);
    // The input slice may never overlap the writable reply length.
    assert(!ichor_reader_request(handle, 'D', (const uint8_t *)&size, sizeof(size), &size));
    assert(blood_last_trap_code() != 0);
    assert(ichor_reader_request(handle, 'D', NULL, 0, &size) == 'E');
    assert(!blood_last_trap_code() && size < sizeof(bytes));
    assert(ichor_reader_copy(handle, bytes, size));

    // A zero-length acknowledgement is still a pending reply until consumed.
    uint32_t image[4] = { htonl(1), htonl(1), htonl(1), 0 };
    assert(ichor_reader_request(handle, 'I', (const uint8_t *)image, 15, &size) == 'K' && !size);
    assert(!ichor_reader_request(handle, 'D', NULL, 0, &size));
    assert(ichor_reader_copy(handle, NULL, 0));

    // A shared handle can move between threads. Only one caller can own a pending response.
    for (size_t i = 0; i < 8; ++i) assert(pthread_create(&workers[i], NULL, submit, &handle) == 0);
    int winners = 0;
    for (size_t i = 0; i < 8; ++i) {
        void *result = NULL;
        assert(pthread_join(workers[i], &result) == 0);
        if (result) {
            ++winners;
            size = (uint32_t)(uintptr_t)result;
        }
    }
    assert(winners == 1 && size < sizeof(bytes));
    assert(ichor_reader_copy(handle, bytes, size));
    assert(ichor_reader_destroy(handle));
    // Pinned runtime reserves one of its 65,536 slots for the table header. Exhausting a
    // handle table is a recoverable condition, independent of an operating system OOM.
    uint64_t *handles = calloc(65536, sizeof(*handles));
    assert(handles);
    for (size_t i = 0; i < 65535; ++i) assert((handles[i] = ichor_reader_create()) != 0);
    assert(!ichor_reader_create() && !blood_last_trap_code());
    for (size_t i = 0; i < 65535; ++i) assert(ichor_reader_destroy(handles[i]));
    free(handles);
    handle = ichor_reader_create();
    assert(handle && ichor_reader_destroy(handle));
    puts("10,000 sequential and 2,048 concurrent lifetimes, stale handles, trap recovery and slot exhaustion passed");
}

static int serve(void) {
    uint64_t handle = ichor_reader_create();
    assert(handle);
    int status = 0;
    uint8_t header[5];
    for (;;) {
        size_t received = fread(header, 1, 5, stdin);
        if (!received && feof(stdin)) break;
        if (received != 5) { status = 1; break; }
        uint32_t n;
        memcpy(&n, header, 4);
        n = ntohl(n);
        if (n > 134217740) { status = 1; break; }
        uint8_t *input = malloc(n);
        if (n && fread(input, 1, n, stdin) != n) { free(input); status = 1; break; }
        uint32_t size;
        uint8_t kind = ichor_reader_request(handle, header[4], input, n, &size);
        free(input);
        assert(kind && !blood_last_trap_code() && size <= (64u << 20));
        uint8_t *payload = malloc(size);
        assert(ichor_reader_copy(handle, payload, size) == 1 && !blood_last_trap_code());
        uint32_t big = htonl(size);
        assert(fwrite(&big, 1, 4, stdout) == 4 && putchar(kind) == kind);
        assert(fwrite(payload, 1, size, stdout) == size);
        free(payload);
        assert(fflush(stdout) == 0);
    }
    assert(ichor_reader_destroy(handle));
    return status;
}

int main(int argc, char **argv) {
    assert(blood_thread_enter() == 0);
    int result = 0;
    if (argc == 2 && !strcmp(argv[1], "--stress")) stress();
    else result = serve();
    blood_thread_leave();
    return result;
}
