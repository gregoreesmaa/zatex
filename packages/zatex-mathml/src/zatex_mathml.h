// zatex_mathml.h — zatex-mathml C ABI. Reentrant, zero-allocation.
//
// Caller-owned output buffer; returns bytes written, or a negative
// status (0 ok, 1 unsupported, 2 invalid, 3 too_deep, 4 too_long,
// 5 expansion_limit, 6 no_space — same integers as the core ABI).
// Link libzatex_mathml alongside libzatex (the core no longer
// provides this entry).
#ifndef ZATEX_MATHML_H
#define ZATEX_MATHML_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32) && defined(ZATEX_MATHML_SHARED)
#  define ZATEX_MATHML_API __declspec(dllimport)
#else
#  define ZATEX_MATHML_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

// C ABI version word (currently 1).
ZATEX_MATHML_API uint32_t zatex_mathml_abi_version(void);

// MathML Core serialization. Returns bytes written, or -status.
ZATEX_MATHML_API ptrdiff_t zatex_mathml_utf8(const char *src, size_t src_len,
                                             bool display_mode, char *out,
                                             size_t out_cap);

// Extended MathML Core serialization with optional sizing probe and
// parse error offset reporting. Pass out == NULL or out_cap == 0 with
// need_out != NULL to query required buffer capacity (-6 / no_space).
ZATEX_MATHML_API ptrdiff_t zatex_mathml_utf8_ex(const char *src, size_t src_len,
                                                bool display_mode, char *out,
                                                size_t out_cap,
                                                size_t *need_out,
                                                size_t *err_offset_out);

#ifdef __cplusplus
}
#endif

#endif
