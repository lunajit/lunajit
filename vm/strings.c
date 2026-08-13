#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "strings.h"

// Open-addressing intern table keyed by hash/bytes.
static Str **interned;
static uint32_t internCap, internCount;

static void freeInternTable(void) { free(interned); interned = NULL; internCap = internCount = 0; }

// The intern table keeps every string alive.
static void markInterned(void) {
    for (uint32_t i = 0; i < internCap; i++)
        if (interned[i]) gcMarkObj(interned[i]);
}

Value newStr(const char *s, uint32_t len) {
    if (!internCap && !interned) { gcAtShutdown(freeInternTable); gcAtMark(markInterned); }
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < len; i++) h = (h ^ (uint8_t)s[i]) * 16777619u;

    if (internCount * 2 >= internCap) {
        uint32_t cap = internCap ? internCap * 2 : 256;
        Str **tbl = calloc(cap, sizeof(Str *));
        if (!tbl) fail("out of memory");
        for (uint32_t i = 0; i < internCap; i++) {
            if (!interned[i]) continue;
            uint32_t j = interned[i]->hash & (cap - 1);
            while (tbl[j]) j = (j + 1) & (cap - 1);
            tbl[j] = interned[i];
        }
        free(interned);
        interned = tbl;
        internCap = cap;
    }

    uint32_t i = h & (internCap - 1);
    while (interned[i]) {
        Str *e = interned[i];
        if (e->hash == h && e->len == len && !memcmp(e->data, s, len)) return obj(e);
        i = (i + 1) & (internCap - 1);
    }

    Str *s2 = gcAlloc(sizeof(Str) + (len < sizeof(s2->small) ? len + 1 : 0), O_STR);
    s2->len = len;
    s2->hash = h;
    if (len < sizeof(s2->small)) {
        // Short strings keep their bytes in the object; long strings malloc.
        s2->data = s2->small;
    } else {
        s2->data = malloc(len + 1);
        if (!s2->data) fail("out of memory");
    }
    memcpy(s2->data, s, len);
    s2->data[len] = 0;
    interned[i] = s2;
    internCount++;
    return obj(s2);
}

Value str(const char *s) { return newStr(s, (uint32_t)strlen(s)); }
