#ifndef GARGANTUA_CORE_H
#define GARGANTUA_CORE_H
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GA_CORE_ABI_VERSION 1u
#define GA_CORE_MAX_FRAME (32u * 1024 * 1024)
typedef uint64_t ga_core_handle;
typedef struct ga_core_buffer {
    uint64_t token;
    uint64_t ticket;
    const uint8_t *bytes;
    size_t length;
} ga_core_buffer;

enum ga_core_status {
    GA_CORE_OK = 0, GA_CORE_EMPTY = 1,
    GA_CORE_INVALID = -1, GA_CORE_CLOSED = -2, GA_CORE_BUSY = -3,
    GA_CORE_INCOMPATIBLE = -4, GA_CORE_STORAGE = -5, GA_CORE_FAILED = -6
};

uint32_t ga_core_abi_version(void);
size_t ga_core_buffer_size(void);
/* Absolute UTF-8 database path supplied by the OS broker. NULL + 0 selects memory.
   Open, timed drain and close may block. Call these on a dedicated host queue. */
int32_t ga_core_open(uint32_t abi, const uint8_t *path, size_t length, ga_core_handle *out);
/* Input is copied. A successful submit returns an opaque request ticket. */
int32_t ga_core_submit(ga_core_handle handle, const uint8_t *input, size_t length, uint64_t *ticket);
/* Queued tickets can be cancelled. A running ticket returns GA_CORE_BUSY and retains its result. */
int32_t ga_core_cancel(ga_core_handle handle, uint64_t ticket);
/* Cancel if still queued, otherwise discard this reply even if it is already
   waiting. The transaction may have committed. Use operation.get with its key. */
int32_t ga_core_abandon(ga_core_handle handle, uint64_t ticket);
/* Poll with timeout_ms == 0. A successful drain transfers one immutable result.
   Its bytes remain valid after close, up to the one matching release(token). */
int32_t ga_core_drain(ga_core_handle handle, uint32_t timeout_ms, ga_core_buffer *out);
int32_t ga_core_release(uint64_t token);
int32_t ga_core_close(ga_core_handle handle);

#ifdef __cplusplus
}
#endif
#endif
