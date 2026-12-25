// Collectable objects: strings, userdata, cdata, functions and tables.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/ref.h"
#include "core/value.h"

// Types for bytecode. Details are in vm/bc.h.
typedef uint32_t BCIns; // Bytecode instruction.
typedef uint32_t BCPos; // Bytecode position.
typedef uint32_t BCReg; // Bytecode register.
typedef int32_t BCLine; // Bytecode line number.

// Internal interpreter functions. Never call these directly from C.
typedef void (*ASMFunction)(void);

// -- String object ------------------------------------------------------------

typedef uint32_t StrHash; // String hash value.
typedef uint32_t StrID;   // String ID.

// String object header. String payload follows.
typedef struct GCstr {
	GCHeader;
	uint8_t unused1;
	uint8_t hashalg; // Hash algorithm.
	StrID sid;       // Interned string ID.
	StrHash hash;    // Hash of string.
	MSize len;       // Size of string.
} GCstr;

#define strref(r) (&gcref((r))->str)

static LJ_AINLINE const char *strdata(const GCstr *s) { return (const char *)(s + 1); }

// Only for new strings.
static LJ_AINLINE char *strdatawr(GCstr *s) { return (char *)(s + 1); }

// -- Userdata object ----------------------------------------------------------

// Userdata object. Payload follows.
typedef struct GCudata {
	GCHeader;
	uint8_t udtype; // Userdata type.
	uint8_t unused2;
	GCRef env;       // Should be at same offset in GCfunc.
	MSize len;       // Size of payload.
	GCRef metatable; // Must be at same offset in GCtab.
	uint32_t align1; // To force 8 byte alignment of the payload.
} GCudata;

// Userdata types.
enum {
	UDTYPE_USERDATA, // Regular userdata.
	UDTYPE_IO_FILE,  // I/O library FILE.
	UDTYPE_FFI_CLIB, // FFI C library namespace.
	UDTYPE_BUFFER,   // String buffer.
	UDTYPE__MAX
};

static LJ_AINLINE void *uddata(const GCudata *u) { return (void *)(u + 1); }

static LJ_AINLINE size_t sizeudata(const GCudata *u) { return sizeof(GCudata) + u->len; }

// -- C data object ------------------------------------------------------------

// C data object. Payload follows.
typedef struct GCcdata {
	GCHeader;
	uint16_t ctypeid; // C type ID.
} GCcdata;

// Prepended to variable-sized or realigned C data objects.
typedef struct GCcdataVar {
	uint16_t offset; // Offset to allocated memory (relative to GCcdata).
	uint16_t extra;  // Extra space allocated (incl. GCcdata + GCcdataVar).
	MSize len;       // Size of payload.
} GCcdataVar;

static LJ_AINLINE void *cdataptr(const GCcdata *cd) { return (void *)(cd + 1); }

static LJ_AINLINE bool cdataisv(const GCcdata *cd) { return (cd->marked & 0x80) != 0; }

static LJ_AINLINE GCcdataVar *cdatav(const GCcdata *cd) {
	return (GCcdataVar *)((char *)cd - sizeof(GCcdataVar));
}

static LJ_AINLINE MSize cdatavlen(const GCcdata *cd) {
	lj_assertX(cdataisv(cd), "variable-sized cdata expected");
	return cdatav(cd)->len;
}

static LJ_AINLINE MSize sizecdatav(const GCcdata *cd) { return cdatavlen(cd) + cdatav(cd)->extra; }

static LJ_AINLINE void *memcdatav(const GCcdata *cd) { return (char *)cd - cdatav(cd)->offset; }

// -- Prototype object ---------------------------------------------------------

typedef struct GCproto {
	GCHeader;
	uint8_t numparams;        // Number of parameters.
	uint8_t framesize;        // Fixed frame size.
	MSize sizebc;             // Number of bytecode instructions.
#if UINTPTR_MAX > 0xffffffffu // Not LJ_64, for the static asserts below.
	uint32_t unused_gc64;
#endif
	GCRef gclist;
	MRef k;         // Split constant array (points to the middle).
	MRef uv;        // Upvalue list. local slot|0x8000 or parent uv idx.
	MSize sizekgc;  // Number of collectable constants.
	MSize sizekn;   // Number of lua_Number constants.
	MSize sizept;   // Total size including colocated arrays.
	uint8_t sizeuv; // Number of upvalues.
	uint8_t flags;  // Miscellaneous flags (see below).
	uint16_t trace; // Anchor for chain of root traces.
	// The following fields are for debugging/tracebacks only.
	GCRef chunkname;  // Name of the chunk this function was defined in.
	BCLine firstline; // First line of the function definition.
	BCLine numline;   // Number of lines for the function definition.
	MRef lineinfo;    // Compressed map from bytecode ins. to source line.
	MRef uvinfo;      // Upvalue names.
	MRef varinfo;     // Names and compressed extents of local variables.
} GCproto;

// Flags for prototype.
#define PROTO_CHILD  0x01 // Has child prototypes.
#define PROTO_VARARG 0x02 // Vararg function.
#define PROTO_FFI    0x04 // Uses BC_KCDATA for FFI datatypes.
#define PROTO_NOJIT  0x08 // JIT disabled for this function.
#define PROTO_ILOOP  0x10 // Patched bytecode with ILOOP etc.
#define PROTO_BITOP  0x80 // Uses bit operator bytecodes.
// Two more bits count the closures which have been created.
#define PROTO_CLCOUNT  0x20 // Base of saturating 3 bit counter.
#define PROTO_CLC_BITS 3

#define PROTO_UV_LOCAL     0x8000 // Upvalue for local slot.
#define PROTO_UV_IMMUTABLE 0x4000 // Immutable upvalue.

// IDX is negative for GC constants.
static LJ_AINLINE GCobj *proto_kgc(const GCproto *pt, ptrdiff_t idx) {
	lj_assertX((uintptr_t)idx >= ~(uintptr_t)pt->sizekgc + 1u, "bad GC constant %d", (int)idx);
	return gcref(mref(pt->k, GCRef)[idx]);
}

static LJ_AINLINE TValue *proto_knumtv(const GCproto *pt, uint32_t idx) {
	lj_assertX(idx < pt->sizekn, "bad number constant %d", idx);
	return &mref(pt->k, TValue)[idx];
}

static LJ_AINLINE BCIns *proto_bc(const GCproto *pt) { return (BCIns *)(pt + 1); }

static LJ_AINLINE BCPos proto_bcpos(const GCproto *pt, const BCIns *pc) {
	return (BCPos)(pc - proto_bc(pt));
}

static LJ_AINLINE uint16_t *proto_uv(const GCproto *pt) { return mref(pt->uv, uint16_t); }

static LJ_AINLINE const void *proto_lineinfo(const GCproto *pt) {
	return mref(pt->lineinfo, const void);
}

static LJ_AINLINE const uint8_t *proto_uvinfo(const GCproto *pt) {
	return mref(pt->uvinfo, const uint8_t);
}

static LJ_AINLINE const uint8_t *proto_varinfo(const GCproto *pt) {
	return mref(pt->varinfo, const uint8_t);
}

// -- Upvalue object -----------------------------------------------------------

typedef struct GCupval {
	GCHeader;
	uint8_t closed;    // Set if closed (i.e. uv->v == &uv->tv).
	uint8_t immutable; // Immutable value.
	union {
		TValue tv; // If closed: the value itself.
		struct {   // If open: double linked list, anchored at thread.
			GCRef prev;
			GCRef next;
		};
	};
	MRef v;         // Points to stack slot (open) or above (closed).
	uint32_t dhash; // Disambiguation hash: dh1 != dh2 => cannot alias.
} GCupval;

static LJ_AINLINE TValue *uvval(const GCupval *uv) { return tvref(uv->v); }

// -- Function object (closures) -----------------------------------------------

// Common header for functions. env should be at same offset in GCudata.
#define GCfuncHeader \
	GCHeader; \
	uint8_t ffid; \
	uint8_t nupvalues; \
	GCRef env; \
	GCRef gclist; \
	MRef pc

typedef struct GCfuncC {
	GCfuncHeader;
	lua_CFunction f;   // C function to be called.
	TValue upvalue[1]; // Array of upvalues (TValue).
} GCfuncC;

typedef struct GCfuncL {
	GCfuncHeader;
	GCRef uvptr[1]; // Array of _pointers_ to upvalue objects (GCupval).
} GCfuncL;

typedef union GCfunc {
	GCfuncC c;
	GCfuncL l;
} GCfunc;

// IDs of functions. All others belong to library functions, see vm/ff.h.
#define FF_LUA 0
#define FF_C   1

static LJ_AINLINE bool isluafunc(const GCfunc *fn) { return fn->c.ffid == FF_LUA; }

static LJ_AINLINE bool iscfunc(const GCfunc *fn) { return fn->c.ffid == FF_C; }

static LJ_AINLINE bool isffunc(const GCfunc *fn) { return fn->c.ffid > FF_C; }

static LJ_AINLINE GCproto *funcproto(const GCfunc *fn) {
	lj_assertX(isluafunc(fn), "Lua function expected");
	return (GCproto *)(mref(fn->l.pc, char) - sizeof(GCproto));
}

static LJ_AINLINE size_t sizeCfunc(MSize nuv) {
	return sizeof(GCfuncC) - sizeof(TValue) + sizeof(TValue) * nuv;
}

static LJ_AINLINE size_t sizeLfunc(MSize nuv) {
	return sizeof(GCfuncL) - sizeof(GCRef) + sizeof(GCRef) * nuv;
}

// -- Table object -------------------------------------------------------------

// Hash node.
typedef struct Node {
	TValue val; // Value object. Must be first field.
	TValue key; // Key object.
	MRef next;  // Hash chain.
} Node;

static_assert(offsetof(Node, val) == 0, "the value must be the first field of a node");

// Every store of a string key to a table clears NOMM. So these flags of a
// metatable are a positive cache: its metamethods are still the builtin ones.
#define NOMM_CDATA 0x80u // __index, __newindex and __call of cdata.
#define NOMM_CLIB  0x40u // __index of C libraries.
#define NOMM_ALL   0x3fu // All metamethods are absent.

typedef struct GCtab {
	GCHeader;
	uint8_t nomm; // Negative cache for fast metamethods and NOMM_* flags.
	int8_t colo;  // Array colocation.
	MRef array;   // Array part.
	GCRef gclist;
	GCRef metatable; // Must be at same offset in GCudata.
	MRef node;       // Hash part.
	uint32_t asize;  // Size of array part (keys [0, asize-1]).
	uint32_t hmask;  // Hash part mask (size of hash part - 1).
	MRef freetop;    // Top of free elements.
#if !LJ_64
	uint32_t align1; // Keep colocated arrays aligned.
#endif
} GCtab;

#define tabref(r) ((GCtab *)gcref((r)))

static LJ_AINLINE size_t sizetabcolo(uint32_t asize) {
	return asize * sizeof(TValue) + sizeof(GCtab);
}

static LJ_AINLINE Node *noderef(MRef r) { return mref(r, Node); }

static LJ_AINLINE Node *nextnode(const Node *n) { return noderef(n->next); }
