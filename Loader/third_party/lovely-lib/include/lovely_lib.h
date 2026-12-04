#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LovelyPatcher LovelyPatcher;

/// Scans `plugins_dir` for `lovely.toml` and `lovely/*.toml` manifests and builds a patch table.
/// Returns NULL if `plugins_dir` is NULL.
LovelyPatcher* lovely_init(const char* plugins_dir);

/// Returns the number of loaded patch rules in `patcher`.
size_t lovely_patch_count(const LovelyPatcher* patcher);

/// Applies matching patches to `input_buf` (of length `input_len`) for `chunk_name`.
/// Returns 1 if the buffer was modified (allocating `*out_buf` / `*out_len`; caller must call
/// `lovely_free_buffer`), or 0 if unchanged.
int lovely_apply_patches(
    const LovelyPatcher* patcher,
    const char* chunk_name,
    const char* input_buf,
    size_t input_len,
    char** out_buf,
    size_t* out_len
);

/// Frees a buffer previously allocated by `lovely_apply_patches`.
void lovely_free_buffer(char* buf, size_t len);

/// Frees a `LovelyPatcher` created by `lovely_init`.
void lovely_destroy(LovelyPatcher* patcher);

#ifdef __cplusplus
}
#endif
