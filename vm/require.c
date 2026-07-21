/*
 * require.c — Module system implementation.
 *
 * Simple lookup table + cache. No filesystem access.
 * Module bytecodes are embedded at compile time via the build script.
 */
#include "require.h"
#include "loader.h"
#include "string.h"
#include "table.h"

#include <string.h>
#include <stdio.h>

/* Module registry (set at init) */
static const LjModule *g_modules = NULL;
static int g_num_modules = 0;

/* The VM (needed to execute modules) */
static LjVM *g_vm = NULL;

/* Cache: module name -> returned value */
static LjTable *g_cache = NULL;

void lj_require_init(LjVM *vm, const LjModule *modules, int num_modules) {
    g_vm = vm;
    g_modules = modules;
    g_num_modules = num_modules;
    g_cache = lj_tab_new();
}

LjValue lj_require_fn(int nargs, LjValue *args) {
    if (nargs < 1 || !lj_is_string(args[0])) {
        lj_vm_error(g_vm, "require: expected string argument");
        return lj_nil();
    }

    LjString *name = lj_as_string(args[0]);
    const char *name_cstr = lj_str_data(name);

    /* Check cache first */
    LjValue cached = lj_tab_rawget_str(g_cache, name);
    if (!lj_is_nil(cached)) {
        return cached;
    }

    /* Find module in registry */
    const LjModule *mod = NULL;
    for (int i = 0; i < g_num_modules; i++) {
        if (strcmp(g_modules[i].name, name_cstr) == 0) {
            mod = &g_modules[i];
            break;
        }
    }

    if (!mod) {
        lj_vm_error(g_vm, "module '%s' not found", name_cstr);
        return lj_nil();
    }

    /* Pre-cache with `true` to handle circular requires */
    lj_tab_set_str(g_cache, name, lj_bool(true));

    /* Load and execute the module */
    const char *err = NULL;
    LjProto *proto = lj_load(mod->bytecode, mod->bytecode_len, &err);
    if (!proto) {
        lj_vm_error(g_vm, "require: failed to load '%s': %s", name_cstr, err);
        return lj_nil();
    }

    LjValue result = lj_vm_exec(g_vm, proto);

    /* Cache the real result */
    if (lj_is_nil(result)) {
        /* Lua convention: if a module returns nil, cache `true` */
        lj_tab_set_str(g_cache, name, lj_bool(true));
    } else {
        lj_tab_set_str(g_cache, name, result);
    }

    return lj_is_nil(result) ? lj_bool(true) : result;
}
