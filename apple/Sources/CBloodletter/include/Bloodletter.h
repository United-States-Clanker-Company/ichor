#ifndef ICHOR_C_BLOODLETTER_H
#define ICHOR_C_BLOODLETTER_H

#include <stddef.h>
#include <stdint.h>

// Public subset of Blood's generated header. tools/build-bloodletter.sh checks the declarations
// against the compiler on every build, including ones launched directly from Xcode.
#ifdef __cplusplus
extern "C" {
#endif

int32_t blood_thread_enter(void);
void blood_thread_leave(void);
int32_t blood_last_trap_code(void);

uint64_t ichor_reader_create(void);
uint8_t ichor_reader_request(uint64_t handle, uint8_t kind, const uint8_t *input,
                             size_t count, uint32_t *reply_length);
uint8_t ichor_reader_copy(uint64_t handle, uint8_t *output, size_t count);
uint8_t ichor_reader_destroy(uint64_t handle);

#ifdef __cplusplus
}
#endif
#endif
