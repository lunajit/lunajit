// lj — hash tables.
//
// Keys are compared bitwise, so -0.0 folds into 0.0 before lookup.  Deleted
// keys (values set back to nil) are reclaimed on rehash, the only time the
// table shrinks its key set.

#pragma once

#include "value.h"

Table *newTable(void);

Value tabGet(Table *t, Value k);           // NIL when absent
void tabSet(Table *t, Value key, Value v);

// Lua's `#` on a table: the length of the sequence starting at 1.
double tabLen(Table *t);

// Internals, shared with the iterator native.
Value normKey(Value k);
Slot *findSlot(Slot *slots, uint32_t cap, Value k);
