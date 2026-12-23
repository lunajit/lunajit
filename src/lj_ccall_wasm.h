/*
** Calls and callbacks with exact signatures for wasm32.
**
** This header does not depend on the VM. The generated file with the symbol
** table and the thunks only includes this header.
*/

#ifndef _LJ_CCALL_WASM_H
#define _LJ_CCALL_WASM_H

#include <stdint.h>
#include <stddef.h>

/*
** A signature is packed into 64 bits. From the lowest bit:
**   3 bits  result: 0 = none, 1 + type
**   2 bits  per argument, last argument first
**   1 bit   end marker, always set
** So a signature is never 0. That's used for "unknown".
*/
typedef uint64_t WasmSig;

/* Value types. Same order as the opcodes for loads and stores. */
enum { WASM_I32, WASM_I64, WASM_F32, WASM_F64 };

#define WASM_MAXARG		30
#define WASM_SIG_NEW		((WasmSig)1)
#define wasm_sig_arg(s, t)	(((s) << 2) | (WasmSig)(t))
#define wasm_sig_done(s, r)	(((s) << 3) | (WasmSig)(r))

/* One argument or result. Always takes 8 bytes. */
typedef union WasmArg { int32_t i; int64_t l; float f; double d; } WasmArg;

typedef void (*WasmFunc)(void);
/* Loads the arguments, calls fn with the exact signature, stores the result. */
typedef void (*WasmThunk)(WasmFunc fn, const WasmArg *a, WasmArg *r);

/* -- Generated at build time of the app ---------------------------------- */

typedef struct WasmSigEntry {
  WasmSig sig;
  WasmThunk call;
  uint16_t cb0, ncb;	/* Range of callback slots with this signature. */
} WasmSigEntry;

/* Hash table of signatures with linear probing and all callback entries.
** There are enough empty entries at the end, so probing never wraps.
*/
typedef struct WasmSigTab {
  uint64_t mul;
  uint32_t shift;
  uint32_t ncb;
  const WasmSigEntry *sig;
  const WasmFunc *cb;
  struct WasmCbOwner *owner;	/* Mutable. One per callback entry. */
} WasmSigTab;

typedef struct WasmCbOwner { void *cts; WasmArg *arg; } WasmCbOwner;

/* A statically linked library. */
typedef struct WasmLib {
  const char *name;	/* Without path, "lib" and extension. NULL = end. */
  const char *names;	/* Zero-terminated names, sorted by strcmp(). */
  void *const *addr;	/* Address of every symbol. */
  const uint16_t *sigidx;  /* Index into lj_wasm_symsig. 0 = data symbol. */
  uint32_t nsym;
} WasmLib;

extern const WasmSigTab lj_wasm_sigtab;
extern const WasmLib lj_wasm_lib[];
extern const WasmSig lj_wasm_symsig[];

/* Used by the generated callback entries. */
extern WasmCbOwner lj_wasm_owner[];
void lj_ccallback_run(void *cts, uint32_t slot);

/* -- Used by lj_ccall.c and lj_ccallback.c -------------------------------- */

/* Signatures without a thunk in the image. One cache per C type state. */
#define WASM_NCACHE	64
typedef struct WasmCache { WasmSig sig; WasmThunk call; } WasmCache;

static inline const WasmSigEntry *lj_wasm_findsig(WasmSig sig)
{
  const WasmSigTab *t = &lj_wasm_sigtab;
  const WasmSigEntry *e = &t->sig[(sig * t->mul) >> t->shift];
  while (e->sig != sig) {
    if (e->sig == 0) return NULL;
    e++;
  }
  return e;
}

int lj_wasm_call(WasmCache *cache, WasmFunc fn, WasmSig sig, WasmArg *a);
WasmFunc lj_wasm_callback(void *cts, uint32_t slot, WasmSig sig, WasmArg *a,
			  WasmFunc reuse);
void lj_wasm_callback_free(WasmFunc fn);

/* Without Emscripten there is no host function to load modules. Then only the
** signatures known at build time work.
*/
#ifndef WASM_HASMODULE
#ifdef __EMSCRIPTEN__
#define WASM_HASMODULE	1
#else
#define WASM_HASMODULE	0
#endif
#endif

#endif
