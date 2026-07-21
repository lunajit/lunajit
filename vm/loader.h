/*
 * loader.h — Binary bytecode loader for lj VM.
 *
 * Reads the binary format produced by src/compiler/binary.lua
 * and constructs LjProto structures in memory.
 */
#ifndef LJ_LOADER_H
#define LJ_LOADER_H

#include "vm.h"
#include <stddef.h>
#include <stdint.h>

/* Load a proto from a binary bytecode buffer.
 * Returns NULL on error (and sets *err to an error message). */
LjProto *lj_load(const uint8_t *data, size_t len, const char **err);

/* Load from a file path. Returns NULL on error. */
LjProto *lj_load_file(const char *path, const char **err);

#endif /* LJ_LOADER_H */
