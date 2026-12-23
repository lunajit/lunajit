#!/usr/bin/env python3
"""Shrink a program that behaves differently under two binaries.

Usage: reduce.py <program.lua> <candidate> [oracle] [-o out.lua] [-n runs]

The result still differs in exit code, stdout or stderr, addresses aside. Every
step is checked to be repeatable under the oracle. -n runs the candidate that
many times per step, for differences that only show up now and then.

The program is a tree of tokens: brackets and blocks nest. Steps, from coarse
to fine, until none helps: remove runs of statements or list elements, replace a
block or bracket by its contents, replace an expression by a constant, remove
single tokens.
"""
import argparse
import concurrent.futures
import os
import re
import shutil
import sys
import tempfile
import threading

import run as runner

TOKEN = re.compile(rb"""
  \s+ | --\[\[.*?\]\] | --[^\n]* | \[\[.*?\]\] |
  "(?:\\.|[^"\\])*" | '(?:\\.|[^'\\])*' |
  0[xX][0-9a-fA-F.]+(?:[pP][+-]?\d+)?[uUlL]* | (?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?[uUlL]* | \w+ |
  \.\.\. | \.\.=? | ~>>=? | <<=? | >>=? | [=~<>!+\-*/%&|]= | \?[.?] | :: | -> | && | \|\| | .
""", re.X | re.S)
OPEN = {b"(": b")", b"[": b"]", b"{": b"}", b"function": b"end", b"if": b"end", b"do": b"end", b"repeat": b"until"}


def tokenize(text):
    """List of (whitespace before, token)."""
    toks, space = [], b""
    for m in TOKEN.finditer(text):
        t = m.group()
        if t.isspace() or t.startswith(b"--"):
            space += b"\n" if b"\n" in t else b" "
        else:
            toks.append((space, t))
            space = b""
    return toks


def render(toks):
    out, last = [], b"\n"
    for space, t in toks:
        nl = b"\n" in space
        if not nl and not space and last[-1:].isalnum() and t[:1].isalnum():
            space = b" "
        out.append(b"\n" if nl else space[:1])
        out.append(t)
        last = t
    text = b"".join(out)
    return re.sub(rb"\n\s*\n+", b"\n", text).strip() + b"\n"


def matching(toks):
    """Map from the index of each opening token to its closing one, and back."""
    pairs, stack = {}, []
    for i, (_, t) in enumerate(toks):
        if t in OPEN:
            stack.append((OPEN[t], i))
        elif stack and t == stack[-1][0]:
            o = stack.pop()[1]
            pairs[o] = i
            pairs[i] = o
    return pairs


class Reducer:
    def __init__(self, a):
        self.a = a
        self.name = os.path.basename(a.program)
        self.dir = tempfile.mkdtemp(prefix="fuzz-reduce.", dir="/dev/shm" if os.path.isdir("/dev/shm") else None)
        self.pool = concurrent.futures.ThreadPoolExecutor(8)
        self.count, self.lock, self.seen = 0, threading.Lock(), set()

    def result(self, binary, cwd):
        rc, out, err = runner.run(binary, self.name, cwd)
        return rc, runner.ADDRESS.sub(b"ADDR", out), err

    def differs(self, text):
        with self.lock:
            if text in self.seen:
                return False
            self.seen.add(text)
            self.count += 1
            name = os.path.join(self.dir, str(self.count))
        # Keep the file name: its length can matter for the timing of the GC.
        os.mkdir(name)
        with open(os.path.join(name, self.name), "wb") as f:
            f.write(text)
        try:
            ref = self.result(self.a.oracle, name)
            if ref[0] < 0 or ref[0] == 124 or (b"unexpected" in ref[2] or b"expected near" in ref[2]) and not ref[1]:
                return False
            for _ in range(self.a.n):
                got = self.result(self.a.candidate, name)
                if got != ref:
                    if got[0] == 124 and not self.hang:
                        return False
                    # Addresses can change more than their own digits.
                    return self.result(self.a.oracle, name) == ref
            return False
        finally:
            shutil.rmtree(name)

    def attempt(self, toks, edits):
        """Apply the edits (start, end, replacement) that keep the difference.

        They are ordered by position. Several are tried at once; the first that
        works is applied, and the ones that overlap it are dropped."""
        changed, i = False, 0
        edits = sorted(edits, key=lambda e: (-e[0], -(e[1] - e[0])))
        while i < len(edits):
            batch = edits[i:i + 8]
            texts = [toks[:s] + new + toks[e:] for s, e, new in batch]
            good = list(self.pool.map(lambda t: self.differs(render(t)), texts))
            if True in good:
                k = good.index(True)
                s, e, _ = batch[k]
                toks, changed = texts[k], True
                i += k + 1
                # Edits go from the end to the start: earlier ones stay valid,
                # but one around this one has the wrong end now.
                rest = [x for x in edits[i:] if x[1] <= s]
                edits, i = rest, 0
            else:
                i += len(batch)
        return toks, changed

    def lines(self, toks):
        """Runs of whole lines that are balanced: usually statements."""
        starts = [i for i, (sp, _) in enumerate(toks) if i == 0 or b"\n" in sp] + [len(toks)]
        pairs, units, k = matching(toks), [], 0
        depth_end = {}
        while k < len(starts) - 1:
            s, end, m = starts[k], starts[k + 1], k + 1
            j = s
            while j < end:
                if pairs.get(j, -1) > j:
                    while m < len(starts) - 1 and starts[m] <= pairs[j]:
                        m += 1
                    end = starts[m]
                    j = pairs[j]
                j += 1
            units.append((s, end))
            depth_end[s] = end
            k += 1
        return units

    def statements(self, toks):
        changed = False
        size = 64
        while size >= 1:
            units = self.lines(toks)
            top, last = [], 0
            for s, e in units:
                if s >= last:
                    top.append((s, e))
                    last = e
            edits = [(top[i][0], top[min(i + size, len(top)) - 1][1], []) for i in range(0, len(top), size)]
            if size <= 2:  # Inner statements, too.
                edits += [(s, e, []) for s, e in units]
            toks, c = self.attempt(toks, edits)
            changed |= c
            if not c or size > 8:
                size //= 2
        return toks, changed

    def structure(self, toks):
        """Replace blocks and brackets by their contents or a constant, and
        remove list elements."""
        pairs, edits = matching(toks), []
        nil, one = [(b" ", b"nil")], [(b" ", b"1")]
        for o, c in pairs.items():
            if o > c:
                continue
            t = toks[o][1]
            edits.append((o, c + 1, []))
            if t in (b"(", b"{", b"function"):
                edits.append((o, c + 1, nil))
                edits.append((o, c + 1, one))
            body = o + 1
            if t == b"function":
                while body < c and toks[body][1] != b"(":
                    body += 1
                body = pairs.get(body, body) + 1
                # P(pcall(function() BODY end)) becomes BODY.
                s = o
                while s > 0 and b"\n" not in toks[s][0]:
                    s -= 1
                e = c + 1
                while e < len(toks) and b"\n" not in toks[e][0]:
                    e += 1
                edits.append((s, e, toks[body:c]))
                edits.append((o, o, []))
            elif t == b"if":
                while body < c and toks[body][1] != b"then":
                    body += 1
                body += 1
            if t in (b"if", b"do", b"repeat", b"(", b"{"):
                s = o
                if t == b"do":  # The loop header.
                    while s > 0 and toks[s][1] not in (b"for", b"while") and b"\n" not in toks[s][0]:
                        s -= 1
                edits.append((s, c + 1, toks[body:c]))
            if t in (b"(", b"{", b"["):  # A prefix such as f(...) or a.b[...].
                s = o
                while s > 0 and (toks[s - 1][1][:1].isalnum() and toks[s - 1][1] not in (b"return", b"and", b"or", b"not", b"in", b"local", b"then", b"do", b"else")
                                 or toks[s - 1][1] in (b".", b":") or toks[s - 1][1] == b"_"):
                    s -= 1
                if s < o:
                    edits += [(s, c + 1, nil), (s, c + 1, one), (s, c + 1, toks[o + 1:c]), (s, o, [])]
                # Elements between commas.
                start, k = o + 1, o + 1
                while k <= c:
                    if k == c or toks[k][1] in (b",", b";"):
                        edits.append((start, min(k + 1, c), []))
                        if start > o + 1:
                            edits.append((start - 1, k, []))
                        if k > start + 1:
                            edits += [(start, k, nil), (start, k, one)]
                        start = k + 1
                    elif pairs.get(k, -1) > k:
                        k = pairs[k]
                    k += 1
        edits = [e for e in edits if toks[e[0]:e[1]] != e[2]]
        return self.attempt(toks, edits)

    def simplify(self, toks):
        """Shorter names for the same thing, once the helpers are not needed."""
        for a, b in ((b"P", b"print"), (b"F", b"tostring"), (b"S", b"tostring"), (b"I", b"math.floor")):
            text = render([(sp, b if t == a and i + 1 < len(toks) and toks[i + 1][1] in (b"(", b",", b")") else t)
                           for i, (sp, t) in enumerate(toks)])
            if self.differs(text):
                toks = tokenize(text)
        return toks

    def tokens(self, toks):
        changed = False
        for size in (32, 16, 8, 4, 3, 2, 1):
            step = max(size // 2, 1)
            toks, c = self.attempt(toks, [(i, min(i + size, len(toks)), []) for i in range(0, len(toks), step)])
            changed |= c
        return toks, changed

    def reduce(self):
        with open(self.a.program, "rb") as f:
            text = f.read()
        self.hang = False
        if not self.differs(text):
            self.seen.clear()
            self.hang = True
            if not self.differs(text):
                sys.exit("reduce.py: no repeatable difference")
        runner.TIMEOUT = 3
        toks = tokenize(text)
        while True:
            before = len(toks)
            toks, _ = self.statements(toks)
            toks = self.simplify(toks)
            toks, _ = self.structure(toks)
            toks, _ = self.statements(toks)
            if len(toks) < 600:
                toks, _ = self.tokens(toks)
            if self.a.verbose:
                print("%d tokens, %d programs tried" % (len(toks), self.count), file=sys.stderr)
            if len(toks) >= before:
                return render(toks)


def main():
    p = argparse.ArgumentParser(usage=__doc__.split("\n\n")[1])
    p.add_argument("program")
    p.add_argument("candidate")
    p.add_argument("oracle", nargs="?", default=runner.ORACLE)
    p.add_argument("-o", "--output")
    p.add_argument("-n", type=int, default=1)
    p.add_argument("-v", "--verbose", action="store_true")
    a = p.parse_args()
    a.candidate, a.oracle = os.path.realpath(a.candidate), os.path.realpath(a.oracle)
    r = Reducer(a)
    try:
        text = r.reduce()
    finally:
        r.pool.shutdown()
        shutil.rmtree(r.dir, ignore_errors=True)
    if a.output:
        with open(a.output, "wb") as f:
            f.write(text)
    else:
        sys.stdout.buffer.write(text)


if __name__ == "__main__":
    main()
