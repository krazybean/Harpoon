#!/usr/bin/env python3
"""Aggregate gate for the required `validate` check. See docs/ci.md.

Reads the JSON of `toJSON(needs)` (file argument or stdin) and exits 0 only if
  * the classify job succeeded and published a well-formed decision, and
  * the validation job succeeded when the decision requires it, or was skipped when the decision says nothing applies.
Failed, cancelled, missing, or unexpectedly skipped/succeeded jobs, and anything unparseable, exit 1.
"""
import json, sys

CLASSIFY, VALIDATION = "classify", "validation"
GROUPS = {"build", "runtime", "workflows", "vmworkflows", "release", "frontend", "tauri"}


def evaluate(needs):
    """-> (ok, message)"""
    if not isinstance(needs, dict):
        return False, "needs is not an object"
    c = needs.get(CLASSIFY)
    if not isinstance(c, dict) or c.get("result") != "success":
        return False, "classification did not succeed: %r" % (c.get("result") if isinstance(c, dict) else "missing")
    out = c.get("outputs") or {}
    run, full = out.get("run_validation"), out.get("full")
    # GitHub drops empty-string job outputs, so "no groups" arrives as a missing key; that is only meaningful when nothing is to run.
    groups = out.get("groups", "" if run == "false" else None)
    if run not in ("true", "false") or full not in ("true", "false") or not isinstance(groups, str):
        return False, "classification outputs missing or malformed: %r" % (out,)
    names = set(groups.split())
    if not names <= GROUPS:
        return False, "unknown validation groups: %s" % sorted(names - GROUPS)
    if (run == "true") != bool(names):
        return False, "run_validation=%s disagrees with groups=%r" % (run, groups)
    if full == "true" and names != GROUPS:
        return False, "full validation must select every group, got %r" % groups
    v = needs.get(VALIDATION)
    result = v.get("result") if isinstance(v, dict) else "missing"
    if run == "true":
        if result != "success":
            return False, "validation was required (groups: %s) but its result is %s" % (groups, result)
        return True, "validation passed (groups: %s)" % groups
    if result != "skipped":
        return False, "classification justified skipping validation but its result is %s" % result
    return True, "validation intentionally skipped: classification selected no validation groups"


def main():
    try:
        needs = json.load(open(sys.argv[1]) if len(sys.argv) > 1 else sys.stdin)
    except Exception as e:
        print("gate: cannot read needs: %s" % e); return 1
    ok, msg = evaluate(needs)
    print(("gate PASS: " if ok else "gate FAIL: ") + msg)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
