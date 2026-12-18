#!/usr/bin/env python3
raise SystemExit(3)  # verification: simulated classifier crash
"""Conservative CI change classifier. See docs/ci.md.

Maps a set of changed paths to (a) spec categories, (b) the tools/validate.sh groups that can be affected,
(c) whether Swift CodeQL and the universal DMG need to run. Anything not positively classified selects FULL.

Usage:
  classify.py --github                      # derive event/base from the Actions environment, write $GITHUB_OUTPUT
  classify.py --base REF [--head REF]       # classify git diff REF..HEAD (local use)
  classify.py --files-from FILE|-           # lines of "<status>\t<path>[\t<new path>]" (git diff --name-status -M format)
Output: JSON on stdout. Exit 0 with full=true when the diff cannot be established; non-zero only on a crash.
"""
import argparse, json, os, re, subprocess, sys

ALL_GROUPS = ("build", "runtime", "workflows", "vmworkflows", "release", "frontend", "tauri")
CATEGORIES = ("documentation", "frontend", "rust_tauri", "swift_runtime", "guest_runtime", "deployment", "packaging", "ci_infra")
DEPLOY_CRATES = ("deploy", "deploy-cli", "deploy-docker", "deploy-git", "deploy-journal", "deploy-keychain")
MAIN_BRANCH = "ci-verify/base2"  # PRs against any other base always get full validation
UI = "ui/harpoon-desktop/"

# Paths whose change must run everything: the classifier and the validation orchestration.
FULL_PATHS = re.compile(r"^(tools/ci/|tools/validate\.sh$|\.github/workflows/validation\.yml$)")

# (regex, categories, validate groups). Every rule that matches contributes; a path matching no rule is UNKNOWN => full.
# Groups are consumers of the path, derived in docs/ci.md (change-impact matrix).
_SRC_TAURI = ("build", "frontend", "tauri")
RULES = [
    # --- documentation: only docs that no validation step reads ---
    (r"^docs/configuration\.md$", ("documentation",), ("runtime",)),          # read by regression-config-precedence.sh
    (r"^docs/", ("documentation",), ()),
    (r"^(README|CONTRIBUTING|SECURITY|AGENTS|CLAUDE)\.md$|^LICENSE$|^\.github/ISSUE_TEMPLATE/", ("documentation",), ()),
    # --- frontend ---
    (r"^" + UI + r"(src/|index\.html$|vite\.config\.ts$|tsconfig(\.node)?\.json$|assets/)", ("frontend",), ("frontend", "tauri")),
    (r"^" + UI + r"package(-lock)?\.json$", ("frontend", "packaging"), ("frontend", "tauri", "release")),  # version:check reads both
    (r"^" + UI + r"src/lib/(lifecycle\.ts|lifecycle\.test\.mjs|diskCapacity\.ts)$", ("frontend",), ("runtime",)),  # cross-language: regression-runtime-classification.sh
    (r"^" + UI + r"scripts/", ("packaging",), ("release",)),
    # --- Rust / Tauri (Cargo.toml and Cargo.lock included: version:check reads them) ---
    (r"^" + UI + r"src-tauri/", ("rust_tauri", "packaging"), _SRC_TAURI + ("release",)),
    (r"^" + UI + r"src-tauri/src/runtime_state\.rs$", ("rust_tauri",), ("runtime",)),   # cross-language classification
    # --- deployment crates: path dependencies of src-tauri (verified mechanically in test_ci.py) ---
    (r"^(" + "|".join(DEPLOY_CRATES) + r")/", ("deployment",), _SRC_TAURI),
    # --- Swift runtime: build.rs of src-tauri consumes harpoon/build/harpoon, so tauri follows ---
    (r"^harpoon/", ("swift_runtime",), ("build", "runtime", "release", "frontend", "tauri")),
    # --- guest runtime ---
    (r"^tools/guest-builder/", ("guest_runtime",), ("runtime", "release")),
    (r"^assets/", ("guest_runtime", "packaging"), ("runtime", "release") + _SRC_TAURI),
    # --- packaging tooling ---
    (r"^tools/(release/|verify-bundle\.sh$|check-[a-z-]+\.sh$|regression-release-capabilities\.sh$|release-preflight\.sh$)", ("packaging",), ("release",)),
    # --- CI infrastructure ---
    (r"^tools/(vm-test-guard\.py|vm-guard-reexec\.sh|vm-backed-tests\.txt)$", ("ci_infra",), ("runtime", "vmworkflows")),
    (r"^\.github/workflows/(stage-7-consistency|stage-8-disk-reclamation)\.yml$", ("ci_infra",), ("workflows", "vmworkflows")),  # read by the VM containment inventory
    (r"^\.github/workflows/codeql\.yml$", ("ci_infra",), ("workflows",)),
    (r"^\.github/workflows/[A-Za-z0-9_.-]+\.yml$", ("ci_infra",), ("workflows",)),   # lifecycle-safety globs every workflow
    (r"^\.github/dependabot\.yml$", ("ci_infra",), ()),
]
RULES = [(re.compile(p), c, g) for p, c, g in RULES]
# Overlay: every shell script in the repo is enumerated by regression-vm-test-guard.sh (git ls-files '*.sh') and syntax-checked.
SH = re.compile(r"\.sh$")
SH_GROUPS = ("runtime",)

# --- CodeQL analysis inputs (docs/ci.md, "CodeQL"): derived from the extractor logs and SARIF rule sets of real runs, not from directory names ---
# JS/TS: the extractor reads these file types anywhere in the repository (docs/ui and harpoon/fixtures hold some), package.json
# (js/insecure-dependency) and tsconfig. YAML and JSON data files are extracted too, but none of the 87 default rules targets them.
JS_CODEQL = re.compile(r"(\.(js|jsx|mjs|cjs|ts|tsx|mts|cts|html?|xhtml?|vue|hbs|ejs|njk)$|(^|/)(package(-lock)?|tsconfig[^/]*|jsconfig[^/]*)\.json$|^" + re.escape(UI) + r"(src|scripts)/)")
# Rust: every .rs file, Cargo manifests and lockfiles, toolchain pins, and the crate directories themselves (build-mode none: syntactic extraction).
RUST_CODEQL = re.compile(r"(\.rs$|(^|/)Cargo\.(toml|lock)$|(^|/)rust-toolchain(\.toml)?$|(^|/)\.cargo/|^(" + "|".join(DEPLOY_CRATES) + r")/|^" + re.escape(UI) + r"src-tauri/)")
# The analysis configuration, the classifier that selects analyses, and the cross-language decision layers (Swift, Rust and UI copies of one
# classification, kept in step by regression-runtime-classification.sh): any change runs every language.
CODEQL_ALL = re.compile(r"^(tools/ci/|\.github/workflows/codeql\.yml$|\.github/codeql/"
                        r"|harpoon/Sources/RuntimeClassification\.swift$|harpoon/regression-runtime-classification[^/]*$"
                        r"|" + re.escape(UI) + r"src-tauri/src/runtime_state\.rs$"
                        r"|" + re.escape(UI) + r"src/lib/(lifecycle\.ts|lifecycle\.test\.mjs|diskCapacity\.ts)$)")
SWIFT_CODEQL = re.compile(r"^(harpoon/(Sources/|build\.sh$|MIN_MACOS$|entitlements\.plist$)|\.github/(workflows/codeql\.yml|codeql/)|.*\.swift$)")
DMG = re.compile(
    r"^(harpoon/(Sources/|third-party/|build\.sh$|fetch-[a-z-]+\.sh$|MIN_MACOS$|entitlements\.plist$|package\.sh$|install\.sh$)"
    r"|tools/(guest-builder/|release/|verify-bundle\.sh$|check-[a-z-]+\.sh$)"
    r"|assets/|" + "|".join(DEPLOY_CRATES) + r"/|" + re.escape(UI) + r"(?!node_modules/)"
    r"|\.github/workflows/universal-dmg\.yml$)")
FULL_BRANCH = re.compile(r"^(release/|rc/|chore/prepare-)")
FULL_EVENTS = {"push", "schedule", "workflow_dispatch", "release", "merge_group"}


def classify_path(path):
    """-> (categories, groups, known)"""
    if FULL_PATHS.match(path):
        return {"ci_infra"}, set(ALL_GROUPS), True
    cats, groups, known = set(), set(), False
    for rx, c, g in RULES:
        if rx.match(path):
            cats |= set(c); groups |= set(g); known = True
    if SH.search(path):
        groups |= set(SH_GROUPS)  # does not make an unknown path known
    return cats, groups, known


def parse_changes(lines):
    """name-status -M lines -> list of paths (both sides of a rename/copy; deletions count)."""
    paths = []
    for line in lines:
        line = line.rstrip("\n")
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < 2 or not re.match(r"^[ACDMRTUXB][0-9]*$", parts[0]):
            raise ValueError("unparseable change line: %r" % line)
        paths.extend(p for p in parts[1:] if p)
    return paths


def decide(paths, event="pull_request", head_ref="", base_ref=MAIN_BRANCH, diff_ok=True):
    reasons, cats, groups = [], set(), set()
    full = False
    cq_all = False  # every CodeQL language runs; separate from `full` because validation.yml and validate.sh are not analysis inputs
    if not diff_ok:
        full = cq_all = True; reasons.append("diff unavailable or failed")
    if event in FULL_EVENTS:
        full = cq_all = True; reasons.append("event %s always runs full validation" % event)
    if base_ref and base_ref != MAIN_BRANCH:
        full = cq_all = True; reasons.append("base branch %s is not main" % base_ref)
    if FULL_BRANCH.match(head_ref or ""):
        full = cq_all = True; reasons.append("release branch %s" % head_ref)
    if diff_ok and not paths and event == "pull_request":
        full = cq_all = True; reasons.append("empty diff is never assumed documentation-only")
    js = rust = swift = dmg = False
    for p in paths:
        c, g, known = classify_path(p)
        if FULL_PATHS.match(p):
            full = True; reasons.append("classifier or validation orchestration changed: %s" % p)
        elif not known:
            full = cq_all = True; reasons.append("unclassified path: %s" % p)
        if CODEQL_ALL.match(p):
            cq_all = True; reasons.append("CodeQL configuration, classifier or shared interface changed: %s" % p)
        cats |= c; groups |= g
        js = js or bool(JS_CODEQL.search(p)); rust = rust or bool(RUST_CODEQL.search(p)); swift = swift or bool(SWIFT_CODEQL.match(p))
        dmg = dmg or bool(DMG.match(p))
    if full:
        groups = set(ALL_GROUPS); dmg = True; cats.add("full")
    if cq_all:
        js = rust = swift = True
    ordered = [g for g in ALL_GROUPS if g in groups]
    return {
        "full": full,
        "categories": sorted(cats),
        "groups": ordered,
        "run_validation": bool(ordered),
        "codeql": {"javascript-typescript": js, "rust": rust, "swift": swift},
        "codeql_swift": swift,  # kept for readers of the Phase 1 output
        "dmg": dmg,
        "reasons": sorted(set(reasons)),
        "files": len(paths),
    }


def git_diff(base, head):
    r = subprocess.run(["git", "diff", "--name-status", "-M", "--no-ext-diff", base, head],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None
    return r.stdout.splitlines()


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--github", action="store_true")
    ap.add_argument("--base"); ap.add_argument("--head", default="HEAD")
    ap.add_argument("--files-from")
    ap.add_argument("--event", default=None); ap.add_argument("--head-ref", default=None); ap.add_argument("--base-ref", default=None)
    a = ap.parse_args(argv)
    env = os.environ
    event = a.event or (env.get("GITHUB_EVENT_NAME") if a.github else "pull_request")
    head_ref = a.head_ref if a.head_ref is not None else (env.get("GITHUB_HEAD_REF", "") if a.github else "")
    base_ref = a.base_ref if a.base_ref is not None else (env.get("GITHUB_BASE_REF", MAIN_BRANCH) if a.github else MAIN_BRANCH)
    base = a.base
    if a.github and not base and event == "pull_request":
        try:
            base = json.load(open(env["GITHUB_EVENT_PATH"]))["pull_request"]["base"]["sha"]
        except Exception:
            base = None
    lines = None
    if a.files_from:
        lines = (sys.stdin if a.files_from == "-" else open(a.files_from)).read().splitlines()
    elif base:
        lines = git_diff(base, a.head)
    ok = lines is not None
    paths = []
    if ok:
        try:
            paths = parse_changes(lines)
        except ValueError:
            ok = False
    result = decide(paths, event, head_ref, base_ref, diff_ok=ok or event in FULL_EVENTS)
    print(json.dumps(result, indent=2))
    if a.github and env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a") as f:
            f.write("full=%s\nrun_validation=%s\ngroups=%s\ncodeql_js=%s\ncodeql_rust=%s\ncodeql_swift=%s\ndmg=%s\n" % (
                str(result["full"]).lower(), str(result["run_validation"]).lower(), " ".join(result["groups"]),
                str(result["codeql"]["javascript-typescript"]).lower(), str(result["codeql"]["rust"]).lower(),
                str(result["codeql"]["swift"]).lower(), str(result["dmg"]).lower()))
        if env.get("GITHUB_STEP_SUMMARY"):
            with open(env["GITHUB_STEP_SUMMARY"], "a") as f:
                f.write("### Change classification\n```json\n%s\n```\n" % json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
