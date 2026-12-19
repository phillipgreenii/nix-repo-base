"""alert-contract-check: the alert contract checks C1-C8, X1-X5 and the shared log-rule harness.

    alert-contract-check <id> --config <file> [--root <dir>]
    alert-contract-check log-rules <rules.yaml> <fixtures-dir>
    alert-contract-check log-rules --self-test

    alert-contract-check promql-cases <cases.json>
    alert-contract-check --suggest --config <file> [--root <dir>]

<id> is one of c1 .. c8, h1 .. h8, sleep (H1-H8), x1, x2, x3, x5, x6. Exit 0 pass (nothing printed), 1 at least one failure,
2 usage error, unreadable input or a missing tool. Every failure is one stderr line
"<CODE> <subject>: <detail>". The contract is docs/alert-runbooks.md.
"""

import hashlib
import json
import math
import operator
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from datetime import datetime
from concurrent.futures import ThreadPoolExecutor

try:
    import yaml
except ImportError:  # pragma: no cover
    print("alert-contract-check: python yaml module is missing", file=sys.stderr)
    sys.exit(2)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import promql  # noqa: E402  (installed beside this script)
import sleep_rules as sl  # noqa: E402

UID_RE = re.compile(r"^[a-z0-9-]{1,40}$")
INHIBITED_RE = re.compile(r"^[a-z0-9-]+(,[a-z0-9-]+)*$")
APP_KEY_RE = re.compile(r"^[a-z0-9-]+$")
REQUIRED_HEADINGS = ["What it means", "Where to check", "Possible causes", "Resolution"]
GRAFANA_ONLY_LABELS = {"grafana_folder", "datasource_uid", "ref_id"}
OPS = {
    "<": operator.lt,
    "<=": operator.le,
    ">": operator.gt,
    ">=": operator.ge,
    "==": operator.eq,
    "!=": operator.ne,
}
OP_RE = r"(<=|>=|==|!=|<|>)"
WIN_RE = r"\d+[smhdw]"


class Usage(Exception):
    """Usage error, unreadable input or missing tool: exit status 2."""


class Failures:
    def __init__(self):
        self.items = []

    def add(self, code, subject, detail):
        self.items.append((code, subject, detail))

    def emit(self):
        for code, subject, detail in self.items:
            print(f"{code} {subject}: {detail}", file=sys.stderr)
        return 1 if self.items else 0


# ---------------------------------------------------------------- helpers


def need_tool(name):
    if shutil.which(name) is None:
        raise Usage(f"{name} is not on PATH")


def run_tool(argv, cwd=None):
    need_tool(argv[0])
    env = dict(os.environ)
    env["HOME"] = os.environ.get("TMPDIR", "/tmp")
    proc = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, check=False)
    text = (proc.stderr + proc.stdout).strip().splitlines()
    return proc.returncode, (text[0] if text else "no output")


def worker_count():
    """Parallel subprocess slots: the build's core count (NIX_BUILD_CORES, 0 meaning all), 2 to 8."""
    try:
        cores = int(os.environ.get("NIX_BUILD_CORES") or 0)
    except ValueError:
        cores = 0
    return max(2, min(8, cores or os.cpu_count() or 2))


def pmap(label, fn, items):
    """[fn(item)] in item order, run on a bounded thread pool (the work is subprocess-bound).

    Prints one progress line per finished item on stdout, so a long check under host load keeps
    producing output; an exception from fn is raised when its result is collected."""
    items = list(items)
    if not items:
        return []
    done = [0]

    def run(item):
        result = fn(item)
        done[0] += 1
        print(f"alert-contract-check: {label} {done[0]}/{len(items)} done", flush=True)
        return result

    with ThreadPoolExecutor(max_workers=worker_count()) as pool:
        futures = [pool.submit(run, item) for item in items]
        return [f.result() for f in futures]


def read_text(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except OSError as err:
        raise Usage(f"cannot read {path}: {err.strerror}") from err


def load_yaml(path):
    try:
        doc = yaml.safe_load(read_text(path))
    except yaml.YAMLError as err:
        raise Usage(f"cannot parse {path}: {err}") from err
    return doc if doc is not None else {}


def load_json(path):
    try:
        return json.loads(read_text(path))
    except ValueError as err:
        raise Usage(f"cannot parse {path}: {err}") from err


def parse_duration(value):
    """Seconds of a Prometheus duration; None for an absent value."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value)
    text = str(value).strip()
    if text in ("", "0"):
        return 0.0
    units = {"ms": 0.001, "s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800, "y": 31536000}
    total, pos = 0.0, 0
    for match in re.finditer(r"(\d+)(ms|s|m|h|d|w|y)", text):
        if match.start() != pos:
            return None
        total += int(match.group(1)) * units[match.group(2)]
        pos = match.end()
    return total if pos == len(text) else None


def dur_eq(a, b):
    return (parse_duration(a) or 0.0) == (parse_duration(b) or 0.0)


def squash(text):
    return re.sub(r"\s+", "", str(text))


def sha256(path):
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


# ---------------------------------------------------------------- config


class Config:
    def __init__(self, path, root):
        raw = load_json(path)
        self.raw = raw
        self.root = root

        def res(value):
            if value is None:
                return None
            if root and not os.path.isabs(value):
                return os.path.normpath(os.path.join(root, value))
            return value

        def reslist(key):
            return [res(v) for v in raw.get(key) or []]

        self.repo = raw.get("repo", "repo")
        self.prom_files = reslist("prometheusRuleFiles")
        self.loki_files = reslist("lokiRuleFiles")
        self.grafana_files = reslist("grafanaRuleFiles")
        self.grafana_delete_files = reslist("grafanaDeleteFiles")
        self.monotonic_ages = list(raw.get("monotonicAges") or [])
        self.waiver_ceiling = int(raw.get("waiverCeiling") or 0)
        self.test_roots = reslist("testRoots")
        self.causes = dict(raw.get("causes") or {})
        self.counter_replacements = dict(raw.get("counterReplacements") or {})
        self.runbook_dirs = {k: res(v) for k, v in (raw.get("runbookDirs") or {}).items()}
        self.port_record = res(raw.get("portRecord"))
        self.baseline_dir = res(raw.get("baselineDir"))
        self.log_source_names = list(raw.get("logSourceNames") or [])
        self.templates = {}
        for name, tpl in (raw.get("templates") or {}).items():
            self.templates[name] = {
                "ruleFiles": [res(v) for v in tpl.get("ruleFiles") or []],
                "deleteFiles": [res(v) for v in tpl.get("deleteFiles") or []],
                "engine": tpl.get("engine", "prometheus"),
            }
        self._record = None
        self._rules = None
        self._baseline = None

    # port record --------------------------------------------------
    def record(self):
        if self._record is None:
            rec = {"ported": [], "new-rules": [], "retired": [], "undocumented": {"ceiling": 0, "entries": []}}
            if self.port_record:
                loaded = load_json(self.port_record)
                for key in rec:
                    if key not in loaded:
                        raise Usage(f"{self.port_record}: key {key} is missing")
                rec = loaded
            self._record = rec
        return self._record

    def entries(self, key):
        """(uids, templates) named by a port-record list; a retired object counts by its uid."""
        raw = self.record()[key]
        if key == "undocumented":
            raw = raw.get("entries", [])
        uids, templates = set(), set()
        for entry in raw:
            if isinstance(entry, str):
                uids.add(entry)
            elif isinstance(entry, dict) and "template" in entry:
                templates.add(entry["template"])
            elif isinstance(entry, dict) and "uid" in entry:
                uids.add(entry["uid"])
        return uids, templates

    # rules --------------------------------------------------------
    def all_rules(self):
        if self._rules is None:
            rules = []
            for engine, files in (("prometheus", self.prom_files), ("loki", self.loki_files)):
                for path in files:
                    rules.extend(rules_of(path, engine, None))
            for name, tpl in self.templates.items():
                for path in tpl["ruleFiles"]:
                    rules.extend(rules_of(path, tpl["engine"], name))
            self._rules = rules
        return self._rules

    def rule_files(self):
        """(path, engine, template) of every registered native rule file."""
        out = [(p, "prometheus", None) for p in self.prom_files]
        out += [(p, "loki", None) for p in self.loki_files]
        for name, tpl in self.templates.items():
            out += [(p, tpl["engine"], name) for p in tpl["ruleFiles"]]
        return out

    def undocumented(self):
        return self.entries("undocumented")

    def exempt(self, rule):
        uids, templates = self.undocumented()
        return rule["uid"] in uids or (rule["template"] is not None and rule["template"] in templates)

    def has_runbook(self, rule):
        return runbook_path(self, rule) is not None

    def baseline(self):
        if self._baseline is None:
            self._baseline = load_baseline(self.baseline_dir)
        return self._baseline


def rules_of(path, engine, template):
    doc = load_yaml(path)
    out = []
    for group in doc.get("groups") or []:
        for rule in group.get("rules") or []:
            if "alert" not in rule:
                continue
            labels = rule.get("labels") or {}
            out.append(
                {
                    "alert": rule["alert"],
                    "uid": labels.get("rule_uid") or rule["alert"],
                    "file": path,
                    "engine": engine,
                    "template": template,
                    "group": group.get("name"),
                    "interval": group.get("interval"),
                    "labels": labels,
                    "annotations": rule.get("annotations") or {},
                    "expr": str(rule.get("expr", "")),
                    "for": rule.get("for"),
                    "keep_firing_for": rule.get("keep_firing_for"),
                }
            )
    return out


def runbook_path(cfg, rule):
    rid = rule["annotations"].get("runbook_id")
    if not rid or "/" not in rid:
        return None
    app, _, name = str(rid).partition("/")
    base = cfg.runbook_dirs.get(app)
    if base is None or ".." in name:
        return None
    path = os.path.join(base, name + ".md")
    return path if os.path.isfile(path) else None


def load_baseline(base):
    """Grafana baseline of a repo: rules by uid, promtool test docs, Loki fixture files."""
    out = {"rules": {}, "tests": [], "fixtures": {}}
    if not base or not os.path.isdir(base):
        return out
    for app in sorted(os.listdir(base)):
        app_dir = os.path.join(base, app)
        rules_dir = os.path.join(app_dir, "rules")
        tests_dir = os.path.join(app_dir, "rule-tests")
        if os.path.isdir(rules_dir):
            for name in sorted(os.listdir(rules_dir)):
                if not name.endswith((".yaml", ".yml")):
                    continue
                doc = load_yaml(os.path.join(rules_dir, name))
                for group in doc.get("groups") or []:
                    for rule in group.get("rules") or []:
                        if "uid" in rule:
                            out["rules"][rule["uid"]] = {"rule": rule, "interval": group.get("interval")}
        if os.path.isdir(tests_dir):
            for name in sorted(os.listdir(tests_dir)):
                if name.endswith(".test.yaml"):
                    out["tests"].append((name, load_yaml(os.path.join(tests_dir, name))))
            loki_dir = os.path.join(tests_dir, "loki")
            if os.path.isdir(loki_dir):
                for name in sorted(os.listdir(loki_dir)):
                    out["fixtures"][name] = os.path.join(loki_dir, name)
    return out


# ---------------------------------------------------------------- C1


def check_c1(cfg, fl):
    for path, engine, _ in cfg.rule_files():
        if engine == "loki":
            rc, msg = run_tool(["lokitool", "rules", "check", path])
            if rc != 0:
                fl.add("C1-LOKITOOL", path, f"lokitool rules check: {msg}")
            rc, msg = run_tool(["lokitool", "rules", "lint", "--dry-run", path])
            if rc != 0:
                fl.add("C1-LOKITOOL", path, f"lokitool rules lint: {msg}")
        else:
            rc, msg = run_tool(["promtool", "check", "rules", path])
            if rc != 0:
                fl.add("C1-PROMTOOL", path, msg)


# ---------------------------------------------------------------- C2


def check_c2(cfg, fl):
    seen = {}
    baseline = cfg.baseline() if cfg.baseline_dir else {"rules": {}}
    for rule in cfg.all_rules():
        uid = rule["uid"]
        labels, ann = rule["labels"], rule["annotations"]
        for key in ("rule_uid", "severity"):
            if not labels.get(key):
                fl.add("C2-MISSING-LABEL", uid, f"label {key} is missing in {rule['file']}")
        needed = ["title", "summary", "description"]
        if not cfg.exempt(rule):
            needed.append("runbook_id")
        for key in needed:
            if not ann.get(key):
                fl.add("C2-MISSING-ANNOTATION", uid, f"annotation {key} is missing in {rule['file']}")
        if labels.get("rule_uid") and not UID_RE.match(str(labels["rule_uid"])):
            fl.add("C2-UID-FORMAT", uid, "rule_uid does not match ^[a-z0-9-]{1,40}$")
        if rule["alert"] != uid:
            fl.add("C2-ALERT-NAME", uid, f"alert name {rule['alert']} differs from rule_uid")
        if "runbook_url" in ann or "runbook_url" in labels:
            fl.add("C2-RUNBOOK-URL", uid, "a hand-written runbook_url is set (the build injects it)")
        if "inhibited_by" in labels and not INHIBITED_RE.match(str(labels["inhibited_by"])):
            fl.add("C2-INHIBITED-BY-FORMAT", uid, f"inhibited_by {labels['inhibited_by']!r} is malformed")
        expected = baseline["rules"][uid]["interval"] if uid in baseline["rules"] else "1m"
        if rule["interval"] is None or not dur_eq(rule["interval"], expected):
            fl.add("C2-INTERVAL", uid, f"group interval {rule['interval']!r} differs from {expected!r}")
        if uid in seen:
            fl.add("C2-UID-DUPLICATE", uid, f"also defined in {seen[uid]}")
        seen[uid] = rule["file"]


# ---------------------------------------------------------------- C3


def sections(text):
    """Heading -> body text of the H2 sections of a Markdown file, plus the heading order."""
    out, order, current = {}, [], None
    for line in text.splitlines():
        match = re.match(r"^##\s+(.*?)\s*$", line)
        if match:
            current = match.group(1)
            order.append(current)
            out[current] = ""
        elif current is not None:
            out[current] += line + "\n"
    return out, order


def check_c3(cfg, fl):
    reported = set()
    for rule in cfg.all_rules():
        if cfg.exempt(rule):
            continue
        uid = rule["uid"]
        path = runbook_path(cfg, rule)
        if path is None:
            fl.add("C3-RUNBOOK-MISSING", uid, f"runbook_id {rule['annotations'].get('runbook_id')!r} does not resolve")
            continue
        body, order = sections(read_text(path))
        if path not in reported:
            reported.add(path)
            for heading in REQUIRED_HEADINGS:
                if heading not in body:
                    fl.add("C3-HEADING-MISSING", path, f"required heading '## {heading}' is missing")
            seq = [h for h in order if h in REQUIRED_HEADINGS]
            if all(h in body for h in REQUIRED_HEADINGS) and seq != REQUIRED_HEADINGS:
                fl.add("C3-HEADING-MISSING", path, "required headings are out of order")
        causes = body.get("Possible causes", "")
        for entry in filter(None, str(rule["labels"].get("inhibited_by", "")).split(",")):
            if not re.search(r"(?<![a-z0-9-])" + re.escape(entry) + r"(?![a-z0-9-])", causes):
                fl.add("C3-CAUSE-MISSING", uid, f"inhibited_by {entry} is not in 'Possible causes' of {path}")


# ---------------------------------------------------------------- C4


def check_c4(cfg, fl):
    uids, templates = cfg.undocumented()
    rec = cfg.record()["undocumented"]
    if len(rec.get("entries", [])) > int(rec.get("ceiling", 0)):
        fl.add("C4-CEILING", cfg.port_record or cfg.repo, f"{len(rec['entries'])} entries exceed ceiling {rec.get('ceiling')}")
    by_template = {}
    for rule in cfg.all_rules():
        if rule["template"]:
            by_template.setdefault(rule["template"], []).append(rule)
        listed = rule["uid"] in uids or rule["template"] in templates
        if not cfg.has_runbook(rule) and not listed:
            fl.add("C4-NOT-LISTED", rule["uid"], "no runbook resolves and the rule is not on the undocumented list")
        if rule["uid"] in uids and cfg.has_runbook(rule):
            fl.add("C4-HAS-RUNBOOK", rule["uid"], "listed as undocumented but a runbook resolves")
    for name in templates:
        rules = by_template.get(name, [])
        if rules and all(cfg.has_runbook(r) for r in rules):
            fl.add("C4-HAS-RUNBOOK", name, "template listed as undocumented but every generated rule has a runbook")


# ---------------------------------------------------------------- C5


def check_c5(cfg, fl):
    for rule in cfg.all_rules():
        if rule["engine"] != "loki":
            continue
        names = []
        for op, value in re.findall(r'service_name\s*(=~|=)\s*"([^"]*)"', rule["expr"]):
            names += value.split("|") if op == "=~" else [value]
        if not names:
            fl.add("C5-LOGSOURCE", rule["uid"], "the expression has no service_name selector")
        for name in names:
            if name not in cfg.log_source_names:
                fl.add("C5-LOGSOURCE", rule["uid"], f"service_name {name!r} is not a registered logSource")


# ---------------------------------------------------------------- C6


def grafana_rule_uids(cfg):
    uids = set()
    for path in cfg.grafana_files:
        for group in load_yaml(path).get("groups") or []:
            for rule in group.get("rules") or []:
                if "uid" in rule:
                    uids.add(rule["uid"])
    return uids


def delete_uids(paths):
    uids = set()
    for path in paths:
        for entry in load_yaml(path).get("deleteRules") or []:
            if "uid" in entry:
                uids.add(entry["uid"])
    return uids


def check_c6(cfg, fl):
    rules = cfg.all_rules()
    if cfg.port_record is None:
        if cfg.rule_files():
            fl.add("C6-NOT-RECORDED", cfg.repo, "the repo registers rule files but has no port record")
        return
    native = {r["uid"] for r in rules}
    tpl_uids = {name: {r["uid"] for r in rules if r["template"] == name} for name in cfg.templates}
    all_deletes = delete_uids(cfg.grafana_delete_files)
    for tpl in cfg.templates.values():
        all_deletes |= delete_uids(tpl["deleteFiles"])
    ported_u, ported_t = cfg.entries("ported")
    new_u, new_t = cfg.entries("new-rules")
    retired_u, retired_t = cfg.entries("retired")

    for name, uids in tpl_uids.items():
        if len(uids) < 2:
            fl.add("C6-NOT-RECORDED", name, f"the template renders {len(uids)} distinct uid(s); two fixture instances are required")
    for name in ported_t | new_t | retired_t:
        if name not in cfg.templates:
            fl.add("C6-UNKNOWN-UID", name, "template is not defined in alertContract.templates")
    for uid in ported_u:
        if uid not in native:
            fl.add("C6-UNKNOWN-UID", uid, "ported uid is not a registered Prometheus or Loki rule_uid")
        elif uid not in all_deletes:
            fl.add("C6-NO-DELETE", uid, "ported uid has no Grafana delete entry")
    for name in ported_t:
        if name == "launchd-health":
            continue
        tpl = cfg.templates.get(name)
        if tpl is None:
            continue
        for uid in sorted(tpl_uids[name] - delete_uids(tpl["deleteFiles"]) - all_deletes):
            fl.add("C6-NO-DELETE", uid, f"template {name} emits no Grafana delete entry for this uid")
    for uid in retired_u:
        if uid not in all_deletes:
            fl.add("C6-NO-DELETE", uid, "retired uid has no Grafana delete entry")
    for uid in new_u:
        if uid not in native:
            fl.add("C6-UNKNOWN-UID", uid, "new-rules uid is not a registered Prometheus or Loki rule_uid")
    recorded_u = ported_u | new_u
    for rule in rules:
        if rule["uid"] in recorded_u:
            continue
        if rule["template"] is not None and rule["template"] in (ported_t | new_t):
            continue
        fl.add("C6-NOT-RECORDED", rule["uid"], "rule_uid is on neither ported nor new-rules")
    ported_all = set(ported_u)
    for name in ported_t:
        ported_all |= tpl_uids.get(name, set())
    for uid in sorted(grafana_rule_uids(cfg) & ported_all):
        fl.add("C6-DOUBLE", uid, "uid is both a registered Grafana rule and a ported rule")


# ---------------------------------------------------------------- C7


def promtool_tests(path):
    """All promtool test groups of the tests/*.test.yaml next to a rule file."""
    tdir = os.path.join(os.path.dirname(path), "tests")
    out = []
    if os.path.isdir(tdir):
        for name in sorted(os.listdir(tdir)):
            if name.endswith(".test.yaml"):
                out.append((os.path.join(tdir, name), load_yaml(os.path.join(tdir, name))))
    return out


def norm_labels(labels, extra=None):
    out = {}
    for key, value in (labels or {}).items():
        if key in GRAFANA_ONLY_LABELS or (key.startswith("__") and key.endswith("__")):
            continue
        out[key] = str(value)
    out.update(extra or {})
    out.pop("inhibited_by", None)  # native-only label; the baseline cannot carry it
    return out


def canon(obj):
    return json.dumps(obj, sort_keys=True)


def mapped_alerts(exp_alerts, uid):
    out = []
    for alert in exp_alerts or []:
        labels = norm_labels(alert.get("exp_labels"), {"rule_uid": uid})
        ann = {str(k): str(v) for k, v in (alert.get("exp_annotations") or {}).items()}
        out.append((labels, ann))
    return out


def alerts_equal(new_alerts, mapped):
    """Labels equal; when the native case lists exp_annotations they contain every mapped annotation.

    The title is checked once per rule by the static field diff, so a native case need not repeat it
    and a native case that lists no exp_annotations is not compared on annotations at all.
    """
    if len(new_alerts or []) != len(mapped):
        return False
    new = [
        (norm_labels(a.get("exp_labels")), {str(k): str(v) for k, v in (a.get("exp_annotations") or {}).items()})
        for a in new_alerts or []
    ]
    remaining = list(new)
    for labels, ann in mapped:
        for cand in remaining:
            if cand[0] == labels and (not cand[1] or all(cand[1].get(k) == v for k, v in ann.items())):
                remaining.remove(cand)
                break
        else:
            return False
    return True


def strip_wrapped_name(samples, token):
    """exp_samples with the metric name `token` removed from each label set.

    A baseline `wrapped:<uid>{a="b"}` sample is the bare native expression's `{a="b"}`; every other
    label and the value stay as they are.
    """
    out = []
    for sample in samples or []:
        if isinstance(sample, dict) and isinstance(sample.get("labels"), str):
            labels = sample["labels"].strip()
            if labels == token:
                labels = "{}"
            elif labels.startswith(token + "{"):
                labels = labels[len(token) :]
            sample = {**sample, "labels": labels}
        out.append(sample)
    return out


def matcher_form(text, token, expr):
    """`text` with each `<token>{matchers}` use rewritten onto the native `expr`, or None when it has none.

    A matcher cannot follow an expression, so `<token>{a="b"}` becomes
    `((expr) and on(a) group by (a) ({a="b"}))`: the native rows whose labels satisfy the matchers, on
    the label names the matchers name (a row without such a label does not match, as a selector would
    not select it).
    """
    pattern = re.compile(re.escape(token) + r"\{([^{}]*)\}")
    if not pattern.search(text):
        return None

    def rewrite(match):
        body = match.group(1)
        names = list(dict.fromkeys(re.findall(r"([A-Za-z_][A-Za-z0-9_]*)\s*(?:=~|!~|!=|=)", re.sub(r'"(?:[^"\\]|\\.)*"', '""', body))))
        if not names:
            return "(" + expr + ")"
        labels = ", ".join(names)
        return "((" + expr + ") and on(" + labels + ") group by (" + labels + ") ({" + body + "}))"

    return pattern.sub(rewrite, text)


def native_tests(cfg, rule):
    """Test groups visible to a native rule: the tests next to its file."""
    return [group for _, doc in promtool_tests(rule["file"]) for group in doc.get("tests") or []]


# Option (a) pilot amendment: sleep gates and bridges added to a ported rule.
BRIDGE_MIN_SECONDS = 900.0  # H6: a persistent rule's keep_firing_for bridge is 15m or more


def _is_awake_series(entry):
    try:
        return sl.is_up_prometheus(promql.parse(str(entry.get("series", ""))))
    except promql.PromqlSyntax:
        return False


_NUM = r"[-+]?(?:Inf|NaN|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?)"
_LINEAR = re.compile(r"^(?P<a>" + _NUM + r")(?P<sign>[+-])(?P<b>(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?)x(?P<n>\d+)$")
_REPEAT = re.compile(r"^(?P<a>" + _NUM + r")x(?P<n>\d+)$")


def _tokens(values):
    """The promtool tokens of a `values` string as ("hold", [sample, ...]) (a sample is None for a blank,
    "stale", or a float) or ("linear", a, signed_b, n) for `a+bxn`; None when a token is not understood."""
    out = []
    for token in str(values).split():
        if token == "_":
            out.append(("hold", [None]))
        elif token == "stale":
            out.append(("hold", ["stale"]))
        elif re.match(r"^_x\d+$", token):
            out.append(("hold", [None] * int(token[2:])))
        elif _LINEAR.match(token):
            m = _LINEAR.match(token)
            b = float(m.group("b")) * (-1 if m.group("sign") == "-" else 1)
            out.append(("linear", float(m.group("a")), b, int(m.group("n"))))
        elif _REPEAT.match(token):
            m = _REPEAT.match(token)
            out.append(("hold", [float(m.group("a"))] * (int(m.group("n")) + 1)))
        elif re.match(r"^" + _NUM + r"$", token):
            out.append(("hold", [float(token)]))
        else:
            return None
    return out


def _samples(values, factor=1):
    """One sample per step of a promtool `values` string read at `factor` times its step: a held value or a
    blank is repeated `factor` times (exact for a plain gauge read), a linear `a+bxN` becomes the series
    `a+(b/factor)x(factor*N)` (exact at the baseline's own sample times, interpolated between them). A
    linear token followed by another token is padded with its last value to the end of its interval. None
    when a token is not understood."""
    tokens = _tokens(values)
    if tokens is None:
        return None
    out = []
    for i, tok in enumerate(tokens):
        if tok[0] == "hold":
            out.extend(sample for sample in tok[1] for _ in range(factor))
        else:
            _, a, b, n = tok
            out.extend(a + b * k / factor for k in range(factor * n + 1))
            if i + 1 < len(tokens):
                out.extend([a + b * n] * (factor - 1))
    return out


def _sample_eq(x, y):
    if isinstance(x, float) and isinstance(y, float):
        return (x != x and y != y) or math.isclose(x, y, rel_tol=1e-9, abs_tol=1e-9)
    return x == y


def _all_ones(entry):
    """True when an input series is 1 at every sample with no gap (no blank, no stale)."""
    samples = _samples(entry.get("values", ""))
    return bool(samples) and all(isinstance(x, float) and x == 1.0 for x in samples)


def series_match(base, twin, factor=1, drop_awake=False):
    """True when a native case's `twin` input_series list equals the baseline's `base` list, ignoring the
    awake `up{job="prometheus"}` series of the twin when `drop_awake` and it is 1 at every sample with
    no gap (any other awake series is an extra series and fails the match). At `factor` 1 the values strings are
    compared as written; above 1 the twin runs at 1/factor of the baseline's step and the baseline is
    resampled to it (see `_samples`)."""
    twin = [e for e in twin if not (drop_awake and _is_awake_series(e) and _all_ones(e))]
    if len(base) != len(twin):
        return False
    for b, t in zip(base, twin):
        if b.get("series") != t.get("series"):
            return False
        if factor == 1:
            if canon(b) != canon(t):
                return False
            continue
        want, got = _samples(b.get("values", ""), factor), _samples(t.get("values", ""))
        if want is None or got is None or len(want) != len(got) or not all(map(_sample_eq, want, got)):
            return False
    return True


def bridge_ok(base_kff, native):
    """A native keep_firing_for equal to the baseline's, or a persistent rule's bridge of 15m or more."""
    if dur_eq(base_kff, native["keep_firing_for"]):
        return True
    got = parse_duration(native["keep_firing_for"]) or 0.0
    return native["annotations"].get("sleep_class") == "persistent" and got >= BRIDGE_MIN_SECONDS and got > (parse_duration(base_kff) or 0.0)


def check_c7(cfg, fl):
    if not cfg.baseline_dir:
        return
    base = cfg.baseline()
    by_uid = {r["uid"]: r for r in cfg.all_rules()}
    ported_u, ported_t = cfg.entries("ported")
    retired_u, retired_t = cfg.entries("retired")
    # A listed template entry stands for every uid its rendered fixture rule files produce.
    ported_u |= {r["uid"] for r in cfg.all_rules() if r["template"] in ported_t}
    retired_u |= {r["uid"] for r in cfg.all_rules() if r["template"] in retired_t}
    for uid, entry in base["rules"].items():
        if uid not in ported_u and uid not in retired_u:
            fl.add("C7-BASELINE-UID", uid, "baseline uid is on neither the ported nor the retired list")
            continue
        native = by_uid.get(uid)
        if uid in retired_u or native is None:
            continue
        diff_fields(uid, entry, native, fl)
        check_cases(cfg, uid, entry, native, base, fl)
    check_fixtures(cfg, base, by_uid, ported_u, fl)


def sum_shape(expr):
    match = re.fullmatch(
        r"\s*\(?\s*sum\(count_over_time\((.+) \[(" + WIN_RE + r")\]\)\)\s*" + OP_RE + r"\s*(-?[0-9.]+)\s*\)?\s*", expr
    )
    if not match:
        return None
    pipeline = match.group(1)
    selector = re.match(r"\{[^}]*\}", pipeline)
    return (squash(selector.group(0)) if selector else squash(pipeline), match.group(2), match.group(3), float(match.group(4)))


def baseline_loki_shape(rule):
    data = {d.get("refId"): d for d in rule.get("data") or []}
    expr = str(((data.get("A") or {}).get("model") or {}).get("expr", ""))
    match = re.fullmatch(r"\s*sum\(count_over_time\((.+) \[(" + WIN_RE + r")\]\)\)\s*", expr)
    cond = (((data.get("C") or {}).get("model") or {}).get("conditions") or [{}])[0].get("evaluator") or {}
    if not match or not cond.get("params"):
        return None
    selector = re.match(r"\{[^}]*\}", match.group(1))
    op = {"gt": ">", "lt": "<"}.get(cond.get("type"))
    return (
        squash(selector.group(0)) if selector else squash(match.group(1)),
        match.group(2),
        op,
        float(cond["params"][0]),
    )


def baseline_expr(rule):
    """The query expression of a baseline Grafana rule (refId A), or an empty string."""
    for item in rule.get("data") or []:
        if item.get("refId") == "A":
            return str((item.get("model") or {}).get("expr", ""))
    return ""


def never_empty(rule):
    """True when the baseline query can never return no data (it ends in `or vector(0)`), so its
    noDataState: Alerting never produced a no-data alert and needs no absence form (R4)."""
    return re.search(r"\bor\s+vector\(\s*0\s*\)\s*\)*\s*$", baseline_expr(rule)) is not None


def needs_no_data(rule):
    return rule.get("noDataState") == "Alerting" and not never_empty(rule)


def diff_fields(uid, entry, native, fl):
    rule = entry["rule"]
    title = rule.get("title")
    if title is not None and str(native["annotations"].get("title")) != str(title):
        fl.add("C7-FIELD-DIFF", uid, f"title annotation: baseline {title!r}, native {native['annotations'].get('title')!r}")
    if not dur_eq(rule.get("for"), native["for"]):
        fl.add("C7-FIELD-DIFF", uid, f"for: baseline {rule.get('for')!r}, native {native['for']!r}")
    if not bridge_ok(rule.get("keepFiringFor"), native):
        fl.add("C7-FIELD-DIFF", uid, f"keep_firing_for: baseline {rule.get('keepFiringFor')!r}, native {native['keep_firing_for']!r}")
    for key, value in (rule.get("labels") or {}).items():
        if str(native["labels"].get(key)) != str(value):
            fl.add("C7-FIELD-DIFF", uid, f"label {key}: baseline {value!r}, native {native['labels'].get(key)!r}")
    if entry["interval"] is not None and not dur_eq(entry["interval"], native["interval"]):
        fl.add("C7-FIELD-DIFF", uid, f"group interval: baseline {entry['interval']!r}, native {native['interval']!r}")
    if needs_no_data(rule) and "absent_over_time(" not in native["expr"]:
        fl.add("C7-FIELD-DIFF", uid, "noDataState: Alerting has no absent_over_time( form in the native expr")
    if native["engine"] == "loki":
        want, got = baseline_loki_shape(rule), sum_shape(native["expr"])
        if want and got and (want[0], want[1], want[3]) != (got[0], got[1], got[3]):
            fl.add("C7-FIELD-DIFF", uid, f"loki selector/window/threshold: baseline {want}, native {got}")


def check_cases(cfg, uid, entry, native, base, fl):
    if native["engine"] == "loki":
        return
    token = "wrapped:" + uid.replace("-", "_")
    groups = native_tests(cfg, native)
    for fname, doc in base["tests"]:
        for case in doc.get("tests") or []:
            base_series = case.get("input_series") or []
            base_step = parse_duration(case.get("interval")) or parse_duration(doc.get("evaluation_interval")) or 60.0
            base_has_awake = any(_is_awake_series(e) for e in base_series)
            peers = []
            for g in groups:
                step = parse_duration(g.get("interval")) or 60.0
                factor = int(base_step // step) if step <= base_step and base_step % step == 0 else 1
                if series_match(base_series, g.get("input_series") or [], factor, drop_awake=not base_has_awake):
                    peers.append(g)
            for art in case.get("alert_rule_test") or []:
                if art.get("alertname") != uid:
                    continue
                mapped = mapped_alerts(art.get("exp_alerts"), uid)
                # A baseline case expecting no alert at t is matched by a native empty case at any
                # t' in [t, t + keep_firing_for]; a non-empty case keeps the identical eval_time.
                t_base = parse_duration(art.get("eval_time")) or 0.0
                window = 0.0 if mapped else (parse_duration(native["keep_firing_for"]) or 0.0)
                found = any(
                    nart.get("alertname") == uid
                    and t_base <= (parse_duration(nart.get("eval_time")) or 0.0) <= t_base + window
                    and alerts_equal(nart.get("exp_alerts"), mapped)
                    for g in peers
                    for nart in g.get("alert_rule_test") or []
                )
                if not found:
                    fl.add("C7-CASE-MISSING", uid, f"{fname}: case {case.get('name')!r} at {art.get('eval_time')} has no equivalent")
            for pet in case.get("promql_expr_test") or []:
                if token not in str(pet.get("expr", "")):
                    continue
                wanted = {
                    squash(str(pet["expr"]).replace(token, native["expr"])),
                    squash(str(pet["expr"]).replace(token, "(" + native["expr"] + ")")),
                }
                with_matchers = matcher_form(str(pet["expr"]), token, native["expr"])
                if with_matchers is not None:
                    wanted.add(squash(with_matchers))
                found = any(
                    squash(npet.get("expr", "")) in wanted
                    and dur_eq(npet.get("eval_time"), pet.get("eval_time"))
                    and canon(npet.get("exp_samples")) == canon(strip_wrapped_name(pet.get("exp_samples"), token))
                    for g in peers
                    for npet in g.get("promql_expr_test") or []
                )
                if not found:
                    fl.add("C7-CASE-MISSING", uid, f"{fname}: promql_expr_test at {pet.get('eval_time')} has no rewritten equivalent")


def check_fixtures(cfg, base, by_uid, ported_u, fl):
    jobs = []
    for name, path in sorted(base["fixtures"].items()):
        uid = name.split(".")[0]
        if uid not in ported_u or uid not in by_uid:
            continue
        native = by_uid[uid]
        mine = os.path.join(os.path.dirname(native["file"]), "tests", "loki", name)
        if not os.path.isfile(mine) or sha256(mine) != sha256(path):
            fl.add("C7-FIXTURE-MISSING", uid, f"baseline fixture {name} is not carried over byte-identical to {mine}")
            continue
        if native["engine"] == "loki":
            jobs.append((uid, name, native, os.path.dirname(mine)))
    results = pmap("loki fixture", lambda j: harness_expectation(j[2], j[1], j[3]), jobs)
    for (uid, name, _, _), result in zip(jobs, results):
        if result is not None:
            fl.add("C7-FIXTURE-MISSING", uid, f"fixture {name}: {result}")


def harness_expectation(rule, fixture_name, fixdir):
    """None when the harness result for one carried-over fixture equals its name's expectation."""
    kind = fixture_name.split(".")[1] if fixture_name.count(".") >= 2 else ""
    try:
        problems = run_harness(rule["uid"], rule["expr"], fixdir, only=kind, hold=rule.get("for"), step=rule.get("interval"))
    except HarnessError as err:
        return str(err)
    return problems[0][1] if problems else None


# ---------------------------------------------------------------- log-rule harness


class HarnessError(Exception):
    pass


def logcli_lines(pipeline, path):
    need_tool("logcli")
    env = dict(os.environ)
    env["HOME"] = os.environ.get("TMPDIR", "/tmp")
    with open(path, "rb") as fh:
        proc = subprocess.run(
            ["logcli", "query", "--stdin", "--quiet", "-o", "raw", pipeline],
            stdin=fh,
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
    if proc.returncode != 0:
        raise HarnessError(f"logcli cannot run the pipeline: {pipeline}")
    return [line for line in proc.stdout.splitlines() if line.strip()]


def unwrap_values(lines, field):
    values = []
    for line in lines:
        try:
            value = json.loads(line)[field]
        except (ValueError, KeyError, TypeError):
            continue
        if isinstance(value, bool):
            value = int(value)
        try:
            values.append(float(value))
        except (TypeError, ValueError):
            continue
    return values


def parse_shape(expr):
    expr = expr.strip()
    unless = re.fullmatch(r"(.+?)\s+unless\s+on\(([^)]*)\)\s+(.+)", expr)
    if unless:
        left = re.fullmatch(r"sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\)\s*" + OP_RE + r"\s*(-?[0-9.]+)", unless.group(1))
        right = re.fullmatch(
            r"sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\)(?:\s*" + OP_RE + r"\s*(-?[0-9.]+))?", unless.group(3)
        )
        if left and right:
            return ("unless", left.group(1), left.group(2), float(left.group(3)), right.group(1), right.group(2), right.group(3))
        return None
    if "| unwrap" in expr:
        tail = re.search(OP_RE + r"\s*(-?[0-9.]+)\s*$", expr)
        field = re.search(r"\|\s*unwrap\s+([A-Za-z_][A-Za-z0-9_]*)", expr)
        brace = expr.find("{")
        if tail and field and brace >= 0 and expr.rstrip().endswith(tail.group(0)) and ")" in expr[: tail.start()]:
            cut = expr.find("| unwrap")
            return ("unwrap", expr[brace:cut].strip(), field.group(1), tail.group(1), float(tail.group(2)))
        return None
    absent = re.fullmatch(r"absent_over_time\((.+) \[" + WIN_RE + r"\]\)", expr)
    if absent:
        return ("absent", absent.group(1))
    ratio = re.fullmatch(
        r"\(sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\) / sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\)\)\s*>\s*([0-9.]+)"
        r"\s+and on\(\)\s+\(sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\)\s*>=\s*([0-9]+)\)",
        expr,
    )
    if ratio:
        return ("ratio", ratio.group(1), ratio.group(2), float(ratio.group(3)), ratio.group(4), float(ratio.group(5)))
    plain = re.fullmatch(r"sum\(count_over_time\((.+) \[" + WIN_RE + r"\]\)\)\s*" + OP_RE + r"\s*(-?[0-9.]+)", expr)
    if plain:
        return ("sum", plain.group(1), plain.group(2), float(plain.group(3)))
    return None


FIXTURES = {
    "sum": ["positive", "negative"],
    "absent": ["positive", "negative"],
    "unwrap": ["positive", "negative"],
    "unless": ["positive", "negative", "suppress"],
    "ratio": ["positive", "negative-ratio", "negative-volume"],
}


def parse_fixture_time(line):
    """Epoch seconds of the RFC 3339 `time` field of one JSON fixture line."""
    try:
        text = str(json.loads(line)["time"])
        return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except (ValueError, KeyError, TypeError) as err:
        raise HarnessError(f"a timed fixture line has no parsable time field: {line[:80]}") from err


def timed_sum_fires(pipeline, path, window, op, num, hold, step):
    """True when `sum(count_over_time(P [window])) op num` held for `hold` seconds at consecutive
    evaluations `step` seconds apart, over the timestamped fixture at `path`. The count at an
    evaluation instant t is the selected lines with t - window < time <= t, which is how Loki cuts
    a range; the rule fires once the condition has held from its first true instant for `hold`."""
    with open(path, encoding="utf-8") as fh:
        originals = [line.rstrip("\n") for line in fh if line.strip()]
    times = [parse_fixture_time(line) for line in originals]
    chosen = Counter(logcli_lines(pipeline, path))
    events = []
    for line, when in zip(originals, times):
        if chosen[line] > 0:
            chosen[line] -= 1
            events.append(when)
    if not times:
        return False
    t, end, since = min(times), max(times) + window + step, None
    while t <= end:
        count = sum(1 for e in events if t - window < e <= t)
        if OPS[op](count, num):
            since = t if since is None else since
            if t - since >= hold:
                return True
        else:
            since = None
        t += step
    return False


def timed_variants(fixdir, uid):
    """{suffix: path} of the `<uid>.positive-*` and `<uid>.negative-*` time-aware fixtures."""
    out = {}
    prefix = f"{uid}."
    for name in sorted(os.listdir(fixdir)):
        if name.startswith(prefix) and name.endswith(".jsonl"):
            suffix = name[len(prefix) : -len(".jsonl")]
            if suffix.startswith(("positive-", "negative-")) and suffix not in FIXTURES["ratio"]:
                out[suffix] = os.path.join(fixdir, name)
    return out


def run_timed(uid, expr, fixdir, only, hold, step):
    """Problems of the time-aware fixtures of a plain sum rule: positive-* must fire, negative-* stay quiet."""
    match = re.fullmatch(
        r"sum\(count_over_time\((.+) \[(" + WIN_RE + r")\]\)\)\s*" + OP_RE + r"\s*(-?[0-9.]+)", expr.strip()
    )
    out = []
    for suffix, path in timed_variants(fixdir, uid).items():
        if only not in (None, "", suffix):
            continue
        if not match:
            out.append(("log", f"fixture {suffix} is time-aware but only a plain sum(count_over_time(...)) rule supports it"))
            continue
        pipeline, window, op, num = match.group(1), parse_duration(match.group(2)), match.group(3), float(match.group(4))
        fires = timed_sum_fires(pipeline, path, window, op, num, parse_duration(hold) or 0.0, parse_duration(step) or 60.0)
        want = suffix.startswith("positive-")
        if fires != want:
            what = "does not fire" if want else "fires"
            out.append(("log", f"the {suffix} fixture {what}: {op} {num:g} over {match.group(2)} held for {hold or '0s'}"))
    return out


def run_harness(uid, expr, fixdir, only=None, hold=None, step=None):
    """[(kind, detail)] for one Loki rule; kind is nopos, noneg or log. `only` limits to one fixture.
    `hold` is the rule's `for` and `step` its group interval; they drive the time-aware fixtures
    `<uid>.positive-*.jsonl` / `<uid>.negative-*.jsonl` of a plain sum rule, whose lines carry a
    `time` field and are judged per evaluation window with `for` applied."""
    shape = parse_shape(expr)
    if shape is None:
        return [("log", f"the expression has no supported shape: {expr}")]
    out = run_harness_counts(uid, shape, fixdir, only)
    if shape[0] == "sum":
        out += run_timed(uid, expr, fixdir, only, hold, step)
    return out


def run_harness_counts(uid, shape, fixdir, only):
    names = FIXTURES[shape[0]]
    out = []
    paths = {}
    for suffix in names:
        path = os.path.join(fixdir, f"{uid}.{suffix}.jsonl")
        if os.path.isfile(path):
            paths[suffix] = path
        elif only in (None, "", suffix):
            out.append(("nopos" if suffix == "positive" else "noneg", f"missing fixture {uid}.{suffix}.jsonl"))
    if out:
        return out

    def log(text, suffix):
        if only in (None, "", suffix):
            out.append(("log", text))

    kind = shape[0]
    if kind == "sum":
        _, pipeline, op, num = shape
        pos, neg = len(logcli_lines(pipeline, paths["positive"])), len(logcli_lines(pipeline, paths["negative"]))
        if not OPS[op](pos, num):
            log(f"the positive fixture selects {pos} line(s), so the rule does not fire ({op} {num:g})", "positive")
        if OPS[op](neg, num):
            log(f"the negative fixture selects {neg} line(s), so the rule fires ({op} {num:g})", "negative")
    elif kind == "absent":
        pipeline = shape[1]
        pos, neg = len(logcli_lines(pipeline, paths["positive"])), len(logcli_lines(pipeline, paths["negative"]))
        if pos != 0:
            log(f"the positive fixture selects {pos} line(s); absent_over_time needs zero", "positive")
        if neg == 0:
            log("the negative fixture selects no line, so the rule fires", "negative")
    elif kind == "unwrap":
        _, pipeline, field, op, num = shape
        for suffix, want_fire in (("positive", True), ("negative", False)):
            values = unwrap_values(logcli_lines(pipeline, paths[suffix]), field)
            fires = any(OPS[op](v, num) for v in values)
            if fires != want_fire:
                log(f"the {suffix} fixture {'does not fire' if want_fire else 'fires'}: {field} values {values} {op} {num:g}", suffix)
    elif kind == "unless":
        _, a_pipe, a_op, a_num, b_pipe, b_op, b_num = shape

        def a_fires(path):
            return OPS[a_op](len(logcli_lines(a_pipe, path)), a_num)

        def b_active(path):
            count = len(logcli_lines(b_pipe, path))
            return OPS[b_op](count, float(b_num)) if b_op else count >= 1

        if not a_fires(paths["positive"]) or b_active(paths["positive"]):
            log("the positive fixture must fire the left side and not the suppressing side", "positive")
        if a_fires(paths["negative"]):
            log("the negative fixture fires the left side", "negative")
        if not a_fires(paths["suppress"]) or not b_active(paths["suppress"]):
            log("the suppress fixture must fire the left side AND select the suppressing side", "suppress")
    elif kind == "ratio":
        _, num_pipe, den_pipe, thr, guard_pipe, minimum = shape
        if guard_pipe != den_pipe:
            return [("log", "the volume guard pipeline differs from the ratio denominator")]

        def counts(suffix):
            return len(logcli_lines(num_pipe, paths[suffix])), len(logcli_lines(den_pipe, paths[suffix]))

        def fires(n, d):
            return d >= minimum and d > 0 and n / d > thr

        n, d = counts("positive")
        if not fires(n, d):
            log(f"the positive fixture does not fire ({n} of {d}, floor {minimum:g}, threshold {thr:g})", "positive")
        n, d = counts("negative-ratio")
        if fires(n, d) or d < minimum:
            log(f"the negative-ratio fixture must be quiet with enough requests ({n} of {d})", "negative-ratio")
        n, d = counts("negative-volume")
        if fires(n, d) or n == 0 or d >= minimum or not (d > 0 and n / d > thr):
            log(f"the negative-volume fixture must isolate the volume guard ({n} of {d})", "negative-volume")
    return out


def loki_uids(path):
    return [(r["uid"], r["expr"], r["for"], r["interval"]) for r in rules_of(path, "loki", None)]


def cmd_log_rules(args, fl):
    rules, fixdir = args
    if not os.path.isfile(rules):
        raise Usage(f"cannot read {rules}")
    if not os.path.isdir(fixdir):
        raise Usage(f"not a directory: {fixdir}")
    found = loki_uids(rules)
    if not found:
        fl.add("C8-LOG", rules, "no alerting rule found")
    for uid, expr, hold, step in found:
        try:
            problems = run_harness(uid, expr, fixdir, hold=hold, step=step)
        except HarnessError as err:
            problems = [("log", str(err))]
        for _, detail in problems:
            fl.add("C8-LOG", uid, detail)


SELF_CASES = [
    {
        "uid": "st-sum",
        "expr": 'sum(count_over_time({service_name="svc"} | json | level="error" [1h])) > 1',
        "files": {
            "positive": '{"level":"error"}\n{"level":"error"}\n{"level":"info"}\n',
            "negative": '{"level":"error"}\n{"level":"info"}\n',
        },
        "mutants": [
            ("threshold above the positive fixture", {"expr": ("> 1", "> 5")}),
            ("filter no positive line carries", {"expr": ('level="error"', 'level="none"')}),
            ("filter widened so the negative fixture fires", {"expr": ('| level="error"', "")}),
        ],
    },
    {
        # Time-aware fixtures: a 5m window held for 10m. A sub-minute burst of six errors is over the
        # threshold for only about five minutes, so it stays quiet; one error every 30s holds it.
        "uid": "st-burst",
        "expr": 'sum(count_over_time({service_name="svc"} | json | level="error" [5m])) > 4',
        "for": "10m",
        "files": {
            "positive": '{"level":"error"}\n' * 6,
            "negative": '{"level":"error"}\n',
            "positive-sustained": "".join(
                f'{{"time":"2026-10-24T10:{i // 2:02d}:{30 * (i % 2):02d}.000Z","level":"error"}}\n' for i in range(41)
            ),
            "negative-burst": "".join(f'{{"time":"2026-10-24T10:00:{8 * i:02d}.000Z","level":"error"}}\n' for i in range(6)),
        },
        "mutants": [
            ("hold shortened below the burst", {"for": ("10m", "1m")}),
            ("window longer than the hold", {"expr": ("[5m]", "[20m]")}),
            ("threshold above the sustained rate", {"expr": ("> 4", "> 40")}),
        ],
    },
    {
        "uid": "st-ratio",
        "expr": (
            '(sum(count_over_time({service_name="svc"} | json | kind="req" | err="1" [1h])) / '
            'sum(count_over_time({service_name="svc"} | json | kind="req" [1h]))) > 0.5 and on() '
            '(sum(count_over_time({service_name="svc"} | json | kind="req" [1h])) >= 4)'
        ),
        "files": {
            "positive": '{"kind":"req","err":"1"}\n' * 3 + '{"kind":"req","err":"0"}\n',
            "negative-ratio": '{"kind":"req","err":"1"}\n' + '{"kind":"req","err":"0"}\n' * 3,
            "negative-volume": '{"kind":"req","err":"1"}\n' * 2,
        },
        "mutants": [
            ("volume floor of 1", {"expr": (">= 4", ">= 1")}),
            ("threshold above the positive ratio", {"expr": ("> 0.5", "> 0.9")}),
        ],
    },
    {
        "uid": "st-absent",
        "expr": 'absent_over_time({service_name="svc"} | json | event="beat" [1h])',
        "files": {"positive": '{"event":"other"}\n', "negative": '{"event":"beat"}\n'},
        "mutants": [("filter the positive fixture selects", {"expr": ('"beat"', '"other"')})],
    },
    {
        "uid": "st-unless",
        "expr": (
            'sum(count_over_time({service_name="svc"} | json | event="down" [1h])) > 0 unless on() '
            'sum(count_over_time({service_name="svc"} | json | event="maint" [1h])) > 0'
        ),
        "files": {
            "positive": '{"event":"down"}\n',
            "negative": '{"event":"up"}\n',
            "suppress": '{"event":"down"}\n{"event":"maint"}\n',
        },
        "mutants": [("suppressing side that selects nothing", {"expr": ('"maint"', '"zzz"')})],
    },
    {
        "uid": "st-unwrap",
        "expr": 'min_over_time({service_name="svc"} | json | unwrap auth_ok [1h]) < 1',
        "files": {"positive": '{"auth_ok":0}\n{"auth_ok":1}\n', "negative": '{"auth_ok":1}\n'},
        "mutants": [("comparison the positive field fails", {"expr": ("< 1", "< 0")})],
    },
]


def write_case(root, uid, expr, files, hold=None):
    os.makedirs(root, exist_ok=True)
    for suffix, text in files.items():
        with open(os.path.join(root, f"{uid}.{suffix}.jsonl"), "w", encoding="utf-8") as fh:
            fh.write(text)
    with open(os.path.join(root, "rules.yaml"), "w", encoding="utf-8") as fh:
        rule = {"alert": uid, "expr": expr}
        if hold:
            rule["for"] = hold
        yaml.safe_dump({"groups": [{"name": "g", "rules": [rule]}]}, fh, width=10000)
    return os.path.join(root, "rules.yaml")


def cmd_self_test(fl):
    with tempfile.TemporaryDirectory() as work:
        for case in SELF_CASES:
            uid = case["uid"]
            problems = []
            real = write_case(os.path.join(work, uid), uid, case["expr"], case["files"], case.get("for"))
            sub = Failures()
            cmd_log_rules([real, os.path.dirname(real)], sub)
            if sub.items:
                fl.add("C8-LOG", uid, f"self-test: the real inputs fail: {sub.items[0][2]}")
            for index, (desc, change) in enumerate(case["mutants"]):
                expr, hold = case["expr"], case.get("for")
                if "expr" in change:
                    old, new = change["expr"]
                    expr = expr.replace(old, new)
                    if expr == case["expr"]:
                        problems.append(f"mutant {desc!r} did not change the expression")
                        continue
                if "for" in change:
                    hold = hold.replace(*change["for"])
                    if hold == case.get("for"):
                        problems.append(f"mutant {desc!r} did not change the for duration")
                        continue
                path = write_case(os.path.join(work, f"{uid}-m{index}"), uid, expr, case["files"], hold)
                sub = Failures()
                cmd_log_rules([path, os.path.dirname(path)], sub)
                if not sub.items:
                    problems.append(f"mutant {desc!r} passed")
            for problem in problems:
                fl.add("C8-LOG", uid, f"self-test: {problem}")


# ---------------------------------------------------------------- C8


def check_c8(cfg, fl):
    for path, engine, _ in cfg.rule_files():
        rules = [r for r in cfg.all_rules() if r["file"] == path]
        tdir = os.path.join(os.path.dirname(path), "tests")
        if engine == "loki":
            c8_loki(cfg, path, tdir, rules, fl)
        else:
            c8_prometheus(cfg, path, tdir, rules, fl)


def gate_series_of(group):
    """(has up{job="prometheus"}, set of other series names) of a promtool test group's input_series."""
    has_up, names = False, set()
    for series in group.get("input_series") or []:
        try:
            node = promql.parse(str(series.get("series", "")))
        except promql.PromqlSyntax:
            continue
        if sl.is_up_prometheus(node):
            has_up = True
        else:
            names.add(promql.sel_name(node))
    return has_up, names


def awake_gated(rule):
    """True when an arm of the rule carries an accepted awake gate (G5, G60 or GW), by the H3 parser."""
    _, arms = gated_report(rule)
    return any(not constant and any(g["kind"] in ("G5", "GW", "G60") for g in gates) for _, gates, constant in arms)


def self_liveness_waived(rule):
    """True when the rule carries the H3 self-liveness waiver: its waived arm fires on empty input by design."""
    return waiver_of(rule) == ("H3", "self-liveness")


def absence_cases(rule, mine, fl):
    """The three no-data cases of a gated absence rule: no data quiet, awake and metric absent fires, both present quiet."""
    uid = rule["uid"]
    metrics = sl.selector_names(parse_expr(rule["expr"])) - {"up"}
    if not any(empty and not firing for empty, firing, _, _ in mine):
        fl.add("C8-NO-DATA", uid, "gated absence rule: no case with empty input_series and an empty exp_alerts (no data at all stays quiet)")
    if not any(up and firing and not (names & metrics) for _, firing, up, names in mine):
        fl.add(
            "C8-NO-ABSENCE",
            uid,
            'gated absence rule: no case with up{job="prometheus"} awake, none of the rule\'s own series and a non-empty exp_alerts',
        )
    if not any(up and not firing and (names & metrics) for _, firing, up, names in mine):
        fl.add(
            "C8-NO-PRESENT",
            uid,
            'gated absence rule: no case with up{job="prometheus"} awake, the rule\'s own series present and an empty exp_alerts',
        )


def c8_prometheus(cfg, path, tdir, rules, fl):
    tests = promtool_tests(path)
    if not tests:
        fl.add("C8-NOT-RUN", path, "the registered rule file has no tests/*.test.yaml")
        return
    need_tool("promtool")
    outcomes = pmap(
        f"promtool {os.path.basename(os.path.dirname(path))}",
        lambda t: run_tool(["promtool", "test", "rules", os.path.basename(t[0])], cwd=os.path.dirname(t[0])),
        tests,
    )
    for (tpath, _), (rc, msg) in zip(tests, outcomes):
        if rc != 0:
            fl.add("C8-PROMTOOL", tpath, msg)
    cases = {}
    for _, doc in tests:
        for group in doc.get("tests") or []:
            empty_input = not (group.get("input_series") or [])
            has_up, names = gate_series_of(group)
            for art in group.get("alert_rule_test") or []:
                cases.setdefault(art.get("alertname"), []).append(
                    (empty_input, bool(art.get("exp_alerts")), has_up, names)
                )
    baseline = cfg.baseline()["rules"] if cfg.baseline_dir else {}
    for rule in rules:
        uid = rule["uid"]
        mine = cases.get(uid, [])
        if not any(firing for _, firing, _, _ in mine):
            fl.add("C8-NO-FIRING", uid, "no test case with a non-empty exp_alerts")
        if not any(not firing for _, firing, _, _ in mine):
            fl.add("C8-NO-QUIET", uid, "no test case with an empty exp_alerts")
        if uid in baseline:
            needs = needs_no_data(baseline[uid]["rule"])
        else:
            needs = "absent_over_time(" in rule["expr"]
        if not needs:
            continue
        if awake_gated(rule) and not self_liveness_waived(rule):
            absence_cases(rule, mine, fl)
        elif not any(empty and firing for empty, firing, _, _ in mine):
            fl.add("C8-NO-DATA", uid, "no no-data case (empty input_series with a non-empty exp_alerts)")


def c8_loki(cfg, path, tdir, rules, fl):
    fixdir = os.path.join(tdir, "loki")
    if not os.path.isdir(fixdir) or not any(f.endswith(".jsonl") for f in os.listdir(fixdir)):
        fl.add("C8-NOT-RUN", path, "the registered Loki rule file has no tests/loki fixtures")
        return
    def harness(rule):
        try:
            return run_harness(rule["uid"], rule["expr"], fixdir, hold=rule.get("for"), step=rule.get("interval"))
        except HarnessError as err:
            return [("log", str(err))]

    for rule, problems in zip(rules, pmap("loki harness", harness, rules)):
        for kind, detail in problems:
            code = {"nopos": "C8-NO-FIRING", "noneg": "C8-NO-QUIET"}.get(kind, "C8-LOG")
            fl.add(code, rule["uid"], detail)


# ---------------------------------------------------------------- X checks


def machine_rules(directory):
    out = []
    if directory and os.path.isdir(directory):
        for base, _, names in os.walk(directory):
            for name in sorted(names):
                if name.endswith((".yaml", ".yml")):
                    out.extend(rules_of(os.path.join(base, name), "rendered", None))
    return out


def machine_config(path, root):
    raw = load_json(path)

    def res(value):
        if value and root and not os.path.isabs(value):
            return os.path.normpath(os.path.join(root, value))
        return value

    return {
        "prom": res(raw.get("prometheusRulesDir")),
        "loki": res(raw.get("lokiRulesDir")),
        "grafana": [res(v) for v in raw.get("grafanaRuleFiles") or []],
        "sources": list(raw.get("inhibitionSources") or []),
        "dirs": {k: res(v) for k, v in (raw.get("runbookDirs") or {}).items()},
        "site": res(raw.get("runbookSite")),
    }


def check_x(check_id, path, root, fl):
    if check_id == "x6":
        return check_x6(path, root, fl)
    mc = machine_config(path, root)
    rules = machine_rules(mc["prom"]) + machine_rules(mc["loki"])
    if check_id == "x1":
        seen = {}
        for uid, where in [(r["uid"], r["file"]) for r in rules] + [
            (u, f) for f in mc["grafana"] for u in grafana_rule_uids_of(f)
        ]:
            if uid in seen:
                fl.add("X1-DUPLICATE", uid, f"defined in {seen[uid]} and {where}")
            seen[uid] = where
    elif check_id == "x2":
        uids = {r["uid"] for r in rules}
        for rule in rules:
            for entry in filter(None, str(rule["labels"].get("inhibited_by", "")).split(",")):
                if entry not in mc["sources"]:
                    fl.add("X2-NOT-A-SOURCE", rule["uid"], f"inhibited_by {entry} is not a registered inhibition source")
        for source in mc["sources"]:
            if source not in uids:
                fl.add("X2-SOURCE-UNREGISTERED", source, "inhibition source is not a registered rule_uid")
    elif check_id == "x3":
        for rule in rules:
            rid = rule["annotations"].get("runbook_id")
            if rid and not (mc["site"] and os.path.isfile(os.path.join(mc["site"], rid + ".html"))):
                fl.add("X3-UNRESOLVED", rule["uid"], f"runbook_id {rid} has no page in the aggregated tree")
    elif check_id == "x5":
        by_path = {}
        for key, value in mc["dirs"].items():
            if not APP_KEY_RE.match(key):
                fl.add("X5-KEY-FORMAT", key, "app key does not match ^[a-z0-9-]+$")
            by_path.setdefault(os.path.normpath(str(value)), []).append(key)
        for value, keys in by_path.items():
            if len(keys) > 1:
                fl.add("X5-SHARED-PATH", ",".join(sorted(keys)), f"keys share the path {value}")


def grafana_rule_uids_of(path):
    return [
        r["uid"] for g in load_yaml(path).get("groups") or [] for r in g.get("rules") or [] if "uid" in r
    ]


# ---------------------------------------------------------------- host-sleep checks H1-H8, X6

BEAD_ID_RE = re.compile(r"\bpg2-[a-z0-9]+(?:\.[0-9]+)*\b")
WAIVER_RE = re.compile(r"^(?P<check>[A-Z][0-9]) (?P<kind>[a-z-]+): (?P<file>[^\s:]+):(?P<line>[0-9]+)$")
OP_OF_EVALUATOR = {"gt": ">", "lt": "<"}


def sleep_extras(rule, monotonic_ages):
    rule["for_seconds"] = parse_duration(rule.get("for")) or 0.0
    rule["monotonic_ages"] = monotonic_ages
    return rule


def prom_sleep_rules(path, engine, monotonic_ages):
    out = []
    for rule in rules_of(path, engine, None):
        rule["keepFiringFor"] = rule["keep_firing_for"]
        rule["no_data_state"] = None
        rule["datasource"] = "loki" if engine == "loki" else "prometheus"
        rule["exprs"] = [] if engine == "loki" else [rule["expr"]]
        out.append(sleep_extras(rule, monotonic_ages))
    return out


def grafana_rules_of(path, monotonic_ages=()):
    """Grafana-managed rules with the fields of rules_of, the value folded as `(<A>) <op> <param>`."""
    out = []
    for group in load_yaml(path).get("groups") or []:
        for rule in group.get("rules") or []:
            if "uid" not in rule:
                continue
            data = rule.get("data") or []
            by_ref = {d.get("refId"): d for d in data}
            queries = [d for d in data if d.get("datasourceUid") != "__expr__"]
            first = by_ref.get("A") or (queries[0] if queries else {})
            value = str((first.get("model") or {}).get("expr", ""))
            cond = (((by_ref.get("C") or {}).get("model") or {}).get("conditions") or [{}])[0].get("evaluator") or {}
            op = OP_OF_EVALUATOR.get(cond.get("type"))
            folded = f"({value}) {op} {cond['params'][0]}" if op and cond.get("params") else value
            ds = "loki" if first.get("datasourceUid") == "loki" else "prometheus"
            exprs = [] if ds == "loki" else [folded]
            for query in queries:
                if query is not first and query.get("datasourceUid") != "loki":
                    exprs.append(str((query.get("model") or {}).get("expr", "")))
            out.append(
                sleep_extras(
                    {
                        "alert": rule["uid"],
                        "uid": rule["uid"],
                        "title": rule.get("title"),
                        "file": path,
                        "engine": "grafana",
                        "template": None,
                        "group": group.get("name"),
                        "interval": group.get("interval"),
                        "labels": rule.get("labels") or {},
                        "annotations": rule.get("annotations") or {},
                        "expr": folded,
                        "for": rule.get("for"),
                        "keep_firing_for": rule.get("keepFiringFor"),
                        "keepFiringFor": rule.get("keepFiringFor"),
                        "no_data_state": rule.get("noDataState"),
                        "datasource": ds,
                        "exprs": exprs,
                    },
                    list(monotonic_ages),
                )
            )
    return out


def sleep_rules_of(cfg):
    rules = []
    for path in cfg.grafana_files:
        rules.extend(grafana_rules_of(path, cfg.monotonic_ages))
    for engine, files in (("prometheus", cfg.prom_files), ("loki", cfg.loki_files)):
        for path in files:
            rules.extend(prom_sleep_rules(path, engine, cfg.monotonic_ages))
    return rules


def parse_expr(text):
    try:
        return promql.parse(text)
    except promql.PromqlSyntax as err:
        raise Usage(f"PromQL syntax error: {err}: {text}") from err


def declared_class(rule):
    return rule["annotations"].get("sleep_class")


def waiver_of(rule):
    """(check, kind) of a well-formed waiver, None when absent or malformed."""
    text = rule["annotations"].get("sleep_waive")
    if text is None or BEAD_ID_RE.search(str(text)):
        return None
    match = WAIVER_RE.match(str(text).strip())
    if not match or match["check"] not in sl.WAIVER_CHECKS or match["kind"] not in sl.WAIVER_KINDS:
        return None
    return match["check"], match["kind"]


def waived(rule, check):
    got = waiver_of(rule)
    return got is not None and got[0] == check


def checked(rule):
    """The rule is a Prometheus-datasource rule with a valid class: the engine of H2-H4 applies."""
    return rule["datasource"] == "prometheus" and declared_class(rule) in sl.CLASSES


def h2_problems(rule):
    allowed, rows = sl.shape_classes(parse_expr(rule["expr"]), rule)
    cls = declared_class(rule)
    if cls in allowed:
        return []
    detail = f"class {cls!r} does not fit the value path ({', '.join(rows)}): allowed {', '.join(sorted(allowed))}"
    return [("H2-CLASS", detail)]


def gated_report(rule):
    root = parse_expr(rule["expr"])
    return root, sl.arm_report(root)


def h3_problems(rule):
    if not checked(rule) or declared_class(rule) not in ("staleness", "rate"):
        return []
    _, arms = gated_report(rule)
    for arm, gates, constant in arms:
        if not constant and not gates:
            return [("H3-NO-GATE", "an `or` arm has no accepted awake gate on its and/unless spine (a host-load gate does not count)")]
    emptiable = not any(constant for _, _, constant in arms) and not any(
        g.get("additive") for _, gates, _ in arms for g in gates
    )
    if rule.get("no_data_state") == "Alerting" and emptiable:
        return [("H3-NODATA", "a gated rule with noDataState: Alerting fires when the gate empties the result")]
    return []


def h4_problems(rule):
    if not checked(rule) or declared_class(rule) not in ("staleness", "rate"):
        return []
    root, arms = gated_report(rule)
    e_seconds = sl.largest_window(root)
    for _, gates, constant in arms:
        if constant or not gates:
            continue
        problems = [sl.gate_problem(g, rule["for_seconds"], e_seconds) for g in gates]
        if all(problems):
            return [problems[0]]
    return []


def h5_problems(rule):
    out = []
    for text in rule["exprs"]:
        for form in sl.rejected_forms(parse_expr(text)):
            out.append(("H5-REJECTED-GATE", f"rejected gate form: {form}"))
    return out


def persistent(rule):
    return checked(rule) and declared_class(rule) == "persistent"


def h6_problems(rule):
    if not persistent(rule):
        return []
    root = parse_expr(rule["expr"])
    if sl.reads_up_prometheus(root):
        return [("H6-GATED", 'a persistent rule references up{job="prometheus"}: an awake gate adds NoData; carry the value across the gap instead')]
    kfor = parse_duration(rule.get("keepFiringFor")) or 0.0
    if kfor >= sl.BRIDGE_SECONDS:
        return []
    bare = sl.uncovered_selectors(root)
    if bare:
        names = ", ".join(sorted({promql.sel_name(b) or "?" for b in bare}))
        return [
            (
                "H6-NO-BRIDGE",
                f"no bridge: keepFiringFor is under 15m and {names} is read outside a range function or subquery of 15m or more",
            )
        ]
    return []


def h7_problems(rule, causes, replacements):
    """Per-repo causes (a non-event rule reading a cause's metric lacks its clause) and counter replacements."""
    if rule["datasource"] != "prometheus":
        return []
    root = parse_expr(rule["expr"])
    out = []
    if checked(rule) and declared_class(rule) != "event":
        metrics = sl.selector_names(root)
        for name, cause in sorted(causes.items()):
            patterns = [re.compile(p) for p in cause.get("metrics") or []]
            hit = sorted(m for m in metrics if any(p.fullmatch(m) for p in patterns))
            if not hit:
                continue
            clause = parse_expr("vector(0) " + str(cause.get("clause", "")))
            if not sl.has_filter(root, clause):
                out.append(("H7-CAUSE", f"reads {', '.join(hit)} (cause {name}) without the filter `{cause.get('clause')}`"))
    for old, new in sorted(replacements.items()):
        if sl.reads_in_rate(root, old):
            out.append(("H7-COUNTER", f"{old} is read inside increase() or rate(); read {new}"))
    return out


def promtool_cases(cfg):
    """One dict per promtool test case found under testRoots (`*.test.yaml`, `*.test.yml`, recursively).

    interval: the case's `interval`, else the file's `evaluation_interval`, else 1m, in seconds.
    up_gaps / gaps: [(start, end, length)] of the `up{job="prometheus"}` series / of every series.
    alerts: [(alertname, eval_seconds, fires)] of its alert_rule_test entries.
    """
    out = []
    for top in cfg.test_roots:
        files = [top] if os.path.isfile(top) else sorted(
            os.path.join(b, n) for b, _, names in os.walk(top) for n in names if n.endswith((".test.yaml", ".test.yml"))
        )
        for path in files:
            doc = load_yaml(path) or {}
            default = parse_duration(doc.get("evaluation_interval")) or 60.0
            for case in doc.get("tests") or []:
                interval = parse_duration(case.get("interval")) or default
                up_gaps, all_gaps = [], []
                for series in case.get("input_series") or []:
                    found = sl.gaps(series.get("values", ""), interval)
                    all_gaps.extend(found)
                    try:
                        node = promql.parse(str(series.get("series", "")))
                    except promql.PromqlSyntax:
                        continue
                    if sl.is_up_prometheus(node):
                        up_gaps.extend(found)
                alerts = [
                    (t.get("alertname"), parse_duration(t.get("eval_time")) or 0.0, bool(t.get("exp_alerts")))
                    for t in case.get("alert_rule_test") or []
                ]
                out.append({"file": path, "name": case.get("name", ""), "interval": interval, "up_gaps": up_gaps, "gaps": all_gaps, "alerts": alerts})
    return out


def h8_problems(rule, cases):
    if not checked(rule):
        return []
    uid, cls = rule["uid"], declared_class(rule)
    mine = [c for c in cases if any(a[0] == uid for a in c["alerts"])]
    out = []
    if cls in ("staleness", "rate"):
        window = rule["for_seconds"] + sl.FOR_SLACK
        ok = any(
            name == uid and not fires and start <= at <= end + window
            for c in mine
            for start, end, _ in c["up_gaps"]
            for name, at, fires in c["alerts"]
        )
        if not ok:
            out.append(
                (
                    "H8-NO-SLEEP-CASE",
                    f"no promtool case under testRoots with alertname {uid}, exp_alerts [], an up{{job=\"prometheus\"}} series with a gap "
                    "and an eval_time inside the gap or within for + 5m after it (reads *.test.yaml under testRoots, recursively; a gap is a run of `_` "
                    "or stale steps and stays open when the series ends)",
                )
            )
        _, arms = gated_report(rule)
        kinds = {g["kind"] for _, gates, _ in arms for g in gates}
        if kinds & {"G5", "GW"}:
            for c in mine:
                if c["interval"] > sl.SCRAPE_SECONDS:
                    out.append(("H8-INTERVAL", f"{c['file']}: case {c['name']!r} has interval {c['interval']:g}s over 30s, which a G5 or GW gate never opens on"))
    elif cls == "persistent":
        ok = any(
            name == uid and fires and at >= end
            for c in mine
            for _, end, length in c["gaps"]
            if length >= sl.SLEEP_GAP_SECONDS and end != float("inf")
            for name, at, fires in c["alerts"]
        )
        if not ok:
            out.append(
                (
                    "H8-NO-GAP-CASE",
                    f"no promtool case under testRoots with alertname {uid}, a series with a gap of 7m or more and a firing eval_time after it "
                    "(reads *.test.yaml under testRoots; a gap is a run of `_` or stale steps, its length the step count times the case interval)",
                )
            )
    return out


def sleep_h1(rules, fl, ceiling, stale):
    count = 0
    for rule in rules:
        uid, ann = rule["uid"], rule["annotations"]
        cls = declared_class(rule)
        if not cls:
            fl.add("H1-MISSING", uid, f"annotation sleep_class is missing in {rule['file']}")
        elif cls not in sl.CLASSES:
            fl.add("H1-VALUE", uid, f"sleep_class {cls!r} is not one of {', '.join(sl.CLASSES)}")
        if "sleep_waive" in ann:
            count += 1
            got = waiver_of(rule)
            if got is None:
                fl.add(
                    "H1-WAIVER",
                    uid,
                    f"sleep_waive {ann['sleep_waive']!r} is not '<{'|'.join(sl.WAIVER_CHECKS)}> <{'|'.join(sl.WAIVER_KINDS)}>: <path>:<line>'",
                )
            elif stale and checked(rule):
                problems = {"H2": h2_problems, "H3": h3_problems, "H4": h4_problems, "H6": h6_problems}.get(got[0])
                if problems is not None and not problems(rule):
                    fl.add("H1-STALE-WAIVER", uid, f"{got[0]} passes without the waiver")
    if ceiling is not None and count > ceiling:
        fl.add("H1-CEILING", "waivers", f"{count} waivers exceed the ceiling {ceiling}")


def run_per_rule(rules, fl, check, problems):
    for rule in rules:
        if waived(rule, check):
            continue
        for code, detail in problems(rule):
            fl.add(code, rule["uid"], detail)


def check_h1(cfg, fl):
    sleep_h1(sleep_rules_of(cfg), fl, cfg.waiver_ceiling, True)


def check_h2(cfg, fl):
    run_per_rule([r for r in sleep_rules_of(cfg) if checked(r)], fl, "H2", h2_problems)


def check_h3(cfg, fl):
    run_per_rule(sleep_rules_of(cfg), fl, "H3", h3_problems)


def check_h4(cfg, fl):
    run_per_rule(sleep_rules_of(cfg), fl, "H4", h4_problems)


def check_h5(cfg, fl):
    for rule in sleep_rules_of(cfg):
        for code, detail in h5_problems(rule):
            fl.add(code, rule["uid"], detail)


def check_h6(cfg, fl):
    run_per_rule(sleep_rules_of(cfg), fl, "H6", h6_problems)


def check_h7(cfg, fl):
    for rule in sleep_rules_of(cfg):
        for code, detail in h7_problems(rule, cfg.causes, cfg.counter_replacements):
            fl.add(code, rule["uid"], detail)


def check_h8(cfg, fl):
    cases = promtool_cases(cfg)
    for rule in sleep_rules_of(cfg):
        for code, detail in h8_problems(rule, cases):
            fl.add(code, rule["uid"], detail)


def check_sleep(cfg, fl):
    for check in (check_h1, check_h2, check_h3, check_h4, check_h5, check_h6, check_h7, check_h8):
        check(cfg, fl)


def cmd_suggest(cfg):
    """Print the shape-inferred class per uid: `<uid> <classes> (<shape rows>)`. Reads only; writes nothing."""
    for rule in sleep_rules_of(cfg):
        if rule["datasource"] != "prometheus":
            print(f"{rule['uid']} n/a (loki datasource: outside H2)")
            continue
        allowed, rows = sl.shape_classes(parse_expr(rule["expr"]), rule)
        classes = "any" if allowed == set(sl.CLASSES) else ",".join(c for c in sl.CLASSES if c in allowed) or "none"
        print(f"{rule['uid']} {classes} ({', '.join(rows) or 'no shape row'})")


def check_x6(path, root, fl):
    mc = machine_config(path, root)
    rules = []
    for directory, engine in ((mc["prom"], "rendered"), (mc["loki"], "loki")):
        if directory and os.path.isdir(directory):
            for base, _, names in os.walk(directory):
                for name in sorted(names):
                    if name.endswith((".yaml", ".yml")):
                        rules.extend(prom_sleep_rules(os.path.join(base, name), engine, []))
    for file in mc["grafana"]:
        rules.extend(grafana_rules_of(file))
    sleep_h1(rules, fl, None, False)
    run_per_rule(rules, fl, "H3", h3_problems)
    for rule in rules:
        for code, detail in h5_problems(rule):
            fl.add(code, rule["uid"], detail)


def value_names(text):
    return sorted({promql.sel_name(n) for n, _ in promql.value_nodes(promql.parse(text)) if n.kind == "sel"} - {None})


def cmd_promql_cases(path, fl):
    """Parser case table: [{name, expr, value: [metric names on the value path]} | {name, expr, syntaxError: true}]."""
    for case in load_json(path):
        name = case["name"]
        try:
            got = value_names(case["expr"])
        except promql.PromqlSyntax as err:
            if not case.get("syntaxError"):
                fl.add("PARSER-CASE", name, f"unexpected syntax error: {err}")
            continue
        if case.get("syntaxError"):
            fl.add("PARSER-CASE", name, "a syntax error was expected")
        elif got != sorted(case["value"]):
            fl.add("PARSER-CASE", name, f"value path reads {got}, want {sorted(case['value'])}")


# ---------------------------------------------------------------- main

CHECKS = {
    "h1": check_h1,
    "h2": check_h2,
    "h3": check_h3,
    "h4": check_h4,
    "h5": check_h5,
    "h6": check_h6,
    "h7": check_h7,
    "h8": check_h8,
    "sleep": check_sleep,
    "c1": check_c1,
    "c2": check_c2,
    "c3": check_c3,
    "c4": check_c4,
    "c5": check_c5,
    "c6": check_c6,
    "c7": check_c7,
    "c8": check_c8,
}
X_IDS = ("x1", "x2", "x3", "x5", "x6")
USAGE = (
    "usage: alert-contract-check <c1..c8|h1..h8|sleep|x1|x2|x3|x5|x6> --config <file> [--root <dir>]\n"
    "       alert-contract-check --suggest --config <file> [--root <dir>]\n"
    "       alert-contract-check promql-cases <cases.json>\n"
    "       alert-contract-check log-rules <rules.yaml> <fixtures-dir>\n"
    "       alert-contract-check log-rules --self-test"
)


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        raise Usage(USAGE)
    check_id, rest = argv[0], argv[1:]
    fl = Failures()
    suggest = check_id == "--suggest"
    if check_id == "log-rules":
        if rest == ["--self-test"]:
            cmd_self_test(fl)
        elif len(rest) == 2 and not rest[0].startswith("-"):
            cmd_log_rules(rest, fl)
        else:
            raise Usage(USAGE)
        return fl.emit()
    if check_id == "promql-cases":
        if len(rest) != 1:
            raise Usage(USAGE)
        cmd_promql_cases(rest[0], fl)
        return fl.emit()
    if not suggest and check_id not in CHECKS and check_id not in X_IDS:
        raise Usage(USAGE)
    config = root = None
    it = iter(rest)
    for arg in it:
        if arg == "--config":
            config = next(it, None)
        elif arg == "--root":
            root = next(it, None)
        else:
            raise Usage(USAGE)
    if not config:
        raise Usage(USAGE)
    if suggest:
        cmd_suggest(Config(config, root))
        return 0
    if check_id in X_IDS:
        check_x(check_id, config, root, fl)
    else:
        CHECKS[check_id](Config(config, root), fl)
    return fl.emit()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Usage as err:
        print(f"alert-contract-check: {err}", file=sys.stderr)
        sys.exit(2)
    except HarnessError as err:
        print(f"alert-contract-check: {err}", file=sys.stderr)
        sys.exit(2)
