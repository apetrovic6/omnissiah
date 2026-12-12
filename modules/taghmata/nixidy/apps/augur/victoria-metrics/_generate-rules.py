#!/usr/bin/env python3
"""Generate and verify VictoriaMetrics upstream VMRules and rule ledger.

Reads the pinned pre-removal PrometheusRule render in `_prometheus-baseline`
plus `_rule-overrides.json` and emits:
  - `_rule-ledger.json`: exhaustive inventory keyed by (cr, group, name, occurrence)
  - `_upstream-rules.json`: self-contained VMRule specs for preserved/rewritten
    upstream alert and recording groups (survives PR 7 removal of prometheus-grafana)

Usage:
  _generate-rules.py           # regenerate _rule-ledger.json and _upstream-rules.json
  _generate-rules.py --check   # diff + drift gate across ledger, upstream JSON,
                               # custom PrometheusRule vs VMRule parity, and
                               # alert_source labeling invariants
"""

from __future__ import annotations

import argparse
import difflib
import glob
import json
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any

import yaml

HERE = Path(__file__).resolve().parent
DEFAULT_REPO_ROOT = HERE.parents[5]
APPS_REL = Path("modules/taghmata/nixidy/apps/augur/victoria-metrics")
PROM_RENDER_REL = APPS_REL / "_prometheus-baseline"
VM_RENDER_REL = Path(
    "modules/noosphere/taghmata/nixidy/manifests/prod/victoria-metrics"
)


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


def build(
    source_dir: Path, overrides_path: Path
) -> tuple[dict[str, Any], dict[str, Any]]:
    overrides = json.loads(overrides_path.read_text(encoding="utf-8"))
    custom_crs = set(overrides["custom_crs"])
    drop_crs = overrides["drop_crs"]
    rule_overrides = overrides["rule_overrides"]
    inapplicable_names = set(overrides["dropped_prometheus_inapplicable"])

    files = sorted(glob.glob(str(source_dir / "PrometheusRule-*.yaml")))
    if not files:
        raise RuntimeError(f"No PrometheusRule-*.yaml files found in {source_dir}")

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
                        # merge_labels: add/override labels without touching
                        # the baseline render (e.g. notify=phone so a ported
                        # warning is actually delivered; plain warnings route
                        # to null in VMAlertmanager).
                        merged = ov.get("merge_labels", {})
                        if merged:
                            labels = dict(clean.get("labels") or {})
                            labels.update({str(k): str(v) for k, v in merged.items()})
                            clean["labels"] = {k: labels[k] for k in sorted(labels)}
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


def _extract_rule_map(
    doc: dict[str, Any], strip_alert_source: bool = False
) -> dict[tuple[str, str, str, int], dict[str, Any]]:
    """Index rules by (group, kind, name, occurrence) for drift comparison."""
    out: dict[tuple[str, str, str, int], dict[str, Any]] = {}
    for group in doc["spec"].get("groups", []):
        gname = group["name"]
        occ_counter: dict[str, int] = defaultdict(int)
        for rule in group.get("rules", []):
            is_alert = "alert" in rule
            rkind = "alert" if is_alert else "record"
            rname = rule["alert"] if is_alert else rule["record"]
            occ = occ_counter[rname]
            occ_counter[rname] += 1
            labels = {
                str(k): str(v) for k, v in sorted((rule.get("labels") or {}).items())
            }
            if strip_alert_source:
                labels.pop("alert_source", None)
            out[(gname, rkind, rname, occ)] = {
                "expr": str(rule["expr"]).strip(),
                "for": str(rule["for"]) if rule.get("for") is not None else None,
                "keep_firing_for": (
                    str(rule["keep_firing_for"])
                    if rule.get("keep_firing_for") is not None
                    else None
                ),
                "labels": labels,
            }
    return out


def check_custom_rule_drift(
    source_dir: Path,
    vm_render_dir: Path,
    overrides_path: Path,
    ledger: dict[str, Any],
) -> tuple[bool, int]:
    """Verify all custom rules match between PrometheusRule, VMRule, and ledger."""
    overrides = json.loads(overrides_path.read_text(encoding="utf-8"))
    custom_crs = sorted(overrides["custom_crs"])
    errors: list[str] = []
    ledger_custom = {
        (e["cr"], e["group"], e["kind"], e["name"], e["occurrence"])
        for e in ledger["entries"]
        if e["action"] == "preserve_custom"
    }
    seen_vm: set[tuple[str, str, str, str, int]] = set()

    for cr_name in custom_crs:
        prom_path = source_dir / f"PrometheusRule-{cr_name}.yaml"
        vm_path = vm_render_dir / f"VMRule-vm-{cr_name}.yaml"
        if not prom_path.exists():
            errors.append(f"Missing source custom PrometheusRule: {prom_path}")
            continue
        if not vm_path.exists():
            errors.append(f"Missing rendered custom VMRule: {vm_path}")
            continue

        prom_doc = yaml.safe_load(prom_path.read_text(encoding="utf-8"))
        vm_doc = yaml.safe_load(vm_path.read_text(encoding="utf-8"))
        prom_rules = _extract_rule_map(prom_doc, strip_alert_source=False)
        vm_rules = _extract_rule_map(vm_doc, strip_alert_source=True)

        for key in vm_rules:
            seen_vm.add((cr_name, *key))

        for key in sorted(set(prom_rules) - set(vm_rules)):
            errors.append(f"Custom rule missing from VMRule-vm-{cr_name}: {key}")
        for key in sorted(set(vm_rules) - set(prom_rules)):
            errors.append(f"Extra custom rule in VMRule-vm-{cr_name} not in PrometheusRule: {key}")
        for key in sorted(set(prom_rules) & set(vm_rules)):
            if prom_rules[key] != vm_rules[key]:
                errors.append(
                    f"Custom rule drift in {cr_name} {key}:\n"
                    f"  PrometheusRule: {prom_rules[key]!r}\n"
                    f"  VMRule:         {vm_rules[key]!r}"
                )

    if seen_vm != ledger_custom:
        missing_in_vm = sorted(ledger_custom - seen_vm)
        extra_in_vm = sorted(seen_vm - ledger_custom)
        errors.append(
            f"Custom VMRule set disagrees with _rule-ledger.json: "
            f"missing_in_vm={missing_in_vm}, extra_in_vm={extra_in_vm}"
        )

    for err in errors:
        print(err, file=sys.stderr)
    return len(errors) == 0, len(seen_vm)


def check_alert_source_invariants(vm_render_dir: Path) -> tuple[bool, int, int]:
    """Verify alert_source='vmalert' is on every alert rule and zero recording rules."""
    errors: list[str] = []
    alert_count = 0
    record_count = 0

    vmalert_path = vm_render_dir / "VMAlert-victoria-metrics.yaml"
    if not vmalert_path.exists():
        errors.append(f"Missing {vmalert_path}")
    else:
        vmalert_doc = yaml.safe_load(vmalert_path.read_text(encoding="utf-8"))
        ext_labels = vmalert_doc.get("spec", {}).get("externalLabels") or {}
        if "alert_source" in ext_labels:
            errors.append(
                f"VMAlert spec.externalLabels must not set alert_source (stamps recording rules): {ext_labels!r}"
            )

    vm_rule_files = sorted(glob.glob(str(vm_render_dir / "VMRule-*.yaml")))
    if not vm_rule_files:
        errors.append(f"No rendered VMRule-*.yaml files found in {vm_render_dir}")

    for path in vm_rule_files:
        doc = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
        cr_name = doc["metadata"]["name"]
        for group in doc["spec"].get("groups", []):
            gname = group["name"]
            for rule in group.get("rules", []):
                labels = rule.get("labels") or {}
                if "alert" in rule:
                    alert_count += 1
                    if labels.get("alert_source") != "vmalert":
                        errors.append(
                            f"Alert rule missing alert_source='vmalert': {cr_name}::{gname}::{rule['alert']}"
                        )
                elif "record" in rule:
                    record_count += 1
                    if "alert_source" in labels:
                        errors.append(
                            f"Recording rule must not carry alert_source: {cr_name}::{gname}::{rule['record']}"
                        )

    for err in errors:
        print(err, file=sys.stderr)
    return len(errors) == 0, alert_count, record_count


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--check",
        action="store_true",
        help="Fail if generated files, custom rules, or alert_source invariants drift.",
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=DEFAULT_REPO_ROOT,
        help="Repository root containing modules/taghmata and modules/noosphere.",
    )
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    app_dir = repo_root / APPS_REL
    source_dir = repo_root / PROM_RENDER_REL
    vm_render_dir = repo_root / VM_RENDER_REL
    overrides_path = app_dir / "_rule-overrides.json"
    ledger_path = app_dir / "_rule-ledger.json"
    upstream_path = app_dir / "_upstream-rules.json"

    ledger, upstream_rules = build(source_dir, overrides_path)
    ledger_text = render_json(ledger)
    upstream_text = render_json(upstream_rules)

    if args.check:
        ok = check_file(ledger_path, ledger_text) & check_file(
            upstream_path, upstream_text
        )
        custom_ok, custom_count = check_custom_rule_drift(
            source_dir, vm_render_dir, overrides_path, ledger
        )
        label_ok, vm_alerts, vm_records = check_alert_source_invariants(vm_render_dir)
        if not (ok and custom_ok and label_ok):
            print("Rule regeneration & drift gate FAILED.", file=sys.stderr)
            return 1
        print(
            f"Rule regeneration & drift gate OK: {ledger['source_cr_count']} source CRs "
            f"({ledger['summary']['alert']} alerts, {ledger['summary']['record']} recordings), "
            f"{custom_count} custom rules matched verbatim, "
            f"{vm_alerts} rendered VM alerts tagged alert_source='vmalert', "
            f"{vm_records} rendered VM recordings untagged."
        )
        return 0

    ledger_path.write_text(ledger_text, encoding="utf-8")
    upstream_path.write_text(upstream_text, encoding="utf-8")
    print(
        f"Generated {ledger_path.name} and {upstream_path.name}: "
        f"{json.dumps(ledger['summary'])}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
