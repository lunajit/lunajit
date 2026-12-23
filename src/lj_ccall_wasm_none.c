/*
** Empty tables for wasm32. Only linked if the app does not have generated
** ones (this file is a member of libluajit.a).
*/
#include "lj_ccall_wasm.h"

static const WasmSigEntry none[1] = { { 0, 0, 0, 0 } };
const WasmSigTab lj_wasm_sigtab = { 0, 1, 0, none, 0, 0 };
const WasmLib lj_wasm_lib[1] = { { 0, 0, 0, 0, 0 } };
const WasmSig lj_wasm_symsig[1] = { 0 };
