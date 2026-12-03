"""A small pure-Python PromQL parser for alert-contract-check (the host-sleep checks H1-H8, X6).

It covers binary operators with PromQL precedence (or < and/unless < comparisons < + - < * / % atan2
< ^), on / ignoring / group_left / group_right / bool, aggregations with by or without before or after
their arguments, function calls, selectors with matchers, ranges [d], subqueries [d:s], offset and @,
numbers, durations and strings. Parentheses are dropped (the tree holds the grouping), matchers are
sorted, either quote style is read to the same string value and numbers are floats, so a match on the
tree is a match on the normalized expression. A syntax error raises PromqlSyntax.
"""

import re

AGGREGATIONS = {
    "sum", "min", "max", "avg", "group", "stddev", "stdvar", "count", "count_values",
    "bottomk", "topk", "quantile", "limitk", "limit_ratio",
}  # fmt: skip
COMPARISONS = ("==", "!=", "<=", ">=", "<", ">")
ARITHMETIC = ("+", "-", "*", "/", "%", "atan2", "^")
UNIT_SECONDS = {"ms": 0.001, "s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800, "y": 31536000}


class PromqlSyntax(Exception):
    """The expression is not valid PromQL."""


class Node:
    """kind is num, str, sel, call, agg, bin, unary or sub; the other fields depend on the kind."""

    def __init__(self, kind, **fields):
        self.kind = kind
        self.__dict__.update(fields)

    def __repr__(self):  # pragma: no cover - debugging aid
        return f"Node({self.__dict__})"


def duration_seconds(text):
    total, pos = 0.0, 0
    for match in re.finditer(r"(\d+)(ms|s|m|h|d|w|y)", text):
        if match.start() != pos:
            raise PromqlSyntax(f"bad duration {text!r}")
        total += int(match.group(1)) * UNIT_SECONDS[match.group(2)]
        pos = match.end()
    if pos != len(text) or not text:
        raise PromqlSyntax(f"bad duration {text!r}")
    return total


TOKEN_RE = re.compile(
    r"""
    (?P<ws>\s+|\#[^\n]*)
  | (?P<dur>(?:\d+(?:ms|s|m|h|d|w|y))+)(?![A-Za-z0-9_])
  | (?P<num>0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)
  | (?P<ident>[A-Za-z_][A-Za-z0-9_:]*)
  | (?P<str>"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`)
  | (?P<op>==|!=|<=|>=|=~|!~|[-+*/%^<>=(){}\[\],:@])
    """,
    re.VERBOSE,
)


def unquote(raw):
    if raw[0] == "`":
        return raw[1:-1]
    body, out, i = raw[1:-1], [], 0
    simple = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v", "\\": "\\", '"': '"', "'": "'"}
    while i < len(body):
        ch = body[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        nxt = body[i + 1]
        if nxt in simple:
            out.append(simple[nxt])
            i += 2
        elif nxt == "x":
            out.append(chr(int(body[i + 2 : i + 4], 16)))
            i += 4
        elif nxt == "u":
            out.append(chr(int(body[i + 2 : i + 6], 16)))
            i += 6
        elif nxt == "U":
            out.append(chr(int(body[i + 2 : i + 10], 16)))
            i += 10
        else:
            raise PromqlSyntax(f"bad escape \\{nxt}")
    return "".join(out)


def tokenize(text):
    tokens, pos = [], 0
    while pos < len(text):
        match = TOKEN_RE.match(text, pos)
        if not match:
            raise PromqlSyntax(f"unexpected character {text[pos]!r}")
        pos = match.end()
        kind = match.lastgroup
        if kind == "ws":
            continue
        tokens.append((kind, match.group(kind)))
    tokens.append(("eof", ""))
    return tokens


class Parser:
    def __init__(self, text):
        self.toks = tokenize(text)
        self.i = 0

    # token helpers ---------------------------------------------------
    def peek(self, ahead=0):
        return self.toks[min(self.i + ahead, len(self.toks) - 1)]

    def next(self):
        tok = self.toks[self.i]
        self.i += 1
        return tok

    def is_op(self, text, ahead=0):
        return self.peek(ahead) == ("op", text)

    def is_word(self, word, ahead=0):
        return self.peek(ahead) == ("ident", word)

    def expect_op(self, text):
        if not self.is_op(text):
            raise PromqlSyntax(f"expected {text!r}, got {self.peek()[1]!r}")
        self.i += 1

    # grammar ---------------------------------------------------------
    def parse(self):
        node = self.expr(0)
        if self.peek()[0] != "eof":
            raise PromqlSyntax(f"unexpected {self.peek()[1]!r}")
        return node

    LEVELS = [("or",), ("and", "unless"), COMPARISONS, ("+", "-"), ("*", "/", "%", "atan2"), ("^",)]

    def binop_at(self, level):
        kind, text = self.peek()
        if kind in ("op", "ident") and text in self.LEVELS[level]:
            return text
        return None

    def expr(self, level):
        if level == 5:
            return self.power()
        left = self.expr(level + 1)
        while True:
            op = self.binop_at(level)
            if op is None:
                return left
            self.i += 1
            is_bool, matching = False, None
            if level == 2 and self.is_word("bool"):
                self.i += 1
                is_bool = True
            if self.is_word("on") or self.is_word("ignoring"):
                matching = self.matching()
            right = self.expr(level + 1)
            left = Node("bin", op=op, left=left, right=right, bool=is_bool, matching=matching)

    def labels(self):
        self.expect_op("(")
        out = []
        while not self.is_op(")"):
            kind, text = self.next()
            if kind != "ident":
                raise PromqlSyntax(f"expected a label, got {text!r}")
            out.append(text)
            if self.is_op(","):
                self.i += 1
        self.expect_op(")")
        return tuple(out)

    def matching(self):
        word = self.next()[1]
        labels = self.labels()
        group = None
        if self.is_word("group_left") or self.is_word("group_right"):
            side = self.next()[1]
            extra = self.labels() if self.is_op("(") else ()
            group = (side, extra)
        return {"kind": word, "labels": labels, "group": group}

    def power(self):
        base = self.unary_or_postfix()
        if self.is_op("^"):
            self.i += 1
            right = self.unary()
            return Node("bin", op="^", left=base, right=right, bool=False, matching=None)
        return base

    def unary(self):
        if self.is_op("-") or self.is_op("+"):
            op = self.next()[1]
            return Node("unary", op=op, operand=self.unary())
        return self.power()

    def unary_or_postfix(self):
        if self.is_op("-") or self.is_op("+"):
            op = self.next()[1]
            return Node("unary", op=op, operand=self.unary())
        return self.postfix(self.primary())

    def postfix(self, node):
        while True:
            if self.is_op("["):
                self.i += 1
                kind, text = self.next()
                if kind != "dur":
                    raise PromqlSyntax(f"expected a duration, got {text!r}")
                rng = duration_seconds(text)
                if self.is_op(":"):
                    self.i += 1
                    step = None
                    if self.peek()[0] == "dur":
                        step = duration_seconds(self.next()[1])
                    self.expect_op("]")
                    node = Node("sub", expr=node, range=rng, step=step, offset=None, at=None)
                else:
                    self.expect_op("]")
                    if node.kind != "sel" or node.range is not None:
                        raise PromqlSyntax("a range applies to a vector selector")
                    node.range = rng
            elif self.is_word("offset"):
                self.i += 1
                sign = 1
                if self.is_op("-"):
                    self.i += 1
                    sign = -1
                kind, text = self.next()
                if kind != "dur":
                    raise PromqlSyntax(f"expected a duration after offset, got {text!r}")
                node.offset = sign * duration_seconds(text)
            elif self.is_op("@"):
                self.i += 1
                kind, text = self.next()
                if kind == "ident" and text in ("start", "end"):
                    self.expect_op("(")
                    self.expect_op(")")
                    node.at = text
                elif kind in ("num", "dur"):
                    node.at = text
                elif kind == "op" and text == "-":
                    node.at = "-" + self.next()[1]
                else:
                    raise PromqlSyntax("bad @ modifier")
            else:
                return node

    def args(self):
        self.expect_op("(")
        out = []
        while not self.is_op(")"):
            out.append(self.expr(0))
            if self.is_op(","):
                self.i += 1
            elif not self.is_op(")"):
                raise PromqlSyntax(f"expected ',' or ')', got {self.peek()[1]!r}")
        self.expect_op(")")
        return out

    def grouping(self):
        if self.is_word("by") or self.is_word("without"):
            word = self.next()[1]
            return (word, self.labels())
        return None

    def primary(self):
        kind, text = self.peek()
        if kind == "num":
            self.i += 1
            return Node("num", value=float(int(text, 16)) if text[:2] in ("0x", "0X") else float(text))
        if kind == "dur":
            raise PromqlSyntax(f"a duration {text!r} is not a value here")
        if kind == "str":
            self.i += 1
            return Node("str", value=unquote(text))
        if self.is_op("("):
            self.i += 1
            inner = self.expr(0)
            self.expect_op(")")
            return inner
        if self.is_op("{"):
            return self.selector(None)
        if kind == "ident":
            if text in AGGREGATIONS and (self.is_op("(", 1) or self.is_word("by", 1) or self.is_word("without", 1)):
                self.i += 1
                group = self.grouping()
                args = self.args()
                if group is None:
                    group = self.grouping()
                return Node("agg", op=text, grouping=group, args=args)
            if self.is_op("(", 1):
                self.i += 1
                return Node("call", name=text, args=self.args())
            if text.lower() in ("inf", "nan") and not self.is_op("{", 1):
                self.i += 1
                return Node("num", value=float(text))
            self.i += 1
            return self.selector(text)
        raise PromqlSyntax(f"unexpected {text!r}")

    def selector(self, name):
        matchers = []
        if self.is_op("{"):
            self.i += 1
            while not self.is_op("}"):
                k, label = self.next()
                if k != "ident":
                    raise PromqlSyntax(f"expected a label name, got {label!r}")
                kop, op = self.next()
                if kop != "op" or op not in ("=", "!=", "=~", "!~"):
                    raise PromqlSyntax(f"expected a matcher operator, got {op!r}")
                kv, value = self.next()
                if kv != "str":
                    raise PromqlSyntax(f"expected a string, got {value!r}")
                matchers.append((label, op, unquote(value)))
                if self.is_op(","):
                    self.i += 1
                elif not self.is_op("}"):
                    raise PromqlSyntax(f"expected ',' or '}}', got {self.peek()[1]!r}")
            self.expect_op("}")
        if name is None and not matchers:
            raise PromqlSyntax("empty selector")
        return Node("sel", name=name, matchers=sorted(matchers), range=None, offset=None, at=None)


def parse(text):
    return Parser(text).parse()


# ---------------------------------------------------------------- tree helpers


def children(node):
    k = node.kind
    if k == "bin":
        return [node.left, node.right]
    if k == "unary":
        return [node.operand]
    if k == "call":
        return list(node.args)
    if k == "agg":
        return list(node.args)
    if k == "sub":
        return [node.expr]
    return []


def walk(node):
    yield node
    for child in children(node):
        yield from walk(child)


def is_cmp(node):
    return node.kind == "bin" and node.op in COMPARISONS


def matcher(sel, label):
    """The value of an equality matcher `label="v"` of a selector, or None."""
    for key, op, value in sel.matchers:
        if key == label and op == "=":
            return value
    return None


def sel_name(sel):
    return sel.name if sel.name is not None else matcher(sel, "__name__")


def value_nodes(node, ctx=()):
    """(node, enclosing comparison operators) for every node on the value path.

    The value path goes into each arm of `or`, the left operand of `and` and `unless`, both operands
    of arithmetic and comparisons, and the arguments of aggregations, functions and subqueries; the
    right operand of `and` or `unless` is a filter. ctx lists the comparison operators of which the
    node is part of the LEFT operand.
    """
    yield node, ctx
    if node.kind == "bin":
        if node.op in ("and", "unless"):
            yield from value_nodes(node.left, ctx)
        elif node.op == "or":
            yield from value_nodes(node.left, ctx)
            yield from value_nodes(node.right, ctx)
        elif node.op in COMPARISONS:
            yield from value_nodes(node.left, ctx + (node.op,))
            yield from value_nodes(node.right, ctx)
        else:
            yield from value_nodes(node.left, ctx)
            yield from value_nodes(node.right, ctx)
    else:
        for child in children(node):
            yield from value_nodes(child, ctx)
