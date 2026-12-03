"""Host-sleep definitions of alert-contract-check (docs/alert-host-sleep.md): the value path, gated arms,
the largest counter window E, the accepted gate forms, the H2 shape table and the H5 rejected forms.

Everything here works on a promql.Node tree; nothing reads files.
"""

import re

from promql import COMPARISONS, Node, children, is_cmp, matcher, sel_name, value_nodes, walk

# The one table of constants. They assume the 30 second self-scrape of Prometheus.
SCRAPE_SECONDS = 30
G5_WINDOW, G5_MIN = 300, 8  # sum_over_time(up{job="prometheus"}[5m]) >= 8
G60_WINDOW, G60_MIN = 3600, 60
GW_STEP = 60  # the subquery step of GW(W)
COVERAGE_FRACTION = 0.4  # GC(W, N): N >= 0.4 * W / 30s
LONG_FOR = 1800  # a `for` of 30m or more
FOR_SLACK = 300  # G5 opens 5m after a wake
BRIDGE_SECONDS = 900  # a bridge: a window or keepFiringFor of 15m or more
COUNTER_FUNCS = ("increase", "rate", "irate", "delta", "changes", "count_over_time", "sum_over_time")
CLASSES = ("staleness", "rate", "persistent", "event")
WAIVER_KINDS = ("deadline", "self-liveness")
WAIVER_CHECKS = ("H2", "H3", "H4", "H6")
SLEEP_GAP_SECONDS = 420  # H8: the gap of a persistent rule's case is 7m or more


# ---------------------------------------------------------------- small matchers


def is_num(node, value=None):
    return node.kind == "num" and (value is None or node.value == value)


def is_call(node, name):
    return node.kind == "call" and node.name == name


def is_on_empty(node):
    return node.matching is not None and node.matching["kind"] == "on" and not node.matching["labels"]


def is_up_prometheus(sel):
    return sel.kind == "sel" and sel_name(sel) == "up" and matcher(sel, "job") == "prometheus"


def constant_vector(node):
    return is_call(node, "vector") and len(node.args) == 1 and is_num(node.args[0])


def strip_threshold(node):
    """The expression under a top-level `(...) <op> <number>` comparison (the folded refId C threshold)."""
    while is_cmp(node) and node.right.kind == "num":
        node = node.left
    return node


def root_arms(node):
    node = strip_threshold(node)
    if node.kind == "bin" and node.op == "or":
        return root_arms(node.left) + root_arms(node.right)
    return [node]


def selector_names(node):
    return {sel_name(n) for n in walk(node) if n.kind == "sel"} - {None}


# ---------------------------------------------------------------- E


def counter_ranges(node):
    """[(function, seconds)] of every counter-window function, anywhere, over a series other than up."""
    out = []
    for n in walk(node):
        if n.kind == "call" and n.name in COUNTER_FUNCS and n.args:
            arg = n.args[0]
            if arg.kind == "sel" and arg.range is not None and sel_name(arg) != "up":
                out.append((n.name, arg.range))
            elif arg.kind == "sub" and not (arg.expr.kind == "sel" and sel_name(arg.expr) == "up"):
                out.append((n.name, arg.range))
    return out


def largest_window(node):
    return max((seconds for _, seconds in counter_ranges(node)), default=0.0)


def has_counter_window(node):
    return bool(counter_ranges(node))


# ---------------------------------------------------------------- gates


def window_gate(node, func_window, minimum):
    return (
        node.kind == "bin"
        and node.op == ">="
        and is_num(node.right, minimum)
        and is_call(node.left, "sum_over_time")
        and len(node.left.args) == 1
        and node.left.args[0].kind == "sel"
        and is_up_prometheus(node.left.args[0])
        and node.left.args[0].range == func_window
    )


def gate_of(node, how):
    """The accepted gate a node is, as a dict, or None. `how` is "and" or "unless" (how it is attached).

    kind G5, G60, GW (window), GC (window, floor, selector name).
    """
    if how == "and":
        if window_gate(node, G5_WINDOW, G5_MIN):
            return {"kind": "G5"}
        if window_gate(node, G60_WINDOW, G60_MIN):
            return {"kind": "G60"}
        if node.kind == "bin" and node.op == ">=" and is_call(node.left, "min_over_time") and is_num(node.right, G5_MIN):
            sub = node.left.args[0] if len(node.left.args) == 1 else None
            if sub is not None and sub.kind == "sub" and sub.step == GW_STEP:
                inner = sub.expr
                if (
                    inner.kind == "bin"
                    and inner.op == "or"
                    and constant_vector(inner.right)
                    and inner.left.kind == "agg"
                    and inner.left.op == "sum"
                    and len(inner.left.args) == 1
                    and window_gate(
                        Node("bin", op=">=", left=inner.left.args[0], right=Node("num", value=G5_MIN)), G5_WINDOW, G5_MIN
                    )
                ):
                    return {"kind": "GW", "window": sub.range}
        if node.kind == "bin" and node.op == ">=" and is_num(node.right):
            count = node.left
            if is_call(count, "count_over_time") and len(count.args) == 1 and count.args[0].kind == "sel":
                sel = count.args[0]
                if sel.range is not None and sel_name(sel) != "up":
                    return {"kind": "GC", "window": sel.range, "floor": node.right.value, "metric": sel_name(sel)}
    if how == "unless":
        if node.kind == "bin" and node.op == "<" and is_num(node.right):
            agg = node.left
            if agg.kind == "agg" and agg.op == "max" and len(agg.args) == 1 and is_call(agg.args[0], "count_over_time"):
                call = agg.args[0]
                if len(call.args) == 1 and call.args[0].kind == "sel" and call.args[0].range is not None:
                    sel = call.args[0]
                    if sel_name(sel) != "up":
                        return {"kind": "GC", "window": sel.range, "floor": node.right.value, "metric": sel_name(sel)}
    return None


def additive_gate(node):
    """A `+ on() ((vector(1) unless on() (G5)) or vector(0))` node: the gate it carries, or None."""
    if not (node.kind == "bin" and node.op == "+" and is_on_empty(node)):
        return None
    right = node.right
    if not (right.kind == "bin" and right.op == "or" and constant_vector(right.right)):
        return None
    unless = right.left
    if not (
        unless.kind == "bin"
        and unless.op == "unless"
        and is_on_empty(unless)
        and is_call(unless.left, "vector")
        and unless.left.args
        and is_num(unless.left.args[0], 1)
    ):
        return None
    gate = gate_of(unless.right, "and")
    return gate if gate and gate["kind"] == "G5" else None


def arm_gates(arm, metrics):
    """Accepted gates on the left spine of an arm's and/unless/+ chain, or [] when it is not gated.

    metrics is the set of metric names the rule reads: a GC gate must name one of them.
    """
    gates, node = [], arm
    while node.kind == "bin":
        if node.op in ("and", "unless") and is_on_empty(node):
            gate = gate_of(node.right, node.op)
            if gate and (gate["kind"] != "GC" or gate["metric"] in metrics):
                gates.append(gate)
        elif node.op == "+":
            gate = additive_gate(node)
            if gate:
                gates.append(dict(gate, additive=True))
        elif node.op not in ("and", "unless"):
            break
        node = node.left
    return gates


def arm_report(root):
    """[(arm, gates, constant)] for the arms of the expression, with `metrics` read anywhere in it."""
    metrics = selector_names(root)
    out = []
    for arm in root_arms(root):
        out.append((arm, arm_gates(arm, metrics), constant_vector(arm)))
    return out


def coverage_ok(gate):
    return gate["floor"] >= COVERAGE_FRACTION * gate["window"] / SCRAPE_SECONDS


def gate_problem(gate, for_seconds, e_seconds):
    """(code, detail) when the gate is sized wrong for `for`, E or coverage; None when it is right."""
    kind = gate["kind"]
    if kind == "GC" and not coverage_ok(gate):
        need = COVERAGE_FRACTION * gate["window"] / SCRAPE_SECONDS
        return ("H4-GATE-COVERAGE", f"the GC floor {gate['floor']:g} is below {need:g} (0.4 x window / 30s)")
    if for_seconds >= LONG_FOR:
        if kind == "G60":
            return None
        if kind == "GC":
            need = max(e_seconds, 3600)
            if gate["window"] < need:
                return ("H4-GATE-WINDOW", f"GC window {gate['window']:g}s is below max(E, 1h) = {need:g}s")
            return None
        return ("H4-GATE-FOR", f"{kind} closes at every hourly sleep and resets a `for` of 30m or more; use G60 or GC")
    if kind == "G5":
        if e_seconds >= for_seconds + FOR_SLACK:
            return ("H4-GATE-WINDOW", f"G5 with E {e_seconds:g}s needs E < for + 5m ({for_seconds + FOR_SLACK:g}s)")
        return None
    window = {"G60": G60_WINDOW}.get(kind, gate.get("window"))
    if window < e_seconds:
        return ("H4-GATE-WINDOW", f"{kind} window {window:g}s is below E {e_seconds:g}s")
    return None


# ---------------------------------------------------------------- H2 shapes

ALL_CLASSES = set(CLASSES)


def shape_classes(root, rule):
    """(allowed classes, [row names]) for the value path of a rule, by the H2 shape table."""
    allowed, rows = set(ALL_CLASSES), []

    def narrow(name, classes):
        nonlocal allowed
        allowed &= set(classes)
        rows.append(name)

    nodes = list(value_nodes(root))
    stale = (
        rule.get("no_data_state") == "Alerting"
        or any(n.kind == "call" and n.name in ("absent", "absent_over_time") for n, _ in nodes)
        or _up_dead(nodes)
    )
    if stale:
        narrow("absence-or-up", ("staleness",))
    if any(
        n.kind == "bin" and n.op == "-" and is_call(n.left, "time") and any(op in (">", ">=") for op in ctx)
        for n, ctx in nodes
    ):
        narrow("time-minus-stamp", ("staleness",))
    monotonic = set(rule.get("monotonic_ages") or ())
    if any(
        n.kind == "sel"
        and (sel_name(n) or "").endswith("_age_seconds")
        and sel_name(n) not in monotonic
        and any(op in (">", ">=") for op in ctx)
        for n, ctx in nodes
    ):
        narrow("age-seconds", ("staleness",))
    if _dead_man(root):
        narrow("dead-man", ("staleness", "rate"))
    if any(n.kind == "call" and n.name in COUNTER_FUNCS and _counter_arg(n) for n, _ in nodes):
        narrow("counter-window", ("rate", "event"))
    if any(
        n.kind == "bin"
        and n.op == "/"
        and any(_has_counter_value(side) for side in (n.left,))
        and _has_counter_value(n.right)
        for n, _ in nodes
    ):
        narrow("counter-ratio", ("rate",))
    if (rule.get("for_seconds") or 0) >= LONG_FOR:
        narrow("long-for", ("staleness", "rate", "persistent"))
    return allowed, rows


def _counter_arg(call):
    if not call.args:
        return False
    arg = call.args[0]
    if arg.kind == "sel":
        return arg.range is not None and sel_name(arg) != "up"
    return arg.kind == "sub"


def _has_counter_value(node):
    return any(n.kind == "call" and n.name in COUNTER_FUNCS and _counter_arg(n) for n, _ in value_nodes(node))


def _up_dead(nodes):
    for n, _ in nodes:
        if not is_cmp(n):
            continue
        dead = (n.op == "==" and is_num(n.right, 0)) or (n.op == "<" and is_num(n.right, 1))
        if dead and any(
            m.kind == "sel" and sel_name(m) == "up" and matcher(m, "job") not in (None, "prometheus")
            for m, _ in value_nodes(n.left)
        ):
            return True
    return False


def _dead_man(root):
    node = strip_threshold(root)
    while node.kind == "bin":
        if node.op == "unless" and is_cmp(node.right) and node.right.op == ">" and is_num(node.right.right, 0):
            if has_counter_window(node.right.left):
                return True
        if node.op in ("and", "unless", "or"):
            node = node.left
        else:
            break
    return False


# ---------------------------------------------------------------- H5

H5_FULL_WAKE = "host_power full-wake comparison"
H5_PRESENCE = "host_user_presence_state in a gate"
H5_COUNT30 = "count_over_time(up{job=\"prometheus\"}[30m]) > 20"
H5_INSTANT = "instant up{job=\"prometheus\"} == 1"


def rejected_forms(root):
    """The rejected gate forms (H5) found anywhere in one expression."""
    found = []
    for n in walk(root):
        if n.kind != "bin":
            continue
        if n.op == ">":
            wake = [
                s
                for s in walk(n.left)
                if s.kind == "sel" and sel_name(s) == "host_power_last_wake_timestamp_seconds" and matcher(s, "kind") == "full"
            ]
            sleep = [s for s in walk(n.right) if s.kind == "sel" and sel_name(s) == "host_power_last_sleep_timestamp_seconds"]
            if wake and sleep:
                found.append(H5_FULL_WAKE)
            if (
                is_num(n.right, 20)
                and is_call(n.left, "count_over_time")
                and n.left.args
                and n.left.args[0].kind == "sel"
                and is_up_prometheus(n.left.args[0])
                and n.left.args[0].range == 1800
            ):
                found.append(H5_COUNT30)
        if n.op == "==" and is_num(n.right, 1) and is_up_prometheus(n.left) and n.left.range is None:
            found.append(H5_INSTANT)
        if n.op in ("and", "unless") and any(
            s.kind == "sel" and sel_name(s) == "host_user_presence_state" for s in walk(n.right)
        ):
            found.append(H5_PRESENCE)
    return list(dict.fromkeys(found))


# ---------------------------------------------------------------- H6 bridges


def uncovered_selectors(node, covered=False):
    """Selectors on the value path that sit in no range function or subquery of 15m or more."""
    if node.kind == "sel":
        return [] if covered or (node.range is not None and node.range >= BRIDGE_SECONDS) else [node]
    if node.kind == "sub":
        covered = covered or node.range >= BRIDGE_SECONDS
    if node.kind == "bin":
        if node.op in ("and", "unless"):
            kids = [node.left]
        else:
            kids = [node.left, node.right]
    else:
        kids = children(node)
    return [s for kid in kids for s in uncovered_selectors(kid, covered)]


def has_selector(node):
    return any(n.kind == "sel" for n, _ in value_nodes(node))


def reads_up_prometheus(node):
    return any(is_up_prometheus(n) for n in walk(node))


# ---------------------------------------------------------------- H7 causes and counters


def freeze(node):
    """A hashable, structural form of a node (parentheses are not in the tree)."""
    if isinstance(node, Node):
        return (node.kind,) + tuple((k, freeze(v)) for k, v in sorted(node.__dict__.items()) if k != "kind")
    if isinstance(node, (list, tuple)):
        return tuple(freeze(v) for v in node)
    if isinstance(node, dict):
        return tuple(sorted((k, freeze(v)) for k, v in node.items()))
    return node


def has_filter(root, clause):
    """The rule carries `clause` (a parsed `<x> <op> on(..) (<filter>)` node) as a filter somewhere."""
    return any(
        n.kind == "bin" and n.op == clause.op and freeze(n.matching) == freeze(clause.matching) and freeze(n.right) == freeze(clause.right)
        for n in walk(root)
    )


def reads_in_rate(root, metric):
    """Selectors named `metric` inside increase(), rate() or irate()."""
    return any(
        n.kind == "call" and n.name in ("increase", "rate", "irate") and any(s.kind == "sel" and sel_name(s) == metric for s in walk(n))
        for n in walk(root)
    )


# ---------------------------------------------------------------- H8 promtool series


def expand_series(values):
    """A promtool `values` string as a list of booleans, one per step: True when the step has a sample.

    `_` and `_xN` are N missing steps (`_` is one), `stale` is a missing step (a stale marker reads as no
    sample), `V`, `VxN` and `V+DxN` are one and N+1 samples.
    """
    out = []
    for token in str(values).split():
        count = 1
        match = re.match(r"^(.*?)x(\d+)$", token)
        if token.startswith("_"):
            if match:
                count = int(match.group(2))
            out.extend([False] * count)
        elif token.startswith("stale"):
            out.extend([False] * (int(match.group(2)) + 1 if match else 1))
        else:
            out.extend([True] * (int(match.group(2)) + 1 if match else 1))
    return out


def gaps(values, interval):
    """[(start, end, length)] seconds of every run of missing steps; end and length are inf when the run
    reaches the end of the series. length is the number of missing steps times the interval."""
    present = expand_series(values)
    out, i = [], 0
    while i < len(present):
        if present[i]:
            i += 1
            continue
        j = i
        while j < len(present) and not present[j]:
            j += 1
        closed = j < len(present)
        out.append((i * interval, j * interval if closed else float("inf"), (j - i) * interval if closed else float("inf")))
        i = j
    return out


__all__ = ["COMPARISONS"]
