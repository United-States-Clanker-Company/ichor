// Blood 0.0.22 lowers park_u32 and wake_{one,all}_u32 to these two Darwin ABI symbols.
// Supply them privately inside the iOS archive so the app never imports private OS routines.
// These are the only forms emitted by the pinned compiler. The runtime rechecks the predicate
// after every return, including spurious wakeups and errors.
#include <errno.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

enum { compare32 = 0x01000001, wakeAll32 = 0x01000101 };

// iOS 17.0–17.3 lacks public address waits. Serialize the compare-and-wait with the wake,
// and broadcast because the condition covers multiple addresses.
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t condition = PTHREAD_COND_INITIALIZER;

int __ulock_wait(uint32_t op, void *address, uint64_t expected, uint32_t timeout) {
    if (op != compare32 || timeout != 0) return -EINVAL;
    if (__builtin_available(iOS 17.4, *)) {
        return os_sync_wait_on_address(address, expected, sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_NONE);
    }
    pthread_mutex_lock(&mutex);
    if (atomic_load((_Atomic uint32_t *)address) == expected) pthread_cond_wait(&condition, &mutex);
    pthread_mutex_unlock(&mutex);
    return 0;
}

int __ulock_wake(uint32_t op, void *address, uint64_t value) {
    if ((op != compare32 && op != wakeAll32) || value != 0) return -EINVAL;
    if (__builtin_available(iOS 17.4, *)) {
        if (op == wakeAll32) return os_sync_wake_by_address_all(address, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_NONE);
        return os_sync_wake_by_address_any(address, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_NONE);
    }
    pthread_mutex_lock(&mutex);
    pthread_cond_broadcast(&condition);
    pthread_mutex_unlock(&mutex);
    return 0;
}
