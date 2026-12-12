#!/usr/bin/env python3
"""Check Blocks GUI copy and optionally export a review inventory. No app launch."""
import argparse
import csv
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "apps/Blocks"
APP = ROOT / "BlocksApp"
HELPER = ROOT / "BlocksSelectionHelper"
LANGS = ("zh-Hans", "en", "ja")
FORMAT = re.compile(r"%(?:(\d+)\$)?[-+ #0]*(?:\d+)?(?:\.\d+)?(hh|ll|[hlztjL])?([@diuoxXfFeEgGaAscCp])")
KEY = re.compile(r'"([A-Za-z][\w.-]+)"')
LOOKUP = re.compile(r'(?:L10n\.(?:format|string)\(|String\(\s*localized:)\s*"([\w.-]+)"')
INTERNAL = re.compile(
    r"本轮|内部验收|人工验收|低敏|(?:开发|本)纵切|实现门禁|当前占位|未实现|未実装|テスト用データ|"
    r"\b(?:fixture|scaffold|skeleton|mock|debug|dry-run|manual acceptance)\b", re.I
)
# Debug logging is a real opt-in setting. Capability metadata isn't a live UI option.
EXCEPTIONS = {"plugin.center.debug.badge", "settings.aiCapabilityNotImplemented"}


def unique(items):
    obj = {}
    for k, v in items:
        if k in obj:
            raise ValueError(f"duplicate JSON key: {k}")
        obj[k] = v
    return obj


def signature(value):
    # Preserve argument positions even when a translator reorders the words.
    return sorted((int(pos or n), (length or "") + kind)
                  for n, (pos, length, kind) in enumerate(FORMAT.findall(value.replace("%%", "")), 1))


def check(module, issues):
    catalog, owners, refs = {}, {}, defaultdict(list)
    for path in sorted(module.rglob("*.xcstrings")):
        entries = json.loads(path.read_text(), object_pairs_hook=unique)["strings"]
        for key, entry in entries.items():
            if key in owners:
                issues.append(f"{key} defined in both {owners[key]} and {path.name}")
            owners[key] = path.name
            translations = entry.get("localizations", {})
            values = [translations.get(lang, {}).get("stringUnit", {}).get("value", "") for lang in LANGS]
            if not all(s.strip() for s in values):
                issues.append(f"{path.name} {key}: incomplete translation")
            if len({tuple(signature(v)) for v in values}) != 1:
                issues.append(f"{path.name} {key}: inconsistent format arguments")
            catalog[key] = values

    for path in sorted(module.rglob("*.swift")):
        source = path.read_text()
        for key in LOOKUP.findall(source):
            if key not in catalog:
                issues.append(f"{path.name}: missing localized string {key}")
        for line, text in enumerate(source.splitlines(), 1):
            if text.lstrip().startswith("//"):
                continue
            for key in KEY.findall(text):
                if key in catalog:
                    refs[key].append(f"{path.relative_to(ROOT)}:{line}")
            if re.search(r'\b(?:Text|Label|Button|accessibilityLabel|help)\(\s*"', text) and INTERNAL.search(text):
                issues.append(f"{path.name}:{line}: internal terminology in inline copy")

    for key, values in catalog.items():
        # Unmatched keys can be constructed at runtime. Don't infer that they are unused.
        if key in refs and key not in EXCEPTIONS:
            for lang, text in zip(LANGS, values):
                if INTERNAL.search(text):
                    issues.append(f"{owners[key]} {key} ({lang}): internal terminology")
        yield [module.name, owners[key], key, *values, " | ".join(refs[key]) or "动态引用或待核对"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", type=Path, help="optional UTF-8 CSV for manual review")
    args = parser.parse_args()
    issues = []
    rows = [row for module in (APP, HELPER) for row in check(module, issues)]
    if args.inventory:
        with args.inventory.open("w", encoding="utf-8-sig", newline="") as f:
            writer = csv.writer(f)
            writer.writerow(["模块", "资源表", "键", *LANGS, "源码引用（静态线索）"])
            writer.writerows(rows)
    if issues:
        print("\n".join(issues), file=sys.stderr)
        return 1
    print(f"UI copy checks passed: {len(rows)} entries in {len(LANGS)} languages.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
