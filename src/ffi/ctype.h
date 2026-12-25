// C type management.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/gc.h"
#include "core/obj.h"
#include "core/state.h"
#include "lualib.h"

#if LJ_HASFFI

// -- C type definitions -------------------------------------------------------

// C type numbers. Highest 4 bits of C type info. ORDER CT.
enum {
	// Externally visible types.
	CT_NUM,    // Integer or floating-point numbers.
	CT_STRUCT, // Struct or union.
	CT_PTR,    // Pointer or reference.
	CT_ARRAY,  // Array or complex type.
	CT_MAYCONVERT = CT_ARRAY,
	CT_VOID,              // Void type.
	CT_ENUM,              // Enumeration.
	CT_HASSIZE = CT_ENUM, // Last type where ct->size holds the actual size.
	CT_FUNC,              // Function.
	CT_TYPEDEF,           // Typedef.
	CT_ATTRIB,            // Miscellaneous attributes.
	// Internal element types.
	CT_FIELD,    // Struct/union field or function parameter.
	CT_BITFIELD, // Struct/union bitfield.
	CT_CONSTVAL, // Constant value.
	CT_EXTERN,   // External reference.
	CT_KW        // Keyword.
};

static_assert((CT_PTR & CT_ARRAY) == CT_PTR, "ORDER CT");
static_assert((CT_STRUCT & CT_ARRAY) == CT_STRUCT, "ORDER CT");

//  ---------- info ------------
// |type      flags...  A   cid | size   |  sib  | next  | name  |
// +----------------------------+--------+-------+-------+-------+--
// |NUM       BFcvUL..  A       | size   |       | type  |       |
// |STRUCT    ..cvU..V  A       | size   | field | name? | name? |
// |PTR       ..cvR...  A   cid | size   |       | type  |       |
// |ARRAY     VCcv...V  A   cid | size   |       | type  |       |
// |VOID      ..cv....  A       | size   |       | type  |       |
// |ENUM                A   cid | size   | const | name? | name? |
// |FUNC      ....VS.. cc   cid | nargs  | field | name? | name? |
// |TYPEDEF                 cid |        |       | name  | name  |
// |ATTRIB        attrnum   cid | attr   | sib?  | type? |       |
// |FIELD               A   cid | offset | field |       | name? |
// |BITFIELD  B.cvU csz bsz pos | offset | field |       | name? |
// |CONSTVAL    c           cid | value  | const | name  | name  |
// |EXTERN                  cid |        | sib?  | name  | name  |
// |KW                      tok | size   |       | name  | name  |
// +----------------------------+--------+-------+-------+-------+--
//        ^^  ^^--- bits used for C type conversion dispatch

// C type info flags.     TFFArrrr
#define CTF_BOOL     0x08000000u // Boolean: NUM, BITFIELD.
#define CTF_FP       0x04000000u // Floating-point: NUM.
#define CTF_CONST    0x02000000u // Const qualifier.
#define CTF_VOLATILE 0x01000000u // Volatile qualifier.
#define CTF_UNSIGNED 0x00800000u // Unsigned: NUM, BITFIELD.
#define CTF_LONG     0x00400000u // Long: NUM.
#define CTF_VLA      0x00100000u // Variable-length: ARRAY, STRUCT.
#define CTF_REF      0x00800000u // Reference: PTR.
#define CTF_VECTOR   0x08000000u // Vector: ARRAY.
#define CTF_COMPLEX  0x04000000u // Complex: ARRAY.
#define CTF_UNION    0x00800000u // Union: STRUCT.
#define CTF_VARARG   0x00800000u // Vararg: FUNC.

#define CTF_QUAL  (CTF_CONST | CTF_VOLATILE)
#define CTF_ALIGN (CTMASK_ALIGN << CTSHIFT_ALIGN)
#define CTF_UCHAR ((char)-1 > 0 ? CTF_UNSIGNED : 0)

// Flag for merged alignment. Also used in the parser.
#define CTFP_ALIGNED 0x00000001u

// C type info bitfields.
#define CTMASK_CID     0x0000ffffu // Max. 65536 type IDs.
#define CTMASK_NUM     0xf0000000u // Max. 16 type numbers.
#define CTSHIFT_NUM    28
#define CTMASK_ALIGN   15 // Max. alignment is 2^15.
#define CTSHIFT_ALIGN  16
#define CTMASK_ATTRIB  255 // Max. 256 attributes.
#define CTSHIFT_ATTRIB 16

// Info bits for BITFIELD. Max. size of bitfield is 64 bits.
#define CTMASK_BITPOS  127
#define CTMASK_BITBSZ  127
#define CTMASK_BITCSZ  127
#define CTSHIFT_BITPOS 0
#define CTSHIFT_BITBSZ 8
#define CTSHIFT_BITCSZ 16

// Calling conventions. ORDER CC
enum { CTCC_CDECL, CTCC_THISCALL, CTCC_FASTCALL, CTCC_STDCALL };

// Attribute numbers.
enum {
	CTA_NONE,    // Ignored attribute. Must be zero.
	CTA_QUAL,    // Unmerged qualifiers.
	CTA_ALIGN,   // Alignment override.
	CTA_SUBTYPE, // Transparent sub-type.
	CTA_REDIR,   // Redirected symbol name.
	CTA_BAD,     // To catch bad IDs.
	CTA__MAX
};

// Special sizes.
#define CTSIZE_INVALID 0xffffffffu

typedef uint32_t CTInfo;   // Type info.
typedef uint32_t CTSize;   // Type size.
typedef uint32_t CTypeID;  // Type ID.
typedef uint16_t CTypeID1; // Minimum-sized type ID.

// C type table element.
typedef struct CType {
	CTInfo info;   // Type info.
	CTSize size;   // Type size or other info.
	CTypeID1 sib;  // Sibling element.
	CTypeID1 next; // Next element in hash chain.
	GCRef name;    // Element name (GCstr).
} CType;

#define CTHASH_SIZE 128 // Number of hash anchors.
#define CTHASH_MASK (CTHASH_SIZE - 1)

// Simplify target-specific configuration. Checked in ffi/abi/regs.h.
#if LJ_TARGET_WASM
#include "ffi/ccall_wasm.h"
#define CCALL_MAX_GPR (2 * LUA_MINSTACK) // 8 bytes per argument.
#define CCALL_MAX_FPR 1
#else
#define CCALL_MAX_GPR 8
#define CCALL_MAX_FPR 8
#endif

typedef LJ_ALIGN(8) union FPRCBArg {
	double d;
	float f[2];
} FPRCBArg;

// C callback state. Defined here, to avoid dragging in ffi/ccall.h.

typedef LJ_ALIGN(8) struct CCallback {
	FPRCBArg fpr[CCALL_MAX_FPR]; // Arguments/results in FPRs.
	intptr_t gpr[CCALL_MAX_GPR]; // Arguments/results in GPRs.
	intptr_t *stack;             // Pointer to arguments on stack.
	CTypeID1 *cbid;              // Callback type table.
	MSize sizeid;                // Size of callback type table.
	MSize slot;                  // Current callback slot.
#if LJ_TARGET_WASM
	struct CCallbackDyn *dyn;     // Slots created at runtime.
	WasmCache cache[WASM_NCACHE]; // Thunks created at runtime.
#endif
} CCallback;

// Cache for the types of strings.
#define CTCACHE_SETS 32
#define CTCACHE_WAYS 4

typedef struct CTCache {
	GCRef str;  // String or NULL (weak).
	CTypeID id; // C type ID.
} CTCache;

// Cache for accesses to cdata: which C type and which key lead to what. Both
// never change their meaning, since fields cannot be added to complete types.
// The names of fields are never collected and other names cannot become one.
#define CTACCESS_SIZE 256

typedef struct CTAccess {
	uint64_t tag; // C type ID and name of the field, or no name for a number.
	int32_t ofs;  // Offset of the field or size of the element.
	CTypeID1 id;  // C type ID of the result.
	uint8_t kind; // CTA_*, see ffi/cdata.h.
	uint8_t deref; // Number of pointers to follow.
} CTAccess;

// Cache for calls of C functions with scalar arguments: where the arguments go
// and how to convert them. This only depends on the C type of the function.
#define CTCALL_SIZE    32
#define CTCALL_MAXARGS 12

typedef struct CTCallArg {
	uint16_t ofs;    // Offset of the destination in CCallState.
	CTypeID1 id;     // Raw C type ID of the argument.
	CTypeID1 lastid; // C type ID of a cdata, which has been converted to a pointer.
	uint8_t load;    // How to get the pointer from it: number of loads.
	uint8_t kind;    // CDA_* for numbers, otherwise CDA_REF for pointers.
} CTCallArg;

typedef struct CTCall {
	CTypeID1 id;   // C type ID of the function.
	uint8_t nargs; // Number of arguments.
	uint8_t ret;   // Registers for the result, see CCallState.
	uint8_t kind;  // CDA_* for a number as the result.
	uint32_t nsp;  // Number of bytes on the stack.
#if LJ_TARGET_WASM
	WasmSig sig; // Signature of the function.
#endif
	CTCallArg arg[CTCALL_MAXARGS];
} CTCall;

// C type state.
typedef struct CTState {
	CType *tab;                                 // C type table.
	CTypeID top;                                // Current top of C type table.
	MSize sizetab;                              // Size of C type table.
	lua_State *L;                               // Lua state (needed for errors and allocations).
	global_State *g;                            // Global state.
	GCtab *miscmap;                             // Map of -CTypeID to metatable and cb slot to func.
	CCallback cb;                               // Temporary callback state.
	TValue callfn;                              // Builtin __call, if NOMM_CDATA is set.
	uint8_t change;                             // Changes of the C type table by the parser.
	uint8_t kwhidden;                           // A name hides a keyword.
	CTypeID1 hash[CTHASH_SIZE];                 // Hash anchors for C type table.
	CTCache cache[CTCACHE_SETS * CTCACHE_WAYS]; // Cache for single types.
	CTAccess access[CTACCESS_SIZE];             // Cache for accesses to cdata.
	CTCall call[CTCALL_SIZE];                   // Cache for calls of C functions.
} CTState;

#define CTINFO(ct, flags) (((CTInfo)(ct) << CTSHIFT_NUM) + (flags))
#define CTALIGN(al)       ((CTSize)(al) << CTSHIFT_ALIGN)
#define CTATTRIB(at)      ((CTInfo)(at) << CTSHIFT_ATTRIB)

// Fields of a type info.
static LJ_AINLINE uint32_t ctype_type(CTInfo info) { return info >> CTSHIFT_NUM; }

static LJ_AINLINE CTypeID ctype_cid(CTInfo info) { return info & CTMASK_CID; }

static LJ_AINLINE uint32_t ctype_align(CTInfo info) {
	return (info >> CTSHIFT_ALIGN) & CTMASK_ALIGN;
}

static LJ_AINLINE uint32_t ctype_attrib(CTInfo info) {
	return (info >> CTSHIFT_ATTRIB) & CTMASK_ATTRIB;
}

static LJ_AINLINE uint32_t ctype_bitpos(CTInfo info) {
	return (info >> CTSHIFT_BITPOS) & CTMASK_BITPOS;
}

static LJ_AINLINE uint32_t ctype_bitbsz(CTInfo info) {
	return (info >> CTSHIFT_BITBSZ) & CTMASK_BITBSZ;
}

static LJ_AINLINE uint32_t ctype_bitcsz(CTInfo info) {
	return (info >> CTSHIFT_BITCSZ) & CTMASK_BITCSZ;
}

// Simple type checks.
static LJ_AINLINE bool ctype_isnum(CTInfo info) { return ctype_type(info) == CT_NUM; }

static LJ_AINLINE bool ctype_isvoid(CTInfo info) { return ctype_type(info) == CT_VOID; }

static LJ_AINLINE bool ctype_isptr(CTInfo info) { return ctype_type(info) == CT_PTR; }

static LJ_AINLINE bool ctype_isarray(CTInfo info) { return ctype_type(info) == CT_ARRAY; }

static LJ_AINLINE bool ctype_isstruct(CTInfo info) { return ctype_type(info) == CT_STRUCT; }

static LJ_AINLINE bool ctype_isfunc(CTInfo info) { return ctype_type(info) == CT_FUNC; }

static LJ_AINLINE bool ctype_isenum(CTInfo info) { return ctype_type(info) == CT_ENUM; }

static LJ_AINLINE bool ctype_istypedef(CTInfo info) { return ctype_type(info) == CT_TYPEDEF; }

static LJ_AINLINE bool ctype_isattrib(CTInfo info) { return ctype_type(info) == CT_ATTRIB; }

static LJ_AINLINE bool ctype_isfield(CTInfo info) { return ctype_type(info) == CT_FIELD; }

static LJ_AINLINE bool ctype_isbitfield(CTInfo info) { return ctype_type(info) == CT_BITFIELD; }

static LJ_AINLINE bool ctype_isconstval(CTInfo info) { return ctype_type(info) == CT_CONSTVAL; }

static LJ_AINLINE bool ctype_isextern(CTInfo info) { return ctype_type(info) == CT_EXTERN; }

static LJ_AINLINE bool ctype_hassize(CTInfo info) { return ctype_type(info) <= CT_HASSIZE; }

// Combined type and flag checks.
static LJ_AINLINE bool ctype_isinteger(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_BOOL | CTF_FP)) == CTINFO(CT_NUM, 0);
}

static LJ_AINLINE bool ctype_isinteger_or_bool(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_FP)) == CTINFO(CT_NUM, 0);
}

// Extend a small integer at DP to 32 bits.
static LJ_AINLINE void lj_ctype_extend32(const CType *ct, void *dp) {
	if (!ctype_isinteger_or_bool(ct->info) || ct->size >= 4)
		return;
	if (ct->info & CTF_UNSIGNED)
		*(uint32_t *)dp = ct->size == 1 ? *(uint8_t *)dp : *(uint16_t *)dp;
	else
		*(int32_t *)dp = ct->size == 1 ? *(int8_t *)dp : *(int16_t *)dp;
}

static LJ_AINLINE bool ctype_isbool(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_BOOL)) == CTINFO(CT_NUM, CTF_BOOL);
}

static LJ_AINLINE bool ctype_isfp(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_FP)) == CTINFO(CT_NUM, CTF_FP);
}

// Pointer or array.
static LJ_AINLINE bool ctype_ispointer(CTInfo info) {
	return (ctype_type(info) >> 1) == (CT_PTR >> 1);
}

static LJ_AINLINE bool ctype_isref(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_REF)) == CTINFO(CT_PTR, CTF_REF);
}

static LJ_AINLINE bool ctype_isrefarray(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_VECTOR | CTF_COMPLEX)) == CTINFO(CT_ARRAY, 0);
}

static LJ_AINLINE bool ctype_isvector(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_VECTOR)) == CTINFO(CT_ARRAY, CTF_VECTOR);
}

static LJ_AINLINE bool ctype_iscomplex(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_COMPLEX)) == CTINFO(CT_ARRAY, CTF_COMPLEX);
}

// VL array or VL struct.
static LJ_AINLINE bool ctype_isvltype(CTInfo info) {
	return (info & ((CTMASK_NUM | CTF_VLA) - (2u << CTSHIFT_NUM))) == CTINFO(CT_STRUCT, CTF_VLA);
}

static LJ_AINLINE bool ctype_isvlarray(CTInfo info) {
	return (info & (CTMASK_NUM | CTF_VLA)) == CTINFO(CT_ARRAY, CTF_VLA);
}

static LJ_AINLINE bool ctype_isxattrib(CTInfo info, uint32_t at) {
	return (info & (CTMASK_NUM | CTATTRIB(CTMASK_ATTRIB))) == CTINFO(CT_ATTRIB, CTATTRIB(at));
}

// Target-dependent sizes and alignments.
#if LJ_64
#define CTSIZE_PTR  8
#define CTALIGN_PTR CTALIGN(3)
#else
#define CTSIZE_PTR  4
#define CTALIGN_PTR CTALIGN(2)
#endif

#define CTINFO_REF(ref) CTINFO(CT_PTR, (CTF_CONST | CTF_REF | CTALIGN_PTR) + (ref))

#define CT_MEMALIGN 3 // Alignment guaranteed by memory allocator.

#ifdef LUA_USE_ASSERT
#define lj_assertCTS(c, ...) (lj_assertG_(cts->g, (c), __VA_ARGS__))
#else
#define lj_assertCTS(c, ...) ((void)cts)
#endif

// -- Predefined types ---------------------------------------------------------

#define CTF_LONG_IF8 (CTF_LONG * (sizeof(long) == 8))

// Common types.
// clang-format off
#define CTTYDEF(_) \
  _(NONE,               0,      CT_ATTRIB, CTATTRIB(CTA_BAD)) \
  _(VOID,               -1,     CT_VOID, CTALIGN(0)) \
  _(CVOID,              -1,     CT_VOID, CTF_CONST|CTALIGN(0)) \
  _(BOOL,               1,      CT_NUM, CTF_BOOL|CTF_UNSIGNED|CTALIGN(0)) \
  _(CCHAR,              1,      CT_NUM, CTF_CONST|CTF_UCHAR|CTALIGN(0)) \
  _(INT8,               1,      CT_NUM, CTALIGN(0)) \
  _(UINT8,              1,      CT_NUM, CTF_UNSIGNED|CTALIGN(0)) \
  _(INT16,              2,      CT_NUM, CTALIGN(1)) \
  _(UINT16,             2,      CT_NUM, CTF_UNSIGNED|CTALIGN(1)) \
  _(INT32,              4,      CT_NUM, CTALIGN(2)) \
  _(UINT32,             4,      CT_NUM, CTF_UNSIGNED|CTALIGN(2)) \
  _(INT64,              8,      CT_NUM, CTF_LONG_IF8|CTALIGN(3)) \
  _(UINT64,             8,      CT_NUM, CTF_UNSIGNED|CTF_LONG_IF8|CTALIGN(3)) \
  _(INT128,             16,     CT_NUM, CTALIGN(4)) \
  _(UINT128,            16,     CT_NUM, CTF_UNSIGNED|CTALIGN(4)) \
  _(FLOAT,              4,      CT_NUM, CTF_FP|CTALIGN(2)) \
  _(DOUBLE,             8,      CT_NUM, CTF_FP|CTALIGN(3)) \
  _(COMPLEX_FLOAT,      8,      CT_ARRAY, CTF_COMPLEX|CTALIGN(2)|CTID_FLOAT) \
  _(COMPLEX_DOUBLE,     16,     CT_ARRAY, CTF_COMPLEX|CTALIGN(3)|CTID_DOUBLE) \
  _(P_VOID,     CTSIZE_PTR,     CT_PTR, CTALIGN_PTR|CTID_VOID) \
  _(P_CVOID,    CTSIZE_PTR,     CT_PTR, CTALIGN_PTR|CTID_CVOID) \
  _(P_CCHAR,    CTSIZE_PTR,     CT_PTR, CTALIGN_PTR|CTID_CCHAR) \
  _(P_UINT8,    CTSIZE_PTR,     CT_PTR, CTALIGN_PTR|CTID_UINT8) \
  _(A_CCHAR,            -1,     CT_ARRAY, CTF_CONST|CTALIGN(0)|CTID_CCHAR) \
  _(CTYPEID,            4,      CT_ENUM, CTALIGN(2)|CTID_INT32) \
  // End of type list.
// clang-format on

// Public predefined type IDs.
enum {
#define CTTYIDDEF(id, sz, ct, info) CTID_##id,
	CTTYDEF(CTTYIDDEF)
#undef CTTYIDDEF
	// Predefined typedefs and keywords follow.
	CTID_MAX = 65536
};

// Target-dependent type IDs.
#if LJ_64
#define CTID_INT_PSZ  CTID_INT64
#define CTID_UINT_PSZ CTID_UINT64
#else
#define CTID_INT_PSZ  CTID_INT32
#define CTID_UINT_PSZ CTID_UINT32
#endif

#if LJ_ABI_WIN
#define CTID_WCHAR CTID_UINT16
#else
#define CTID_WCHAR CTID_INT32
#endif

// -- C tokens and keywords ----------------------------------------------------

// C keywords. ORDER CTOK
// clang-format off
#define CKWDEF(_) \
  _(VOID) _(BOOL) _(CHAR) _(INT) _(FP) \
  _(LONG) _(LONGLONG) _(SHORT) _(COMPLEX) _(SIGNED) _(UNSIGNED) \
  _(CONST) _(VOLATILE) _(RESTRICT) _(INLINE) \
  _(TYPEDEF) _(EXTERN) _(STATIC) _(AUTO) _(REGISTER) \
  _(EXTENSION) _(ASM) _(ATTRIBUTE) \
  _(DECLSPEC) _(CCDECL) _(PTRSZ) \
  _(STRUCT) _(UNION) _(ENUM) \
  _(SIZEOF) _(ALIGNOF)
// clang-format on

// C token numbers.
enum {
	CTOK__OFS = 268, // Same numbers as LuaJIT: ffi.typeinfo() shows them.
#define CKWNUM(name) CTOK_##name,
	CKWDEF(CKWNUM)
#undef CKWNUM
		CTOK__MAX
};

// -- C type management --------------------------------------------------------

static LJ_AINLINE CTState *ctype_ctsG(const global_State *g) {
	return mref(g->ctype_state, CTState);
}

// Get C type state.
static LJ_AINLINE CTState *ctype_cts(lua_State *L) {
	CTState *cts = ctype_ctsG(G(L));
	cts->L = L; // Save L for errors and allocations.
	return cts;
}

// Load FFI library on-demand.
static LJ_AINLINE void ctype_loadffi(lua_State *L) {
	if (!ctype_ctsG(G(L))) {
		ptrdiff_t oldtop = savestack(L, L->top);
		luaopen_ffi(L);
		L->top = restorestack(L, oldtop);
	}
}

// Check C type ID for validity when assertions are enabled.
static LJ_AINLINE CTypeID ctype_check(CTState *cts, CTypeID id) {
	UNUSED(cts);
	lj_assertCTS(id > 0 && id < cts->top, "bad CTID %d", id);
	return id;
}

// Get C type for C type ID.
static LJ_AINLINE CType *ctype_get(CTState *cts, CTypeID id) {
	return &cts->tab[ctype_check(cts, id)];
}

// Get C type ID for a C type.
static LJ_AINLINE CTypeID ctype_typeid(const CTState *cts, const CType *ct) {
	return (CTypeID)(ct - cts->tab);
}

// Get child C type.
static LJ_AINLINE CType *ctype_child(CTState *cts, CType *ct) {
	lj_assertCTS(
		!(ctype_isvoid(ct->info) || ctype_isstruct(ct->info) || ctype_isbitfield(ct->info)),
		"ctype %08x has no children", ct->info);
	return ctype_get(cts, ctype_cid(ct->info));
}

// Get raw type for a C type ID.
static LJ_AINLINE CType *ctype_raw(CTState *cts, CTypeID id) {
	CType *ct = ctype_get(cts, id);
	while (ctype_isattrib(ct->info))
		ct = ctype_child(cts, ct);
	return ct;
}

// Get raw type of the child of a C type.
static LJ_AINLINE CType *ctype_rawchild(CTState *cts, CType *ct) {
	do {
		ct = ctype_child(cts, ct);
	} while (ctype_isattrib(ct->info));
	return ct;
}

// Set the name of a C type table element.
static LJ_AINLINE void ctype_setname(CType *ct, GCstr *s) {
	// NOBARRIER: mark string as fixed -- the C type table is never collected.
	fixstring(s);
	setgcref(ct->name, obj2gco(s));
}

LJ_FUNC CTypeID lj_ctype_new(CTState *cts, CType **ctp);
LJ_FUNC CTypeID lj_ctype_intern(CTState *cts, CTInfo info, CTSize size);
LJ_FUNC void lj_ctype_addname(CTState *cts, CType *ct, CTypeID id);
LJ_FUNC CTypeID lj_ctype_getname(CTState *cts, CType **ctp, GCstr *name, uint32_t tmask);
LJ_FUNC CType *lj_ctype_getfieldq(CTState *cts, CType *ct, GCstr *name, CTSize *ofs, CTInfo *qual);

static LJ_AINLINE CType *lj_ctype_getfield(CTState *cts, CType *ct, GCstr *name, CTSize *ofs) {
	return lj_ctype_getfieldq(cts, ct, name, ofs, NULL);
}

LJ_FUNC CType *lj_ctype_rawref(CTState *cts, CTypeID id);
LJ_FUNC CTSize lj_ctype_size(CTState *cts, CTypeID id);
LJ_FUNC CTSize lj_ctype_vlsize(CTState *cts, CType *ct, CTSize nelem);
LJ_FUNC CTInfo lj_ctype_info(CTState *cts, CTypeID id, CTSize *szp);
LJ_FUNC CTInfo lj_ctype_info_raw(CTState *cts, CTypeID id, CTSize *szp);
LJ_FUNC cTValue *lj_ctype_meta(CTState *cts, CTypeID id, MMS mm);
LJ_FUNC GCstr *lj_ctype_repr(lua_State *L, CTypeID id, GCstr *name);
LJ_FUNC GCstr *lj_ctype_repr_int64(lua_State *L, uint64_t n, int isunsigned);
LJ_FUNC GCstr *lj_ctype_repr_complex(lua_State *L, void *sp, CTSize size);
LJ_FUNC CTState *lj_ctype_init(lua_State *L);
LJ_FUNC void lj_ctype_initfin(lua_State *L);
LJ_FUNC void lj_ctype_clearcache(CTState *cts, int all);
LJ_FUNC void lj_ctype_freestate(global_State *g);

#endif
