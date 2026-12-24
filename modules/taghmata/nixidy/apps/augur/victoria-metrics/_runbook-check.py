#!/usr/bin/env python3
"""Check runbook_url and manual citations on our own alerts (HOM-85).

Reads the rendered VMRules and docs/manual.md. Fails when:
  - a custom alert with severity critical has no runbook_url;
  - a custom runbook_url is not under the forge manual URL, or its anchor is
    not the anchor of exactly one manual heading;
  - a custom alert's annotations cite `docs/manual.md "<section>"` and the
    section is not exactly one heading;
  - an alert cites sections and its runbook_url points at a heading that is
    none of them and not nested under one of them;
  - an upstream (kube-prometheus) alert carries our forge URL.

"Upstream" means the VMRules generated from
_prometheus-baseline/PrometheusRule-prometheus-*.yaml (vm_cr_name in
_generate-rules.py). Every other VMRule in the render is ours.

Usage: _runbook-check.py --manifests DIR --manual FILE --baseline DIR
"""

from __future__ import annotations

import argparse
import collections
import re
import sys
from pathlib import Path
from typing import Any, Iterator

BASE = "https://forge.ugalabugala.org/manjo/omnissiah/src/branch/master/docs/manual.md"
CITE = re.compile(r'docs/manual\.md "([^"]+)"')
FENCE = re.compile(r"^ {0,3}(```|~~~)")
ATX = re.compile(r"^ {0,3}(#{1,6})[ \t]+(.*?)(?:[ \t]+#+)?[ \t]*$")


def slug(title: str) -> str:
    """Forgejo 17's heading anchor, before the -N suffix for repeats."""
    return re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")


class Heading:
    def __init__(self, level: int, text: str, line: int, anchor: str, parents: list[str]):
        self.level = level
        self.text = text
        self.line = line
        self.anchor = anchor
        self.parents = parents


def headings(markdown: str) -> list[Heading]:
    """ATX headings outside fenced code, with Forgejo anchors and ancestors."""
    out: list[Heading] = []
    seen: collections.Counter[str] = collections.Counter()
    stack: list[tuple[int, str]] = []
    fence: str | None = None
    for n, line in enumerate(markdown.splitlines(), 1):
        f = FENCE.match(line)
        if f:
            if fence is None:
                fence = f.group(1)
            elif f.group(1) == fence:
                fence = None
            continue
        if fence is not None:
            continue
        m = ATX.match(line)
        if not m:
            continue
        level, text = len(m.group(1)), m.group(2).strip()
        base = slug(text)
        anchor = base if seen[base] == 0 else f"{base}-{seen[base]}"
        seen[base] += 1
        while stack and stack[-1][0] >= level:
            stack.pop()
        out.append(Heading(level, text, n, anchor, [t for _, t in stack]))
        stack.append((level, text))
    return out


def vm_cr_name(prom_cr_name: str) -> str:
    name = prom_cr_name
    if name.startswith("prometheus-"):
        name = "vm-" + name[len("prometheus-") :]
    return name.replace(".", "-")


def upstream_names(baseline: Path) -> set[str]:
    return {
        vm_cr_name(p.stem[len("PrometheusRule-") :])
        for p in baseline.glob("PrometheusRule-prometheus-*.yaml")
    }


def alerts(manifests: Path) -> Iterator[tuple[str, dict[str, Any]]]:
    import yaml

    for path in sorted(manifests.glob("VMRule-*.yaml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        for group in doc["spec"].get("groups", []):
            for rule in group.get("rules") or []:
                if "alert" in rule:
                    yield doc["metadata"]["name"], rule


def check(manifests: Path, manual: Path, baseline: Path) -> list[str]:
    hs = headings(manual.read_text(encoding="utf-8"))
    by_text: dict[str, list[Heading]] = collections.defaultdict(list)
    by_anchor = {h.anchor: h for h in hs}
    for h in hs:
        by_text[h.text].append(h)
    upstream = upstream_names(baseline)
    if not upstream:
        return [f"no upstream PrometheusRule-prometheus-*.yaml in {baseline}"]

    errors: list[str] = []
    custom = 0
    for cr, rule in alerts(manifests):
        name = rule["alert"]
        where = f"{cr}/{name}"
        ann = rule.get("annotations") or {}
        url = ann.get("runbook_url")
        if cr in upstream:
            if url and url.startswith(BASE):
                errors.append(f"{where}: upstream alert carries our runbook_url {url}")
            continue
        custom += 1
        severity = (rule.get("labels") or {}).get("severity")

        cited: list[Heading] = []
        for key, value in sorted(ann.items()):
            for section in CITE.findall(str(value)):
                found = by_text.get(section, [])
                if len(found) != 1:
                    errors.append(
                        f"{where}: {key} cites docs/manual.md {section!r}, "
                        f"which is {len(found)} headings in the manual, not 1"
                    )
                else:
                    cited.append(found[0])

        if url is None:
            if severity == "critical":
                errors.append(f"{where}: critical alert has no runbook_url")
            continue
        prefix = BASE + "#"
        if not url.startswith(prefix):
            errors.append(f"{where}: runbook_url {url} is not under {prefix}")
            continue
        target = by_anchor.get(url[len(prefix) :])
        if target is None:
            errors.append(f"{where}: runbook_url {url} names no manual heading")
            continue
        if len(by_text[target.text]) != 1:
            errors.append(
                f"{where}: runbook_url {url} points at {target.text!r}, "
                "which is not a unique heading"
            )
            continue
        if cited and not any(
            c is target or c.text in target.parents for c in cited
        ):
            errors.append(
                f"{where}: runbook_url points at {target.text!r}, but the "
                f"description cites {sorted({c.text for c in cited})}"
            )
    if custom == 0:
        errors.append(f"no custom alerts found in {manifests}")
    return errors


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifests", type=Path, required=True)
    ap.add_argument("--manual", type=Path, required=True)
    ap.add_argument("--baseline", type=Path, required=True)
    args = ap.parse_args()
    errors = check(args.manifests, args.manual, args.baseline)
    for e in errors:
        print(e, file=sys.stderr)
    if errors:
        print(f"runbook check: {len(errors)} problem(s)", file=sys.stderr)
        return 1
    print("runbook check: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
