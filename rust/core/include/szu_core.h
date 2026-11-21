#ifndef SZU_CORE_H
#define SZU_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Borrow input for this call. The returned bytes are not NUL-terminated.
 * Release every non-NULL output exactly once with its original length. */
uint8_t *szu_core_call(const uint8_t *input, size_t input_len, size_t *output_len);
void szu_core_free(uint8_t *output, size_t output_len);

#ifdef __cplusplus
}
#endif
#endif
