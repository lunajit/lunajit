/*
** Calls and callbacks with exact signatures for wasm32.
**
** call_indirect traps unless the signature is exactly the one of the callee.
** Thunks and callback entries for the signatures known at build time are
** compiled C code. For any other signature a module with a single function
** is written to memory and the host instantiates it.
*/

#include "lj_ccall_wasm.h"

/* -- Small modules --------------------------------------------------------- */

#if WASM_HASMODULE

#include <emscripten/em_js.h>

EM_JS_DEPS(lj_wasm, "$getEmptyTableSlot,$setWasmTableEntry,$wasmTable,$wasmMemory,$freeTableIndexes");

/* The only host function: instantiate a module and store its function in the
** table at idx, or in a new entry if idx is 0. Without a module it frees the
** entry. Returns 0 if the host does not allow this. The names in the module
** are quoted, because the Closure Compiler renames all others.
*/
EM_JS(uint32_t, lj_wasm_load, (const uint8_t *p, uint32_t n, uint32_t idx), {
  if (!n) {
    setWasmTableEntry(idx, null);
    freeTableIndexes.push(idx);
    return 0;
  }
  try {
    var f = new WebAssembly.Instance(
      new WebAssembly.Module(HEAPU8.slice(p >>> 0, (p >>> 0) + n)),
      { 'e': { 'm': wasmMemory, 't': wasmTable } }).exports['f'];
    idx ||= getEmptyTableSlot();
    setWasmTableEntry(idx, f);
    return idx;
  } catch (e) {
    return 0;
  }
});

#ifdef __EMSCRIPTEN_SHARED_MEMORY__
#define WASM_MEMLIMITS	0x03, 0x00, 0x80, 0x80, 0x04
#else
#define WASM_MEMLIMITS	0x00, 0x00
#endif

#define WASM_MODSIZE	(80 + WASM_MAXARG*10)

static uint8_t *wasm_i32const(uint8_t *p, uint32_t k)
{
  int32_t i = (int32_t)k, n;
  *p++ = 0x41;
  for (n = 0; n < 4; n++, i >>= 7) *p++ = (uint8_t)(i | 0x80);
  *p++ = (uint8_t)(i & 0x7f);
  return p;
}

/* Load or store a value at offset 8*i. */
static uint8_t *wasm_memop(uint8_t *p, int op, int t, int i)
{
  *p++ = (uint8_t)(op + t); *p++ = 2;
  *p++ = (uint8_t)((i << 3) | 0x80); *p++ = (uint8_t)(i >> 4);
  return p;
}

#define WASM_LOAD	0x28
#define WASM_STORE	0x36

static const uint8_t wasm_head[] = {
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x80, 0x00, 0x02  /* Type section. */
};
static const uint8_t wasm_mid[] = {
#define WASM_IMPSIZE	(1+5+sizeof((uint8_t[]){WASM_MEMLIMITS})+5+3)
  0x02, WASM_IMPSIZE, 0x02,
  0x01, 'e', 0x01, 'm', 0x02, WASM_MEMLIMITS,
  0x01, 'e', 0x01, 't', 0x01, 0x70, 0x00, 0x00,
  0x03, 0x02, 0x01, 0x00,  /* Function has type 0. */
  0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00,
  0x0a, 0x80, 0x00, 0x01, 0x80, 0x00, 0x00  /* Code section, no locals. */
};

/* Write a module and load it. Type 0 is the type of the new function, type 1
** is the type of the function it calls.
** ctx == NULL: thunk for calls. Else: callback entry.
*/
static uint32_t wasm_module(WasmSig sig, void *ctx, uint32_t slot, WasmArg *a,
			    uint32_t idx)
{
  uint8_t buf[WASM_MODSIZE], *p, *q, *start;
  int i, k, n = 0, ret = (int)(sig & 7) - 1;
  WasmSig s;
  uint8_t t[WASM_MAXARG];
  for (s = sig >> 3; s > 1; s >>= 2) n++;
  for (s = sig >> 3, i = n; i > 0; s >>= 2) t[--i] = (uint8_t)(s & 3);
  __builtin_memcpy(buf, wasm_head, sizeof(wasm_head));
  p = buf + sizeof(wasm_head);
  for (k = 0; k < 2; k++) {
    *p++ = 0x60;
    if ((k == 0) == (ctx != NULL)) {
      *p++ = (uint8_t)n;
      for (i = 0; i < n; i++) *p++ = (uint8_t)(0x7f - t[i]);
      *p++ = ret >= 0;
      if (ret >= 0) *p++ = (uint8_t)(0x7f - ret);
    } else {
      int m = ctx ? 2 : 3;
      *p++ = (uint8_t)m;
      while (m--) *p++ = 0x7f;
      *p++ = 0;
    }
  }
  i = (int)(p - buf) - 11;
  buf[9] = (uint8_t)(i | 0x80); buf[10] = (uint8_t)(i >> 7);
  __builtin_memcpy(p, wasm_mid, sizeof(wasm_mid));
  p += sizeof(wasm_mid);
  start = p;
  if (ctx) {
    for (i = 0; i < n; i++) {
      p = wasm_i32const(p, (uint32_t)(uintptr_t)a);
      *p++ = 0x20; *p++ = (uint8_t)i;
      p = wasm_memop(p, WASM_STORE, t[i], i);
    }
    p = wasm_i32const(p, (uint32_t)(uintptr_t)ctx);
    p = wasm_i32const(p, slot);
    p = wasm_i32const(p, (uint32_t)(uintptr_t)lj_ccallback_run);
  } else {
    if (ret >= 0) { *p++ = 0x20; *p++ = 2; }
    for (i = 0; i < n; i++) {
      *p++ = 0x20; *p++ = 1;
      p = wasm_memop(p, WASM_LOAD, t[i], i);
    }
    *p++ = 0x20; *p++ = 0;
  }
  *p++ = 0x11; *p++ = 1; *p++ = 0;
  if (ret >= 0) {
    if (ctx) p = wasm_i32const(p, (uint32_t)(uintptr_t)a);
    p = wasm_memop(p, ctx ? WASM_LOAD : WASM_STORE, ret, 0);
  }
  *p++ = 0x0b;
  q = start - 6;  /* Fix up the section size and the body size. */
  i = (int)(p - q) - 2;
  q[0] = (uint8_t)(i | 0x80); q[1] = (uint8_t)(i >> 7);
  i = (int)(p - start) + 1;
  q[3] = (uint8_t)(i | 0x80); q[4] = (uint8_t)(i >> 7);
  return lj_wasm_load(buf, (uint32_t)(p - buf), idx);
}
#endif

/* -- Calls ----------------------------------------------------------------- */

static __attribute__((noinline)) WasmThunk wasm_newthunk(WasmCache *c,
							WasmSig sig)
{
#if WASM_HASMODULE
  uint32_t idx = wasm_module(sig, NULL, 0, NULL, 0);
  if (idx) {
    /* Another signature with the same hash. Its thunk may still be running,
    ** but this only frees the entry in the function table.
    */
    if (c->call) lj_wasm_load(NULL, 0, (uint32_t)(uintptr_t)c->call);
    c->sig = sig;
    c->call = (WasmThunk)(uintptr_t)idx;
    return c->call;
  }
#else
  (void)c; (void)sig;
#endif
  return NULL;
}

/* Call a function. The result replaces the first argument. Returns 0 if there
** is no way to call a function with this signature.
*/
int lj_wasm_call(WasmCache *cache, WasmFunc fn, WasmSig sig, WasmArg *a)
{
  const WasmSigEntry *e = lj_wasm_findsig(sig);
  WasmThunk call;
  if (e) {
    call = e->call;
  } else {
    WasmCache *c = &cache[(sig * UINT64_C(0x9e3779b97f4a7c15)) >> 58];
    call = c->sig == sig ? c->call : wasm_newthunk(c, sig);
    if (!call) return 0;
  }
  call(fn, a, a);
  return 1;
}

/* -- Callbacks ------------------------------------------------------------- */

/* Create an entry which stores the arguments to a and runs the callback. */
WasmFunc lj_wasm_callback(void *cts, uint32_t slot, WasmSig sig, WasmArg *a,
			  WasmFunc reuse)
{
#if WASM_HASMODULE
  return (WasmFunc)(uintptr_t)wasm_module(sig, cts, slot, a,
					  (uint32_t)(uintptr_t)reuse);
#else
  (void)cts; (void)slot; (void)sig; (void)a; (void)reuse;
  return NULL;
#endif
}

void lj_wasm_callback_free(WasmFunc fn)
{
#if WASM_HASMODULE
  lj_wasm_load(NULL, 0, (uint32_t)(uintptr_t)fn);
#else
  (void)fn;
#endif
}
