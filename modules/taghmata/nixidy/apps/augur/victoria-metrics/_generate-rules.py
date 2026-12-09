#!/usr/bin/env python3
"""Generate and verify VictoriaMetrics upstream VMRules and rule ledger.

Reads the 38 pinned kube-prometheus-stack 94.6.0 rendered PrometheusRule CRs
plus `_rule-overrides.json` and emits:
  - `_rule-ledger.json`: exhaustive inventory keyed by (cr, group, name, occurrence)
  - `_upstream-rules.json`: self-contained VMRule specs for preserved/rewritten
    upstream alert and recording groups (survives PR 7 removal of prometheus-grafana)

Usage:
  _generate-rules.py           # regenerate _rule-ledger.json and _upstream-rules.json
  _generate-rules.py --check   # diff gate: fail non-zero if committed files drift
"""

from __future__ import annotations

import argparse
import difflib
import glob
import json
import os
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any

import yaml

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[5]
SOURCE_DIR = (
    REPO_ROOT
    / "modules/noosphere/taghmata/nixidy/manifests/prod/prometheus-grafana"
)
OVERRIDES_PATH = HERE / "_rule-overrides.json"
LEDGER_PATH = HERE / "_rule-ledger.json"
UPSTREAM_PATH = HERE / "_upstream-rules.json"


def vm_cr_name(prom_cr_name: str) -> str:
    """Map PrometheusRule metadata.name to a valid DNS-label VMRule name."""
    name = prom_cr_name
    if name.startswith("prometheus-"):
        name = "vm-" + name[len("prometheus-") :]
    return name.replace(".", "-")


def sanitize_rule(rule: dict[str, Any]) -> dict[str, Any]:
    """Normalize a PrometheusRule entry into a clean VMRule rule dict."""
    out: dict[str, Any] = {}
    if "alert" in rule:
        out["alert"] = rule["alert"]
    if "record" in rule:
        out["record"] = rule["record"]
    out["expr"] = str(rule["expr"])
    if "for" in rule and rule["for"] is not None:
        out["for"] = str(rule["for"])
    if "keep_firing_for" in rule and rule["keep_firing_for"] is not None:
        out["keep_firing_for"] = str(rule["keep_firing_for"])
    if "labels" in rule and rule["labels"]:
        out["labels"] = {str(k): str(v) for k, v in sorted(rule["labels"].items())}
    if "annotations" in rule and rule["annotations"]:
        out["annotations"] = {
            str(k): str(v) for k, v in sorted(rule["annotations"].items())
        }
    return out


def build() -> tuple[dict[str, Any], dict[str, Any]]:
    overrides = json.loads(OVERRIDES_PATH.read_text(encoding="utf-8"))
    custom_crs = set(overrides["custom_crs"])
    drop_crs = overrides["drop_crs"]
    rule_overrides = overrides["rule_overrides"]
    inapplicable_names = set(overrides["dropped_prometheus_inapplicable"])

    files = sorted(glob.glob(str(SOURCE_DIR / "PrometheusRule-*.yaml")))
    if not files:
        raise RuntimeError(f"No PrometheusRule-*.yaml files found in {SOURCE_DIR}")

    ledger_entries: list[dict[str, Any]] = []
    upstream_rules: dict[str, list[dict[str, Any]]] = {}

    counts = defaultdict(int)
    seen_override_keys: set[str] = set()

    for path in files:
        doc = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
        cr_name = doc["metadata"]["name"]
        vm_name = vm_cr_name(cr_name)
        groups_out: list[dict[str, Any]] = []

        for group in doc["spec"].get("groups", []):
            gname = group["name"]
            occ_counter: dict[str, int] = defaultdict(int)
            rules_out: list[dict[str, Any]] = []

            for rule in group.get("rules", []):
                is_alert = "alert" in rule
                rkind = "alert" if is_alert else "record"
                rname = rule["alert"] if is_alert else rule["record"]
                occ = occ_counter[rname]
                occ_counter[rname] += 1
                key = f"{cr_name}::{gname}::{rname}::{occ}"
                counts["total"] += 1
                counts[rkind] += 1

                if cr_name in custom_crs:
                    ledger_entries.append(
                        {
                            "cr": cr_name,
                            "group": gname,
                            "name": rname,
                            "occurrence": occ,
                            "kind": rkind,
                            "action": "preserve_custom",
                            "target_cr": f"vm-{cr_name}",
                            "reason": "Defined natively in _custom-rules.nix from cartographa/inventory.",
                        }
                    )
                    counts["action:preserve_custom"] += 1
                    continue

                if cr_name in drop_crs:
                    drop_meta = drop_crs[cr_name]
                    action = (
                        "inapplicable"
                        if rname in inapplicable_names
                        else drop_meta["action"]
                    )
                    ledger_entries.append(
                        {
                            "cr": cr_name,
                            "group": gname,
                            "name": rname,
                            "occurrence": occ,
                            "kind": rkind,
                            "action": action,
                            "target_cr": (
                                None
                                if action == "inapplicable"
                                else "vm-victoria-metrics-health"
                            ),
                            "reason": (
                                f"Prometheus-internal metric/concept without 1:1 VictoriaMetrics equivalent; covered by native VM health rules."
                                if action == "inapplicable"
                                else drop_meta["reason"]
                            ),
                        }
                    )
                    counts[f"action:{action}"] += 1
                    continue

                if key in rule_overrides:
                    seen_override_keys.add(key)
                    ov = rule_overrides[key]
                    action = ov["action"]
                    if action in ("replace", "inapplicable"):
                        ledger_entries.append(
                            {
                                "cr": cr_name,
                                "group": gname,
                                "name": rname,
                                "occurrence": occ,
                                "kind": rkind,
                                "action": action,
                                "target_cr": ov.get("replacement"),
                                "reason": ov["reason"],
                            }
                        )
                        counts[f"action:{action}"] += 1
                        continue
                    if action == "rewrite":
                        clean = sanitize_rule(rule)
                        for old, new in ov.get("replace_expr", []):
                            assert old in clean["expr"], (
                                f"Expected substring {old!r} in {key}"
                            )
                            clean["expr"] = clean["expr"].replace(old, new)
                        rules_out.append(clean)
                        ledger_entries.append(
                            {
                                "cr": cr_name,
                                "group": gname,
                                "name": rname,
                                "occurrence": occ,
                                "kind": rkind,
                                "action": "rewrite",
                                "target_cr": vm_name,
                                "reason": ov["reason"],
                            }
                        )
                        counts["action:rewrite"] += 1
                        continue
                    raise ValueError(f"Unknown override action {action!r} for {key}")

                clean = sanitize_rule(rule)
                rules_out.append(clean)
                ledger_entries.append(
                    {
                        "cr": cr_name,
                        "group": gname,
                        "name": rname,
                        "occurrence": occ,
                        "kind": rkind,
                        "action": "preserve",
                        "target_cr": vm_name,
                        "reason": "Preserved verbatim from pinned kube-prometheus-stack 94.6.0 render.",
                    }
                )
                counts["action:preserve"] += 1

            if rules_out:
                g_entry: dict[str, Any] = {"name": gname, "rules": rules_out}
                if "interval" in group and group["interval"]:
                    g_entry["interval"] = str(group["interval"])
                groups_out.append(g_entry)

        if groups_out:
            upstream_rules[vm_name] = groups_out

    unused = sorted(set(rule_overrides.keys()) - seen_override_keys)
    if unused:
        raise RuntimeError(f"Unused rule_overrides entries: {unused}")

    ledger = {
        "source_chart": overrides["source_chart"],
        "source_cr_count": len(files),
        "summary": dict(sorted(counts.items())),
        "entries": ledger_entries,
    }
    return ledger, upstream_rules


def render_json(obj: Any) -> str:
    return json.dumps(obj, indent=2, sort_keys=False) + "\n"


def check_file(path: Path, expected: str) -> bool:
    actual = path.read_text(encoding="utf-8") if path.exists() else ""
    if actual == expected:
        return True
    diff = difflib.unified_diff(
        actual.splitlines(keepends=True),
        expected.splitlines(keepends=True),
        fromfile=str(path),
        tofile=f"{path} (generated)",
    )
    sys.stderr.writelines(diff)
    return False


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--check",
        action="store_true",
        help="Fail if generated files differ from committed copies.",
    )
    args = parser.parse_args()

    ledger, upstream_rules = build()
    ledger_text = render_json(ledger)
    upstream_text = render_json(upstream_rules)

    if args.check:
        ok = check_file(LEDGER_PATH, ledger_text) & check_file(
            UPSTREAM_PATH, upstream_text
        )
        if not ok:
            print("Rule regeneration diff gate FAILED.", file=sys.stderr)
            return 1
        print(
            f"Rule regeneration diff gate OK: {ledger['source_cr_count']} CRs, "
            f"{ledger['summary']['alert']} alerts, {ledger['summary']['record']} recordings."
        )
        return 0

    LEDGER_PATH.write_text(ledger_text, encoding="utf-8")
    UPSTREAM_PATH.write_text(upstream_text, encoding="utf-8")
    print(
        f"Generated {LEDGER_PATH.name} and {UPSTREAM_PATH.name}: "
        f"{json.dumps(ledger['summary'])}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
