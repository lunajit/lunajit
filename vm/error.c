#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "convert.h"
#include "error.h"
#include "gc.h"
#include "prof.h"
#include "strings.h"

jmp_buf *errJmp;
Value errValue = NIL;
ErrFrame *errTop;

void throwValue(Value v) {
    if (errJmp) { errValue = v; longjmp(*errJmp, 1); }
    fputs("lj: ", stderr);
    writeValue(stderr, v);
    fputc('\n', stderr);
    // Uncaught: report where, walking the interpreted frames inside out.
    // The thrown value itself stays untouched, so pcall-visible messages
    // are byte-exact.
    if (errTop) fputs("stack traceback:\n", stderr);
    for (ErrFrame *f = errTop; f; f = f->prev) {
        Proto *p = f->cl->proto;
        // The frame stores the code pointer; the line table is indexed by op
        // number, so convert here -- once per frame in the report, instead of
        // at every interpreted op.
        int pc = f->ip ? (int)((f->ip - p->code) / 4) : -1;
        if (p->lines && pc >= 0 && pc < p->numOps && p->lines[pc])
            fprintf(stderr, "  at %s:%d:%d\n", p->srcName ? p->srcName : "?",
                    p->lines[pc], p->cols[pc]);
        else
            fprintf(stderr, "  at %s: (unknown position)\n", p->srcName ? p->srcName : "?");
    }
    profPrint();
    exit(1);
}

void fail(const char *msg) { throwValue(newStr(msg, (uint32_t)strlen(msg))); }
