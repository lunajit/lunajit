#!/usr/bin/env python3
"""A small unifdef-like conditional resolver for C source files.

Usage: unifdef.py [-D NAME=VALUE]... FILE...

Only conditionals whose expressions mention a NAME given with -D are
resolved/simplified. Unknown identifiers are kept symbolically.
"""
import os
import re
import sys

# ---------- expression parser ----------

TOKEN_RE = re.compile(r"""
    \s*(?:
      (?P<num>0[xX][0-9a-fA-F]+[uUlL]*|0[bB][01]+[uUlL]*|\d+[uUlL]*)
    | (?P<ident>[A-Za-z_][A-Za-z0-9_]*)
    | (?P<char>'(?:\\.|[^'\\])*')
    | (?P<op>\|\||&&|==|!=|<=|>=|<<|>>|[()!~+\-*/%<>&|^?:,])
    )""", re.VERBOSE)


class ParseError(Exception):
    pass


class Node:
    pass


class Const(Node):
    def __init__(self, v):
        self.v = int(v)
    def __repr__(self):
        return str(self.v)


class Sym(Node):
    def __init__(self, name):
        self.name = name
    def __repr__(self):
        return self.name


class Defined(Node):
    def __init__(self, name):
        self.name = name
    def __repr__(self):
        return "defined(%s)" % self.name


class Unary(Node):
    def __init__(self, op, x):
        self.op, self.x = op, x
    def __repr__(self):
        return "%s%s" % (self.op, fmt(self.x, prec_unary(self.op)))


class Binary(Node):
    def __init__(self, op, a, b):
        self.op, self.a, self.b = op, a, b
    def __repr__(self):
        p = PREC[self.op]
        return "%s %s %s" % (fmt(self.a, p), self.op, fmt(self.b, p + 1))


def prec_unary(op):
    return 14


PREC = {
    "||": 1, "&&": 2, "|": 3, "^": 4, "&": 5,
    "==": 6, "!=": 6, "<": 7, ">": 7, "<=": 7, ">=": 7,
    "<<": 8, ">>": 8, "+": 9, "-": 9, "*": 10, "/": 10, "%": 10,
}


def fmt_node(n, parent_prec=0):
    if isinstance(n, Const):
        return str(n.v)
    if isinstance(n, Sym):
        return n.name
    if isinstance(n, Defined):
        return "defined(%s)" % n.name
    if isinstance(n, Unary):
        if n.op == "defined":
            return n.__repr__()
        return "(%s%s)" % (n.op, fmt_node(n.x, 14))
    if isinstance(n, Binary):
        p = PREC[n.op]
        s = "%s %s %s" % (fmt_node(n.a, p), n.op, fmt_node(n.b, p + 1))
        return "(%s)" % s if p < parent_prec else s
    return str(n)


fmt = fmt_node


class Parser:
    def __init__(self, text):
        self.toks = []
        pos = 0
        while pos < len(text):
            m = TOKEN_RE.match(text, pos)
            if not m:
                if text[pos:].strip() == "":
                    break
                raise ParseError("bad token at %r" % text[pos:])
            if m.group("num") is not None:
                tok = ("num", m.group("num"))
            elif m.group("ident") is not None:
                tok = ("ident", m.group("ident"))
            elif m.group("char") is not None:
                tok = ("char", m.group("char"))
            else:
                tok = ("op", m.group("op"))
            self.toks.append(tok)
            pos = m.end()
        self.i = 0

    def peek(self):
        return self.toks[self.i] if self.i < len(self.toks) else None

    def take(self):
        t = self.peek()
        if t is None:
            raise ParseError("unexpected end")
        self.i += 1
        return t

    def expect_op(self, op):
        t = self.take()
        if t != ("op", op):
            raise ParseError("expected %r, got %r" % (op, t))

    def parse(self):
        n = self.parse_binary(1)
        if self.peek() is not None:
            raise ParseError("trailing tokens: %r" % (self.toks[self.i:],))
        return n

    def parse_binary(self, minprec):
        left = self.parse_unary()
        while True:
            t = self.peek()
            if not t or t[0] != "op" or t[1] not in PREC:
                break
            p = PREC[t[1]]
            if p < minprec:
                break
            op = self.take()[1]
            right = self.parse_binary(p + 1)
            left = Binary(op, left, right)
        return left

    def parse_unary(self):
        t = self.peek()
        if t == ("op", "!"):
            self.take()
            return Unary("!", self.parse_unary())
        if t == ("op", "~"):
            self.take()
            return Unary("~", self.parse_unary())
        if t == ("op", "-"):
            self.take()
            return Unary("-", self.parse_unary())
        if t == ("op", "+"):
            self.take()
            return Unary("+", self.parse_unary())
        if t == ("ident", "defined"):
            self.take()
            t2 = self.peek()
            if t2 == ("op", "("):
                self.take()
                name = self.take()
                if name[0] != "ident":
                    raise ParseError("expected identifier after defined(")
                self.expect_op(")")
            else:
                name = self.take()
                if name[0] != "ident":
                    raise ParseError("expected identifier after defined")
            return Defined(name[1])
        if t == ("op", "("):
            self.take()
            n = self.parse_binary(1)
            self.expect_op(")")
            return n
        if t and t[0] == "num":
            self.take()
            s = t[1].rstrip("uUlL")
            return Const(int(s, 0))
        if t and t[0] == "ident":
            self.take()
            return Sym(t[1])
        if t and t[0] == "char":
            self.take()
            # not expected in LuaJIT conditions
            raise ParseError("char constant unsupported")
        raise ParseError("unexpected token %r" % (t,))


def const_bin(op, a, b):
    if op == "||":
        return 1 if (a or b) else 0
    if op == "&&":
        return 1 if (a and b) else 0
    if op == "|": return a | b
    if op == "^": return a ^ b
    if op == "&": return a & b
    if op == "==": return int(a == b)
    if op == "!=": return int(a != b)
    if op == "<": return int(a < b)
    if op == ">": return int(a > b)
    if op == "<=": return int(a <= b)
    if op == ">=": return int(a >= b)
    if op == "<<": return a << b
    if op == ">>": return a >> b
    if op == "+": return a + b
    if op == "-": return a - b
    if op == "*": return a * b
    if op == "/": return int(a / b)
    if op == "%": return a % b
    raise ParseError("unknown op " + op)


def simplify(n, defines):
    if isinstance(n, Const):
        return n
    if isinstance(n, Sym):
        if n.name in defines:
            return Const(defines[n.name])
        return n
    if isinstance(n, Defined):
        if n.name in defines:
            return Const(1)
        return n
    if isinstance(n, Unary):
        if n.op == "!":
            x = simplify(n.x, defines)
            if isinstance(x, Const):
                return Const(0 if x.v else 1)
            return Unary("!", x)
        x = simplify(n.x, defines)
        if isinstance(x, Const):
            if n.op == "-": return Const(-x.v)
            if n.op == "+": return Const(x.v)
            if n.op == "~": return Const(~x.v)
        return Unary(n.op, x)
    if isinstance(n, Binary):
        # Simplify children, but short-circuit logic first.
        if n.op == "&&":
            a = simplify(n.a, defines)
            if isinstance(a, Const):
                if a.v == 0:
                    return Const(0)
                return simplify(n.b, defines)
            b = simplify(n.b, defines)
            if isinstance(b, Const):
                if b.v == 0:
                    return Const(0)
                if b.v != 0:
                    return a
            return Binary("&&", a, b)
        if n.op == "||":
            a = simplify(n.a, defines)
            if isinstance(a, Const):
                if a.v != 0:
                    return Const(1)
                return simplify(n.b, defines)
            b = simplify(n.b, defines)
            if isinstance(b, Const):
                if b.v != 0:
                    return Const(1)
                if b.v == 0:
                    return a
            return Binary("||", a, b)
        a = simplify(n.a, defines)
        b = simplify(n.b, defines)
        if isinstance(a, Const) and isinstance(b, Const):
            return Const(const_bin(n.op, a.v, b.v))
        return Binary(n.op, a, b)
    raise ParseError("bad node")


# ---------- file parser ----------

class Group:
    def __init__(self, raw):
        self.branches = []   # list of dict(kind, cond, raw, nodes)
        self.else_ = None    # dict(raw, nodes)
        self.end_raw = raw

    def current_nodes(self):
        if self.else_ is not None:
            return self.else_["nodes"]
        if self.branches:
            return self.branches[-1]["nodes"]
        raise ParseError("no branch")


def parse_file(text):
    lines = text.splitlines(True)
    root = []
    stack = []
    cur = root
    for line in lines:
        m = re.match(r"^(\s*)#\s*(if|ifdef|ifndef|elif|else|endif)\b(.*?)(\r?\n)?$", line)
        if not m:
            cur.append(("text", line))
            continue
        indent, kw, rest, nl = m.group(1), m.group(2), m.group(3), m.group(4) or ""
        if kw in ("if", "ifdef", "ifndef"):
            if kw == "if":
                cond = rest.strip()
            elif kw == "ifdef":
                cond = "defined(%s)" % rest.strip()
            else:
                cond = "!defined(%s)" % rest.strip()
            g = Group(line)
            g.branches.append({"kind": kw, "cond": cond, "raw": line, "nodes": []})
            # temporarily attach group as a node in cur via wrapper
            wrapper = ("group", g)
            cur.append(wrapper)
            stack.append((g, wrapper))
            cur = g.branches[0]["nodes"]
        elif kw == "elif":
            if not stack:
                raise ParseError("elif without if: " + line)
            g, _ = stack[-1]
            g.branches.append({"kind": "elif", "cond": rest.strip(), "raw": line, "nodes": []})
            cur = g.branches[-1]["nodes"]
        elif kw == "else":
            if not stack:
                raise ParseError("else without if: " + line)
            g, _ = stack[-1]
            g.else_ = {"raw": line, "nodes": []}
            cur = g.else_["nodes"]
        elif kw == "endif":
            if not stack:
                raise ParseError("endif without if: " + line)
            g, _ = stack.pop()
            g.end_raw = line
            cur = g.else_["nodes"] if g.else_ is not None else (
                g.branches[-1]["nodes"] if g.branches else cur)
            # restore parent container: stack top's current branch nodes, else root
            if stack:
                pg, _ = stack[-1]
                if pg.else_ is not None:
                    cur = pg.else_["nodes"]
                else:
                    cur = pg.branches[-1]["nodes"]
            else:
                cur = root
    if stack:
        raise ParseError("unterminated conditional")
    return root


# ---------- transformation ----------

class Transformer:
    def __init__(self, defines):
        self.defines = defines

    def mentions_define(self, text):
        for name in self.defines:
            if re.search(r"\b%s\b" % re.escape(name), text):
                return True
        return False

    def eval_cond(self, cond, raw):
        # returns ("const", bool) or ("expr", simplified_text, changed)
        if not self.mentions_define(raw):
            return ("expr", cond, False)
        node = Parser(cond).parse()
        s = simplify(node, self.defines)
        if isinstance(s, Const):
            return ("const", bool(s.v))
        new_text = fmt_node(s, 0)
        # preserve original spacing when expression is semantically identical?
        changed = self._normalize(new_text) != self._normalize(cond)
        return ("expr", new_text, changed)

    @staticmethod
    def _normalize(s):
        return re.sub(r"\s+", "", s)

    def transform_nodes(self, nodes):
        out = []
        for typ, val in nodes:
            if typ == "text":
                out.append(val)
            elif typ == "group":
                out.extend(self.transform_group(val))
        return out

    def transform_group(self, g):
        kept = []  # list of dict(kind, cond_text, raw, nodes, changed, orig_kind)
        unconditional = None
        selected_always = False
        for b in g.branches:
            if selected_always:
                break
            r = self.eval_cond(b["cond"], b["raw"])
            if r[0] == "const":
                if r[1]:
                    nodes = self.transform_nodes(b["nodes"])
                    if kept:
                        # becomes else branch
                        kept.append({"kind": "else", "raw": None, "nodes": nodes})
                        unconditional = None
                        selected_always = True
                    else:
                        unconditional = nodes
                        selected_always = True
                # else drop branch
            else:
                kind, text, changed = r
                nodes = self.transform_nodes(b["nodes"])
                kept.append({"kind": b["kind"], "cond": text,
                             "raw": b["raw"], "nodes": nodes, "changed": changed})
        else_present = False
        if not selected_always and g.else_ is not None:
            enodes = self.transform_nodes(g.else_["nodes"])
            if kept:
                kept.append({"kind": "else", "raw": g.else_["raw"], "nodes": enodes})
                else_present = True
            else:
                return enodes

        if selected_always and not kept:
            return unconditional if unconditional is not None else []
        if selected_always:
            # kept has symbolic branches followed by else (from const-true branch)
            # fall through emit group
            pass
        if not kept:
            return []

        # emit group; first kept branch must be #if. If it's originally an elif
        # or its text changed, regenerate line.
        out = []
        for i, b in enumerate(kept):
            if i == 0:
                if b["kind"] == "else":
                    out.extend(b["nodes"])
                    continue
                if b["kind"] in ("if", "ifdef", "ifndef") and not b.get("changed", False):
                    out.append(b["raw"])
                else:
                    out.append(self.make_directive(b, "if"))
                out.extend(b["nodes"])
            elif b["kind"] == "else":
                if b.get("raw"):
                    out.append(b["raw"])
                else:
                    out.append(self.indent_of(kept[0]) + "#else\n")
                out.extend(b["nodes"])
            else:
                if b["kind"] == "elif" and not b.get("changed", False):
                    out.append(b["raw"])
                else:
                    out.append(self.make_directive(b, "elif"))
                out.extend(b["nodes"])
        out.append(g.end_raw)
        return out

    @staticmethod
    def indent_of(b):
        raw = b.get("raw") or ""
        m = re.match(r"^(\s*)", raw)
        return m.group(1) if m else ""

    def make_directive(self, b, kw):
        indent = self.indent_of(b)
        nl = "\n"
        if b.get("raw"):
            m = re.match(r".*?(\r?\n)$", b["raw"])
            if m:
                nl = m.group(1)
        return "%s#%s %s%s" % (indent, kw, b["cond"], nl)


def main(argv):
    defines = {}
    files = []
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == "-D":
            i += 1
            kv = argv[i]
            if "=" in kv:
                k, v = kv.split("=", 1)
                defines[k] = int(v, 0)
            else:
                defines[kv] = 1
        elif a.startswith("-D"):
            kv = a[2:]
            if "=" in kv:
                k, v = kv.split("=", 1)
                defines[k] = int(v, 0)
            else:
                defines[kv] = 1
        else:
            files.append(a)
        i += 1
    if not files:
        print(__doc__, file=sys.stderr)
        return 2
    tr = Transformer(defines)
    rc = 0
    for path in files:
        if os.path.isdir(path):
            continue
        with open(path, "r", encoding="utf-8", errors="surrogateescape") as fp:
            text = fp.read()
        try:
            nodes = parse_file(text)
            out = "".join(tr.transform_nodes(nodes))
        except Exception as e:
            print("unifdef: %s: %s" % (path, e), file=sys.stderr)
            rc = 1
            continue
        if out != text:
            with open(path, "w", encoding="utf-8", errors="surrogateescape") as fp:
                fp.write(out)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
