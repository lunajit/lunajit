# Compact unwind tables for x86-64 ELF targets.
# Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
#
# Usage: awk -f ehpack.awk file.s >packed.s
#
# Reads the assembler output of GCC or Clang for a C file. The compiler emits
# one frame description per function and describes every single push and pop.
# But an exception or an error can only pass a function at a call. So this
# script keeps the state at the calls only, sorts the functions by that state
# and emits one frame description for all of them. Every state which is needed
# is still there. No instruction is added, removed or changed.
#
# Functions without any calls are not covered at all. Debuggers and profilers
# get wrong backtraces in the middle of a prologue or epilogue.

function fail(msg) {
  print "ehpack.awk: line " NR ": " msg ": " $0 >"/dev/stderr"
  failed = 1
  exit 1
}

# DWARF register numbers are used by GCC, names are used by Clang.
function regno(r) {
  sub(/,$/, "", r)
  if (r in regnum) return regnum[r]
  if (r !~ /^[0-9]+$/) fail("unknown register")
  return r + 0
}

# The state is a string: CFA register, CFA offset, offset of each saved register.
function getstate(   s, i) {
  s = cfareg " " cfaofs
  for (i = 0; i < 16; i++) s = s " " ((i in saved) ? saved[i] : "-")
  return s
}

function setstate(s,   a, i) {
  split(s, a, " ")
  cfareg = a[1]; cfaofs = a[2]
  for (i = 0; i < 16; i++)
    if (a[i+3] == "-") delete saved[i]; else saved[i] = a[i+3]
}

# Emit the directives to get from the state OLD to the state NEW.
function delta(old, new,   a, b, i, s) {
  split(old, a, " "); split(new, b, " ")
  s = ""
  if (a[1] != b[1])
    s = s "\t.cfi_def_cfa " b[1] ", " b[2] "\n"
  else if (a[2] != b[2])
    s = s "\t.cfi_def_cfa_offset " b[2] "\n"
  for (i = 0; i < 16; i++)
    if (a[i+3] != b[i+3])
      s = s (b[i+3] == "-" ? "\t.cfi_restore " i : \
			     "\t.cfi_offset " i ", " b[i+3]) "\n"
  return s
}

# Sort key: functions which save the same registers must be adjacent.
function sortkey(s,   a, i, k) {
  split(s, a, " ")
  k = a[1]
  for (i = 0; i < 16; i++) k = k " " a[i+3]
  return k sprintf(" %08d", a[2])
}

function add(s) { text = text s "\n" }

BEGIN {
  n = split("rax rdx rcx rbx rsi rdi rbp rsp r8 r9 r10 r11 r12 r13 r14 r15", names, " ")
  for (i = 1; i <= n; i++) regnum["%" names[i]] = i-1
  init = "7 8"
  for (i = 0; i < 16; i++) init = init " -"
  section = startsection = "\t.text"
  nf = 0; inproc = 0; text = ""
}

# All code goes to the same section, since a frame description is contiguous.
$1 == ".section" && $2 ~ /^\.text/ { section = "\t.text"; add(section); next }
# Attributes are only given once by GCC, but the order changes.
$1 == ".section" {
  name = $2; sub(/,.*$/, "", name)
  if ($0 ~ /,/) attr[name] = $0
  else if (name in attr) $0 = attr[name]
}
$1 == ".text" || $1 == ".data" || $1 == ".bss" || $1 == ".section" {
  section = $0; add($0); next
}
$1 ~ /^\.(push|pop|sub)section$/ || $1 == ".previous" { fail("unsupported") }

$1 == ".cfi_startproc" {
  if (section != "\t.text") fail("code is not in the text section")
  inproc = 1; setstate(init); nstack = 0; last = ""; first[nf] = ""
  head[nf] = text; text = ""
  next
}
$1 == ".cfi_endproc" {
  add(".Lehpack" nf ":")
  body[nf] = text; text = ""
  sect[nf] = startsection; startsection = section
  end[nf] = last
  inproc = 0; nf++
  next
}
$1 == ".cfi_sections" { next }
$1 ~ /^\.cfi_/ {
  if (!inproc) fail("directive outside of a function")
  if ($1 == ".cfi_def_cfa_offset") cfaofs = $2 + 0
  else if ($1 == ".cfi_adjust_cfa_offset") cfaofs += $2
  else if ($1 == ".cfi_def_cfa_register") cfareg = regno($2)
  else if ($1 == ".cfi_def_cfa") { cfareg = regno($2); cfaofs = $3 + 0 }
  else if ($1 == ".cfi_offset") saved[regno($2)] = $3 + 0
  else if ($1 == ".cfi_restore") delete saved[regno($2)]
  else if ($1 == ".cfi_remember_state") stack[nstack++] = getstate()
  else if ($1 == ".cfi_restore_state") setstate(stack[--nstack])
  else fail("unsupported")
  next
}

# The state must be right for the return address, i.e. after the call.
inproc && $1 ~ /^call/ {
  s = getstate()
  if (last == "") first[nf] = s
  else if (s != last) text = text delta(last, s)
  last = s
}

# The functions are moved, so the end of a function needs a label.
$1 == ".size" && $3 ~ /^\.-/ {
  name = $2; sub(/,$/, "", name)
  if (name in func_of) { add("\t.size\t" name ", .Lehpack" func_of[name] "-" name); next }
}
$1 == ".type" && $NF ~ /@function$/ {
  name = $2; sub(/,.*$/, "", name); func_of[name] = nf
}

{ add($0) }

END {
  if (failed) exit 1
  tail = text
  # Functions without calls first.
  nk = 0
  for (i = 0; i < nf; i++) {
    if (first[i] == "") printf "%s\n%s%s", sect[i], head[i], body[i]
    else {
      k = sortkey(first[i])
      if (!(k in list)) keys[nk++] = k
      list[k] = list[k] " " i
    }
  }
  for (i = 1; i < nk; i++) {
    k = keys[i]
    for (j = i; j > 0 && keys[j-1] > k; j--) keys[j] = keys[j-1]
    keys[j] = k
  }
  if (nk) {
    print "\t.text\n\t.cfi_startproc"
    state = init
    for (i = 0; i < nk; i++) {
      n = split(list[keys[i]], a, " ")
      for (j = 1; j <= n; j++) {
	f = a[j]
	printf "%s\n%s%s%s", sect[f], head[f], delta(state, first[f]), body[f]
	state = end[f]
      }
    }
    print "\t.text\n\t.cfi_endproc"
  }
  printf "%s\n%s", startsection, tail
}
