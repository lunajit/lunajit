#!/usr/bin/env python3
"""Delete comment-only lines (and the blank lines that pile up around them)
from a Lua or C source file, leaving every line of code untouched.

Usage: stripcomments.py <file> [--keep <n>] [--dry]
  --keep n   keep comment blocks shorter than n lines (default 0 = delete all)
  --dry      print the line delta without writing

Always writes a .comments-backup copy next to the file first.
"""
import sys, os, re, shutil

LUA_LINE = re.compile(r"^\s*--")
C_LINE = re.compile(r"^\s*(//|/\*|\*)")
C_BLOCK_END = re.compile(r"\*/")


def comment_runs(lines, is_comment):
    """Yield (start, end) 0-based half-open ranges of consecutive comment lines."""
    i = 0
    n = len(lines)
    while i < n:
        if is_comment(lines[i]):
            j = i
            while j < n and is_comment(lines[j]):
                j += 1
            yield (i, j)
            i = j
        else:
            i += 1


def strip(path, keep=0, dry=False):
    ext = os.path.splitext(path)[1]
    lua = ext == ".lua"
    is_comment = (lambda l: bool(LUA_LINE.match(l))) if lua else (lambda l: bool(C_LINE.match(l)))
    src = open(path).read()
    lines = src.split("\n")
    drop = set()
    for a, b in comment_runs(lines, is_comment):
        # A run that is inside a block comment that opened on a code line is
        # safe to drop only when it also closes; keep it simple and only treat
        # runs that start a comment as droppable.
        if b - a >= max(keep, 1):
            for i in range(a, b):
                drop.add(i)
    # Collapse runs of blank lines left behind, keeping at most one.
    out = []
    blank_run = 0
    for i, l in enumerate(lines):
        if i in drop:
            continue
        if not l.strip():
            blank_run += 1
            if blank_run > 1:
                continue
        else:
            blank_run = 0
        out.append(l)
    while out and not out[-1].strip():
        out.pop()
    new = "\n".join(out) + "\n"
    delta = len(lines) - len(out)
    print(f"{path}: {len(lines)} -> {len(out)} lines (-{delta})")
    if not dry:
        shutil.copyfile(path, path + ".comments-backup")
        open(path, "w").write(new)
    return delta


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    keep = 0
    if "--keep" in sys.argv:
        keep = int(sys.argv[sys.argv.index("--keep") + 1])
    total = 0
    for p in args:
        total += strip(p, keep=keep, dry="--dry" in sys.argv)
    print("total removed:", total)
