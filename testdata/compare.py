#!/usr/bin/env python3
"""Compares actual png-diffchain JSON output against an expected file.

The expected file contains graph, summary (raw, diff, ratio_exact) and the
exact warnings list. The ratio is compared with tolerance because the tool
prints it rounded to 4 decimal places.
"""

import json
import sys


def main():
    if len(sys.argv) != 3:
        print("usage: compare.py <expected.json> <actual.json>", file=sys.stderr)
        return 2
    with open(sys.argv[1]) as f:
        exp = json.load(f)
    with open(sys.argv[2]) as f:
        act = json.load(f)

    errors = []

    if list(act.keys()) != ["graph", "summary", "warnings"]:
        errors.append("top-level keys wrong: %s" % list(act.keys()))

    if act.get("graph") != exp["graph"]:
        errors.append("graph mismatch:\n  expected: %r\n  actual:   %r" % (exp["graph"], act.get("graph")))

    es, as_ = exp["summary"], act.get("summary", {})
    if as_.get("raw") != es["raw"]:
        errors.append("summary.raw mismatch: expected %r, got %r" % (es["raw"], as_.get("raw")))
    if as_.get("diff") != es["diff"]:
        errors.append("summary.diff mismatch: expected %r, got %r" % (es["diff"], as_.get("diff")))
    if "ratio" in as_:
        if abs(as_["ratio"] - es["ratio_exact"]) > 0.00005 + 1e-9:
            errors.append("summary.ratio mismatch: expected ~%.6f, got %r" % (es["ratio_exact"], as_["ratio"]))
    else:
        errors.append("summary.ratio missing")

    if act.get("warnings") != exp["warnings"]:
        errors.append("warnings mismatch:\n  expected: %s\n  actual:   %s" % (
            json.dumps(exp["warnings"], indent=2, ensure_ascii=False),
            json.dumps(act.get("warnings"), indent=2, ensure_ascii=False)))

    if errors:
        print("FAIL")
        for e in errors:
            print("  " + e)
        return 1
    print("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
