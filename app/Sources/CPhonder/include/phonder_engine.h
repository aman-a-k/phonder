#ifndef PHONDER_ENGINE_H
#define PHONDER_ENGINE_H

#include <stddef.h>
#include <stdint.h>

/// Called on an engine thread. `json` is UTF-8 and `data` is an optional binary
/// payload. Both are only valid for the duration of the call.
typedef void (*phonder_callback)(const uint8_t *json, size_t json_len,
                                 const uint8_t *data, size_t data_len);

/// Starts the engine and its device watcher. Only the first call has an effect.
/// `demo_dir` may be NULL. If set, that folder shows up as a simulated phone.
void phonder_start(phonder_callback callback, const char *demo_dir);

/// Sends one JSON request. Its answer arrives through the callback, tagged with its id.
void phonder_send(const char *json);

#endif
