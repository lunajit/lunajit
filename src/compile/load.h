// Loading of Lua source code and bytecode.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// State for loading a chunk.
typedef struct LoadState {
	lua_State *L;         // Lua state.
	const char *p;        // Current position in input buffer.
	const char *pe;       // End of input buffer.
	int c;                // Character before p or -1 at the end of the input.
	int more;             // The reader may have more input.
	SBuf sb;              // String buffer for bytecode.
	lua_Reader rfunc;     // Reader callback.
	void *rdata;          // Reader callback data.
	GCstr *chunkname;     // Current chunk name (interned string).
	const char *chunkarg; // Chunk name argument.
	const char *mode;     // Allow loading bytecode (b) and/or source text (t).
	ptrdiff_t oldtop;     // Saved top of the stack for the bytecode reader.
	uint32_t flags;       // Flags of the bytecode dump.
	BCLine line;          // First line of the source. 0: maybe a directive.
	int endmark;          // Trust bytecode end marker, even if not at EOF.
	int fr2;              // Two-slot frames. Needed to run the bytecode.
} LoadState;

LJ_FUNC int lj_load_more(LoadState *ls);

#ifdef LUA_USE_ASSERT
#define lj_assertLS(c, ...) (lj_assertG_(G(ls->L), (c), __VA_ARGS__))
#else
#define lj_assertLS(c, ...) ((void)ls)
#endif
