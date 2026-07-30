#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "convert.h"
#include "error.h"
#include "gc.h"
#include "strings.h"

jmp_buf *errJmp;
Value errValue = NIL;

void throwValue(Value v) {
    if (errJmp) { errValue = v; longjmp(*errJmp, 1); }
    fputs("lj: ", stderr);
    writeValue(stderr, v);
    fputc('\n', stderr);
    exit(1);
}

void fail(const char *msg) { throwValue(newStr(msg, (uint32_t)strlen(msg))); }
