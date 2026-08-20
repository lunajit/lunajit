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
        if (p->lines && f->pc >= 0 && f->pc < p->numOps && p->lines[f->pc])
            fprintf(stderr, "  at %s:%d:%d\n", p->srcName ? p->srcName : "?",
                    p->lines[f->pc], p->cols[f->pc]);
        else
            fprintf(stderr, "  at %s: (unknown position)\n", p->srcName ? p->srcName : "?");
    }
    profPrint();
    exit(1);
}

void fail(const char *msg) { throwValue(newStr(msg, (uint32_t)strlen(msg))); }
