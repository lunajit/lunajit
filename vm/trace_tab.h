// lj — table helpers for compiled traces (definitions in vm/trace_tab.c).

#pragma once

#include <stdint.h>

#include "lj.h"

Table *traceTabNew(int ahint, int hhint);
Table *traceTabDup(Table *tpl);

Node *traceTabGetRef(Table *t, double k);
Node *traceTabGetRefObj(Table *t, void *k);
Node *traceTabGetRefVal(Table *t, Value k);
Node *traceTabNewKey(Table *t, double k);
Node *traceTabNewKeyObj(Table *t, void *k);
Node *traceTabNewKeyVal(Table *t, Value k);

void traceTabSetNum(Table *t, double k, double v);
void traceTabSetObj(Table *t, double k, void *v);
void traceTabSetVal(Table *t, double k, Value v);
void traceTabCaches(Table *t, void *k);
void traceTabSetListDone(Table *t, int32_t last);

Value *traceIterNext(Table *t, double ctrl);
int traceIterProbeNative(Value *args, int nargs, Value *ret);
