#!/usr/bin/env python3
"""Tests for the CI change classifier, the aggregate gate and the validation inventory (docs/ci.md).
No network, no VM, no Harpoon process: reads tracked files and runs `HARPOON_VALIDATE_LIST=1 sh tools/validate.sh`, which executes nothing.
Run: python3 -I tools/ci/test_ci.py"""
import json, os, re, subprocess, sys, unittest

sys.dont_write_bytecode = True  # importing the classifier must not leave __pycache__ in the tree
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import classify, gate  # noqa: E402

ALL = set(classify.ALL_GROUPS)


def run(paths, event="pull_request", head_ref="", base_ref=classify.MAIN_BRANCH, status="M"):
    return classify.decide(classify.parse_changes(["%s\t%s" % (status, p) for p in paths]), event, head_ref, base_ref)


def groups(r): return set(r["groups"])


ALL_LANGS = {"javascript-typescript", "rust", "swift"}
JS, RS, SW = "javascript-typescript", "rust", "swift"


def cq(r): return {k for k, v in r["codeql"].items() if v}


class Classifier(unittest.TestCase):
    def test_documentation_only(self):
        r = run(["docs/releases/v2.0.0-rc.6.md", "README.md", "docs/ui/a.png", ".github/ISSUE_TEMPLATE/bug_report.yml"])
        self.assertFalse(r["full"]); self.assertEqual(r["groups"], []); self.assertFalse(r["run_validation"])
        self.assertEqual(r["categories"], ["documentation"]); self.assertFalse(r["codeql_swift"]); self.assertFalse(r["dmg"])

    def test_doc_read_by_a_validation_step_selects_it(self):
        self.assertEqual(groups(run(["docs/configuration.md"])), {"runtime"})

    def test_npm_lockfile(self):
        r = run(["ui/harpoon-desktop/package-lock.json"])
        self.assertFalse(r["full"]); self.assertEqual(groups(r), {"frontend", "tauri", "release"}); self.assertTrue(r["dmg"])
        self.assertNotIn("runtime", groups(r)); self.assertFalse(r["codeql_swift"])

    def test_cargo_lockfile(self):
        r = run(["ui/harpoon-desktop/src-tauri/Cargo.lock"])
        self.assertFalse(r["full"]); self.assertEqual(groups(r), {"build", "frontend", "tauri", "release"})
        self.assertNotIn("runtime", groups(r)); self.assertTrue(r["dmg"], "dependency updates are not exempt from packaging"); self.assertFalse(r["codeql_swift"])

    def test_swift_only(self):
        r = run(["harpoon/Sources/RuntimeLog.swift"])
        self.assertFalse(r["full"]); self.assertTrue({"build", "runtime", "tauri", "release"} <= groups(r))
        self.assertTrue(r["codeql_swift"]); self.assertTrue(r["dmg"]); self.assertIn("swift_runtime", r["categories"])

    def test_swift_test_file_does_not_need_codeql(self):
        r = run(["harpoon/regression-runtime-log-test.swift"])
        self.assertTrue(r["codeql_swift"], "any .swift change keeps CodeQL on (conservative)")
        r = run(["harpoon/regression-runtime-log.sh"]); self.assertFalse(r["codeql_swift"]); self.assertFalse(r["dmg"])

    def test_guest_runtime(self):
        r = run(["tools/guest-builder/src/init"])
        self.assertEqual(groups(r), {"runtime", "release"}); self.assertTrue(r["dmg"]); self.assertIn("guest_runtime", r["categories"])
        r = run(["assets/guest/harpoon-initramfs.cpio.gz"]); self.assertTrue({"runtime", "release", "tauri"} <= groups(r)); self.assertTrue(r["dmg"])

    def test_deployment_crate(self):
        for crate in classify.DEPLOY_CRATES:
            r = run([crate + "/src/lib.rs"])
            self.assertEqual(groups(r), {"build", "frontend", "tauri"}, crate); self.assertTrue(r["dmg"]); self.assertEqual(r["categories"], ["deployment"])

    def test_shared_interfaces_are_cross_language(self):
        for p in ("ui/harpoon-desktop/src-tauri/src/runtime_state.rs", "ui/harpoon-desktop/src/lib/lifecycle.ts", "ui/harpoon-desktop/src/lib/diskCapacity.ts"):
            self.assertIn("runtime", groups(run([p])), p)
        self.assertIn("tauri", groups(run(["ui/harpoon-desktop/src/lib/lifecycle.ts"])))

    def test_packaging(self):
        r = run(["tools/release/macos/build-dmg.sh"])
        self.assertIn("release", groups(r)); self.assertIn("runtime", groups(r)); self.assertTrue(r["dmg"]); self.assertIn("packaging", r["categories"])
        self.assertTrue(run([".github/workflows/universal-dmg.yml"])["dmg"])

    def test_shell_scripts_are_inventoried_wherever_they_live(self):
        for status in ("A", "M", "D"):
            self.assertIn("runtime", groups(run(["harpoon/new-thing.sh"], status=status)))
            self.assertIn("runtime", groups(run(["tools/guest-builder/new.sh"], status=status)))
        r = run(["somewhere/new.sh"])  # unknown directory: still unknown, hence full
        self.assertTrue(r["full"])

    def test_workflow_changes(self):
        r = run([".github/workflows/deploy-git.yml"])
        self.assertFalse(r["full"]); self.assertEqual(groups(r), {"workflows"})
        self.assertEqual(groups(run([".github/workflows/stage-7-consistency.yml"])), {"workflows", "vmworkflows"})
        r = run([".github/workflows/codeql.yml"]); self.assertTrue(r["codeql_swift"]); self.assertFalse(r["full"])
        self.assertEqual(run([".github/dependabot.yml"])["groups"], [])

    def test_orchestration_and_classifier_changes_are_full(self):
        for p in ("tools/ci/classify.py", "tools/ci/test_ci.py", "tools/ci/gate.py", "tools/validate.sh", ".github/workflows/validation.yml"):
            r = run([p]); self.assertTrue(r["full"], p); self.assertEqual(set(r["groups"]), ALL); self.assertTrue(r["dmg"])
        # CodeQL: the classifier selects every language; validate.sh and validation.yml are not analysis inputs (Phase 1.1)
        for p in ("tools/ci/classify.py", "tools/ci/gate.py", "tools/ci/test_ci.py"):
            self.assertEqual(cq(run([p])), ALL_LANGS, p)
        for p in ("tools/validate.sh", ".github/workflows/validation.yml"):
            self.assertEqual(cq(run([p])), set(), p)

    def test_unknown_paths_are_full(self):
        for p in ("brand-new-dir/file.txt", "init", ".gitignore", "package.json", "tools/deploy-baseline/bench.py", "Makefile"):
            r = run([p]); self.assertTrue(r["full"], p); self.assertEqual(set(r["groups"]), ALL)

    def test_one_unknown_path_makes_a_mixed_change_full(self):
        r = run(["docs/a.md", "mystery.bin"]); self.assertTrue(r["full"])

    def test_mixed_categories_union(self):
        r = run(["docs/a.md", "ui/harpoon-desktop/src/App.tsx", "deploy-git/src/lib.rs"])
        self.assertFalse(r["full"]); self.assertEqual(groups(r), {"frontend", "tauri", "build"})
        self.assertEqual(set(r["categories"]), {"documentation", "frontend", "deployment"})

    def test_renames_count_both_sides(self):
        r = classify.decide(classify.parse_changes(["R100\tdocs/a.md\tharpoon/Sources/a.swift"]))
        self.assertIn("runtime", groups(r)); self.assertTrue(r["codeql_swift"])
        r = classify.decide(classify.parse_changes(["R090\tharpoon/Sources/RuntimeLog.swift\tdocs/RuntimeLog.swift"]))
        self.assertIn("runtime", groups(r), "moving a Swift source out of the tree is a Swift change")
        self.assertTrue(r["codeql_swift"])

    def test_deletions_count(self):
        r = run(["harpoon/Sources/RuntimeLog.swift"], status="D"); self.assertIn("runtime", groups(r)); self.assertTrue(r["codeql_swift"])

    def test_empty_or_unavailable_diff_is_never_documentation_only(self):
        r = classify.decide([], "pull_request"); self.assertTrue(r["full"])
        r = classify.decide([], "pull_request", diff_ok=False); self.assertTrue(r["full"]); self.assertEqual(set(r["groups"]), ALL)

    def test_unparseable_diff_is_rejected(self):
        with self.assertRaises(ValueError): classify.parse_changes(["garbage"])

    def test_cli_fails_closed(self):
        def cli(args, stdin=""):
            p = subprocess.run([sys.executable, os.path.join(HERE, "classify.py")] + args, input=stdin, capture_output=True, text=True, cwd=ROOT)
            return p.returncode, json.loads(p.stdout)
        self.assertEqual(cli(["--files-from", "-"], "")[1]["full"], True)                       # empty
        self.assertEqual(cli(["--files-from", "-"], "this is not a diff\n")[1]["full"], True)   # unparseable
        self.assertEqual(cli(["--base", "0000000000000000000000000000000000000000"])[1]["full"], True)  # unreachable ref
        code, r = cli(["--files-from", "-"], "M\tdocs/a.md\n"); self.assertEqual((code, r["full"]), (0, False))

    def test_events_that_keep_complete_coverage(self):
        for ev in ("push", "schedule", "workflow_dispatch", "release", "merge_group"):
            r = run(["docs/a.md"], event=ev); self.assertTrue(r["full"], ev); self.assertEqual(set(r["groups"]), ALL); self.assertTrue(r["codeql_swift"] and r["dmg"])
        for ref in ("release/2.0.0", "chore/prepare-2.0.0-rc.7", "rc/7"):
            self.assertTrue(run(["docs/a.md"], head_ref=ref)["full"], ref)
        self.assertTrue(run(["docs/a.md"], base_ref="release/2.0")["full"])


class CodeQLSelection(unittest.TestCase):
    """Phase 1.1: per-language analysis selection. Inputs were established from extractor logs and SARIF rule sets (docs/ci.md)."""

    def test_documentation_and_unrelated_workflows_skip_everything(self):
        for p in ("README.md", "docs/releases/v2.0.0-rc.6.md", "docs/ui/a.png", ".github/workflows/scorecard.yml", ".github/workflows/deploy-git.yml",
                  ".github/dependabot.yml", ".github/ISSUE_TEMPLATE/bug_report.yml", "tools/validate.sh", ".github/workflows/validation.yml"):
            self.assertEqual(cq(run([p])), set(), p)

    def test_javascript_inputs_wherever_they_live(self):
        for p in ("ui/harpoon-desktop/src/App.tsx", "ui/harpoon-desktop/src/lib/x.ts", "ui/harpoon-desktop/vite.config.ts", "ui/harpoon-desktop/index.html",
                  "ui/harpoon-desktop/scripts/version.mjs", "docs/ui/deploy-integrated/click-through.mjs", "docs/ui/deploy-prototype/index.html",
                  "harpoon/fixtures/m9-compose/src/index.html", "ui/harpoon-desktop/package.json", "ui/harpoon-desktop/package-lock.json",
                  "ui/harpoon-desktop/tsconfig.json", "harpoon/fixtures/m9-compose/package.json", "ui/harpoon-desktop/src/styles.css"):
            self.assertIn(JS, cq(run([p])), p)
        self.assertEqual(cq(run(["ui/harpoon-desktop/package-lock.json"])), {JS})
        self.assertEqual(cq(run(["ui/harpoon-desktop/src/App.tsx"])), {JS}, "frontend source does not select Rust or Swift")

    def test_rust_inputs(self):
        for p in ("deploy-git/src/lib.rs", "ui/harpoon-desktop/src-tauri/src/main.rs", "ui/harpoon-desktop/src-tauri/Cargo.toml", "ui/harpoon-desktop/src-tauri/Cargo.lock",
                  "deploy/Cargo.toml", "deploy-cli/Cargo.lock", "deploy-docker/fixtures/x.json", "ui/harpoon-desktop/src-tauri/tauri.conf.json"):
            self.assertIn(RS, cq(run([p])), p)
        self.assertEqual(cq(run(["ui/harpoon-desktop/src-tauri/Cargo.lock"])), {RS}, "a Cargo update does not select JS or Swift")
        self.assertEqual(cq(run(["deploy-journal/src/lib.rs"])), {RS})

    def test_swift_inputs(self):
        self.assertEqual(cq(run(["harpoon/Sources/RuntimeLog.swift"])), {SW})
        self.assertEqual(cq(run(["harpoon/build.sh"])), {SW})
        self.assertEqual(cq(run(["docs/evidence/uc-001-vz-disk-ownership/programs/x.swift"])), {SW})
        self.assertEqual(cq(run(["harpoon/regression-runtime-log.sh"])), set(), "a regression script is not compiled by build.sh")

    def test_shared_interfaces_select_every_language(self):
        for p in ("harpoon/Sources/RuntimeClassification.swift", "ui/harpoon-desktop/src-tauri/src/runtime_state.rs", "ui/harpoon-desktop/src/lib/lifecycle.ts",
                  "ui/harpoon-desktop/src/lib/diskCapacity.ts", "ui/harpoon-desktop/src/lib/lifecycle.test.mjs", "harpoon/regression-runtime-classification.sh"):
            self.assertEqual(cq(run([p])), ALL_LANGS, p)

    def test_codeql_configuration_and_classifier_select_every_language(self):
        for p in (".github/workflows/codeql.yml", ".github/codeql/codeql-config.yml", "tools/ci/classify.py"):
            self.assertEqual(cq(run([p])), ALL_LANGS, p)

    def test_unknown_paths_and_failures_select_every_language(self):
        for p in ("brand-new-dir/file.txt", "init", ".gitignore", "Makefile"):
            self.assertEqual(cq(run([p])), ALL_LANGS, p)
        self.assertEqual(cq(classify.decide([], "pull_request")), ALL_LANGS, "empty diff")
        self.assertEqual(cq(classify.decide([], "pull_request", diff_ok=False)), ALL_LANGS, "unavailable diff")
        self.assertEqual(cq(run(["docs/a.md"], head_ref="release/2.0")), ALL_LANGS)
        self.assertEqual(cq(run(["docs/a.md"], base_ref="other")), ALL_LANGS)

    def test_main_schedule_and_manual_runs_are_unconditional(self):
        for ev in ("push", "schedule", "workflow_dispatch", "merge_group", "release"):
            self.assertEqual(cq(run(["docs/a.md"], event=ev)), ALL_LANGS, ev)
            self.assertEqual(cq(classify.decide([], ev)), ALL_LANGS, ev)

    def test_new_renamed_and_deleted_sources(self):
        for status in ("A", "D", "M"):
            self.assertEqual(cq(run(["deploy-git/src/new.rs"], status=status)), {RS}, status)
            self.assertIn(JS, cq(run(["ui/harpoon-desktop/src/new.tsx"], status=status)), status)
        r = classify.decide(classify.parse_changes(["R100\tdeploy-git/src/a.rs\tdocs/a.rs"]))
        self.assertIn(RS, cq(r), "moving a Rust file out of its crate is still a Rust change")
        r = classify.decide(classify.parse_changes(["R100\tdocs/ui/a.mjs\tdocs/ui/a.txt"]))
        self.assertIn(JS, cq(r))

    def test_mixed_language_changes_union(self):
        self.assertEqual(cq(run(["ui/harpoon-desktop/src/App.tsx", "deploy-git/src/lib.rs"])), {JS, RS})
        self.assertEqual(cq(run(["harpoon/Sources/RuntimeLog.swift", "deploy-git/src/lib.rs", "docs/a.md"])), {SW, RS})
        self.assertEqual(cq(run(["docs/a.md", "mystery.bin", "deploy-git/src/lib.rs"])), ALL_LANGS)

    def test_every_tracked_source_file_selects_its_language(self):
        for f in tracked():
            if re.search(r"\.rs$", f): self.assertIn(RS, cq(run([f])), f)
            if re.search(r"\.swift$", f): self.assertIn(SW, cq(run([f])), f)
            if re.search(r"\.(js|jsx|mjs|cjs|ts|tsx|mts|cts|html?|vue)$", f): self.assertIn(JS, cq(run([f])), f)
            if re.search(r"(^|/)package(-lock)?\.json$", f): self.assertIn(JS, cq(run([f])), f)
            if re.search(r"(^|/)Cargo\.(toml|lock)$", f): self.assertIn(RS, cq(run([f])), f)

    def test_cli_output_for_workflows(self):
        p = subprocess.run([sys.executable, os.path.join(HERE, "classify.py"), "--files-from", "-"], input="M\t.github/workflows/scorecard.yml\n", capture_output=True, text=True)
        r = json.loads(p.stdout); self.assertEqual(cq(r), set()); self.assertEqual(r["codeql_swift"], False)
        out = os.path.join(os.environ.get("TMPDIR", "/tmp"), "ci-test-output-%d" % os.getpid())
        try:
            env = dict(os.environ, GITHUB_OUTPUT=out, GITHUB_EVENT_NAME="schedule")
            subprocess.run([sys.executable, os.path.join(HERE, "classify.py"), "--github"], env=env, capture_output=True, text=True, cwd=ROOT, check=True)
            with open(out) as fh: kv = dict(l.strip().split("=", 1) for l in fh if "=" in l)
            self.assertEqual((kv["codeql_js"], kv["codeql_rust"], kv["codeql_swift"]), ("true", "true", "true"))
        finally:
            if os.path.exists(out): os.remove(out)


class CodeQLWorkflow(unittest.TestCase):
    """The workflow must fail open: an analysis is skipped only on an explicit `false`, and its check name does not change."""

    def jobs(self):
        text = read(".github/workflows/codeql.yml")
        blocks = re.split(r"\n(?=  [a-z][a-z0-9-]*:\n)", text.split("\njobs:\n", 1)[1])
        return {b.split(":", 1)[0].strip(): b for b in blocks}

    def test_three_gated_analysis_jobs_keep_their_check_names(self):
        jobs = self.jobs()
        for name, out in (("Analyze (javascript-typescript)", "codeql_js"), ("Analyze (rust)", "codeql_rust"), ("Analyze (swift)", "codeql_swift")):
            hits = [b for b in jobs.values() if ("name: %s\n" % name) in b]
            self.assertEqual(len(hits), 1, name)
            b = hits[0]
            self.assertIn("needs: classify", b); self.assertIn("!cancelled()", b)
            self.assertRegex(b, r"needs\.classify\.outputs\.%s != 'false'" % out)
            self.assertNotIn("== 'true'", b, "must skip only on an explicit false, never require an explicit true")
            self.assertIn("security-events: write", b); self.assertIn("category:", b)

    def test_preserved_configuration(self):
        t = read(".github/workflows/codeql.yml")
        self.assertIn("build-mode: manual", t); self.assertIn("bash harpoon/build.sh", t); self.assertIn("languages: swift", t)
        self.assertEqual(t.count("build-mode: none"), 2)
        self.assertEqual(t.count("[self-hosted, Linux, X64, build]"), 2)
        self.assertIn('cron: "0 6 * * 1"', t); self.assertIn("workflow_dispatch:", t)
        self.assertNotRegex(t, r"(?m)^\s+paths(-ignore)?:", "no workflow-level path filter: it would stop checks reporting")

    def test_classify_job_outputs_match_the_classifier(self):
        b = self.jobs()["classify"]
        for k in ("codeql_js", "codeql_rust", "codeql_swift"): self.assertIn("steps.classify.outputs.%s" % k, b)
        self.assertIn("fetch-depth: 0", b)


class Gate(unittest.TestCase):
    def needs(self, run_v="true", groups="runtime", full="false", classify_result="success", validation="success", drop=None):
        n = {"classify": {"result": classify_result, "outputs": {"run_validation": run_v, "full": full, "groups": groups}},
             "validation": {"result": validation, "outputs": {}}}
        if drop: n.pop(drop)
        return n

    def ok(self, n): return gate.evaluate(n)[0]

    def test_passes(self):
        self.assertTrue(self.ok(self.needs()))
        self.assertTrue(self.ok(self.needs("true", " ".join(classify.ALL_GROUPS), "true")))
        self.assertTrue(self.ok(self.needs("false", "", "false", validation="skipped")))

    def test_github_omits_empty_outputs(self):
        # observed in CI: an empty `groups` output is absent from toJSON(needs)
        n = self.needs("false", "", "false", validation="skipped"); del n["classify"]["outputs"]["groups"]
        self.assertTrue(self.ok(n))
        n = self.needs("true", "runtime"); del n["classify"]["outputs"]["groups"]
        self.assertFalse(self.ok(n), "a run without groups is malformed")
        n = self.needs("false", "", "false", validation="success"); del n["classify"]["outputs"]["groups"]
        self.assertFalse(self.ok(n))
        n = self.needs("false", "", "false", validation="skipped"); n["classify"]["outputs"] = {}
        self.assertFalse(self.ok(n), "no decision at all")

    def test_failed_cancelled_missing_or_skipped_required_job(self):
        for v in ("failure", "cancelled", "skipped", ""):
            self.assertFalse(self.ok(self.needs(validation=v)), v)
        self.assertFalse(self.ok(self.needs(drop="validation")))

    def test_classification_failure(self):
        for r in ("failure", "cancelled", "skipped"):
            self.assertFalse(self.ok(self.needs(classify_result=r)), r)
        self.assertFalse(self.ok(self.needs(drop="classify")))

    def test_malformed_or_inconsistent_classification(self):
        self.assertFalse(self.ok(self.needs(run_v="")))
        self.assertFalse(self.ok(self.needs(run_v="maybe")))
        self.assertFalse(self.ok(self.needs("true", "")))                     # says run, selects nothing
        self.assertFalse(self.ok(self.needs("false", "runtime", validation="skipped")))
        self.assertFalse(self.ok(self.needs("true", "bogus")))
        self.assertFalse(self.ok(self.needs("true", "runtime", "true")))      # full must select every group
        self.assertFalse(gate.evaluate([])[0]); self.assertFalse(gate.evaluate(None)[0])

    def test_skip_is_only_accepted_when_justified(self):
        self.assertFalse(self.ok(self.needs("false", "", validation="success")))
        self.assertFalse(self.ok(self.needs("false", "", validation="failure")))

    def test_cli(self):
        for needs, code in ((self.needs(), 0), (self.needs(validation="failure"), 1)):
            p = subprocess.run([sys.executable, os.path.join(HERE, "gate.py")], input=json.dumps(needs), capture_output=True, text=True)
            self.assertEqual(p.returncode, code)
        p = subprocess.run([sys.executable, os.path.join(HERE, "gate.py")], input="not json", capture_output=True, text=True)
        self.assertEqual(p.returncode, 1)


def validate_list(groups=None):
    env = dict(os.environ, HARPOON_VALIDATE_LIST="1")
    env.pop("HARPOON_VALIDATE_GROUPS", None)
    if groups is not None: env["HARPOON_VALIDATE_GROUPS"] = groups
    p = subprocess.run(["sh", "tools/validate.sh"], cwd=ROOT, env=env, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return [tuple(l.split("\t")) for l in p.stdout.splitlines() if l.count("\t") == 2]


def read(rel):
    with open(os.path.join(ROOT, rel), errors="replace") as fh:
        return fh.read()


def tracked():
    return subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.splitlines()


class Inventory(unittest.TestCase):
    def test_every_canonical_step_is_still_a_step_in_order(self):
        with open(os.path.join(HERE, "validate-baseline-steps.txt")) as fh:
            base = [l.rstrip("\n") for l in fh if l.strip()]
        titles = [t for _, _, t in validate_list()]
        self.assertEqual([t for t in titles if t in base], base, "a canonical validation step was removed, renamed or reordered")
        self.assertEqual(len(set(titles)), len(titles), "duplicate step titles")

    def test_default_selects_everything(self):
        self.assertTrue(all(w == "1" for w, _, _ in validate_list()))

    def test_every_step_has_known_groups_and_every_group_is_used(self):
        used = set()
        for _, g, t in validate_list():
            gs = set(g.split()); self.assertTrue(gs and gs <= ALL, t); used |= gs
        self.assertEqual(used, ALL)

    def test_every_classifier_decision_keeps_its_dependencies(self):
        # selection = closure (runtime|tauri -> build, tauri -> frontend); a selected step must never lack what it consumes
        def sel(g): return {t for w, _, t in validate_list(" ".join(g) or "none") if w == "1"} if g else set()
        steps = {t: set(g.split()) for _, g, t in validate_list()}
        for g in (["runtime"], ["tauri"], ["frontend"], ["release"], ["workflows"], ["vmworkflows"], ["build"]):
            s = sel(g)
            if "runtime" in g or "tauri" in g: self.assertIn("Build Harpoon runtime", s, g)
            if "tauri" in g: self.assertIn("Build frontend", s, g); self.assertIn("Check Tauri Rust backend", s, g)
        self.assertEqual(sel(list(classify.ALL_GROUPS)), set(steps), "selecting every group must select every step")

    def test_unknown_group_is_refused(self):
        p = subprocess.run(["sh", "tools/validate.sh"], cwd=ROOT, env=dict(os.environ, HARPOON_VALIDATE_GROUPS="runtimee"), capture_output=True, text=True)
        self.assertEqual(p.returncode, 2)

    def test_selective_decisions_vs_full(self):
        # for representative changes, the selected steps are a subset of the canonical set and non-empty exactly when groups are
        canon = {t for _, _, t in validate_list()}
        for paths in (["docs/a.md"], ["ui/harpoon-desktop/package-lock.json"], ["ui/harpoon-desktop/src-tauri/Cargo.lock"],
                      ["harpoon/Sources/RuntimeLog.swift"], ["deploy-cli/src/lib.rs"], [".github/workflows/scorecard.yml"], ["tools/ci/classify.py"]):
            r = run(paths); chosen = {t for w, _, t in validate_list(" ".join(r["groups"]) or "none") if w == "1"} if r["groups"] else set()
            self.assertTrue(chosen <= canon)
            self.assertEqual(bool(chosen), r["run_validation"], paths)
            if r["full"]: self.assertEqual(chosen, canon)


MENTION_ONLY = {"docs/building.md", "docs/testing-vm-containment.md"}  # named in usage messages, never read


class DependencyCoverage(unittest.TestCase):
    """Static guards: if validation starts reading something the rules treat as inert, these fail."""

    def scripts(self):
        files = [f for f in tracked() if re.match(r"^(harpoon/(regression-|fuzz-|cli-parity)|tools/(validate\.sh|release-preflight\.sh|regression-release|vm-|release/macos/regression|guest-builder/regression-guest-stale)|ui/harpoon-desktop/scripts/)", f)]
        return {f: read(f) for f in files if os.path.isfile(os.path.join(ROOT, f))}

    @staticmethod
    def code(text):  # drop comment-only lines and echo/usage messages
        return [l for l in text.splitlines() if not re.match(r"^\s*(#|echo|printf|say )", l)]

    def test_docs_read_by_validation_are_classified_as_such(self):
        refs = set()
        for f, t in self.scripts().items():
            for l in self.code(t):
                refs |= set(re.findall(r"docs/[A-Za-z0-9_./-]+\.[a-z]+", l))
        self.assertEqual(refs - MENTION_ONLY, {"docs/configuration.md"}, "validation reads another docs file: add it to RULES before relying on the docs-only skip")
        self.assertIn("runtime", run(["docs/configuration.md"])["groups"])

    def test_workflow_files_read_by_validation(self):
        users = {f for f, t in self.scripts().items() if any(".github/workflows" in l for l in self.code(t))}
        self.assertEqual(users, {"harpoon/regression-lifecycle-safety.py", "harpoon/regression-vm-test-guard.sh"})

    def test_ui_files_read_by_validation_select_runtime(self):
        refs = set()
        for f, t in self.scripts().items():
            if f.startswith("ui/") or f == "tools/validate.sh" or f.startswith("tools/release"): continue
            for l in self.code(t):
                refs |= set(re.findall(r"ui/harpoon-desktop/[A-Za-z0-9_./-]+\.(?:rs|ts|mjs|tsx)", l))
        self.assertTrue(refs)
        for p in refs:
            self.assertIn("runtime", run([p])["groups"], p)

    def test_every_tracked_file_named_by_a_validation_script_selects_something(self):
        texts = "\n".join("\n".join(self.code(t)) for t in self.scripts().values())
        for f in tracked():
            if f in MENTION_ONLY or f.startswith(("harpoon/", "docs/evidence")) or not re.search(r"\.(sh|py|json|md|mjs|ts|rs|toml|lock|gz|inputs|plist|swift|conf)$|/init$", f): continue
            names = [f] + ([f[len("ui/harpoon-desktop/"):]] if f.startswith("ui/harpoon-desktop/") else [])
            if any(re.search((r"(?<![\w./-])" if n == f else "(?<=/)") + re.escape(n) + r"(?![\w-])", texts) for n in names) and not f.startswith("tools/ci/"):
                r = run([f])
                self.assertTrue(r["full"] or r["groups"], "validation reads %s but the classifier selects nothing for it" % f)

    def test_tauri_path_dependencies_are_all_deployment_crates_that_select_tauri(self):
        seen, todo = set(), [os.path.join(ROOT, "ui/harpoon-desktop/src-tauri")]
        while todo:
            d = todo.pop()
            toml = read(os.path.relpath(os.path.join(d, "Cargo.toml"), ROOT))
            for m in re.finditer(r'=\s*\{[^}]*\bpath\s*=\s*"([^"]+)"', toml):
                dep = os.path.normpath(os.path.join(d, m.group(1)))
                if dep not in seen: seen.add(dep); todo.append(dep)
        crates = {os.path.relpath(p, ROOT) for p in seen}
        self.assertTrue(crates, "no path dependencies found")
        self.assertLessEqual(crates, set(classify.DEPLOY_CRATES), "src-tauri depends on a crate the classifier does not know")
        for c in crates:
            self.assertIn("tauri", run([c + "/src/lib.rs"])["groups"])

    def test_every_crate_with_a_cargo_toml_is_known(self):
        tops = {f.split("/")[0] for f in tracked() if f.endswith("Cargo.toml") and f.count("/") == 1}
        self.assertEqual(tops, set(classify.DEPLOY_CRATES))

    def test_universal_dmg_triggers_were_not_narrowed(self):
        old = """.github/workflows/universal-dmg.yml harpoon/build.sh harpoon/fetch-docker-cli.sh harpoon/fetch-buildx.sh harpoon/third-party/x
tools/check-bundled-buildx.sh harpoon/Sources/RuntimeLog.swift tools/guest-builder/build.sh tools/release/macos/build-dmg.sh tools/verify-bundle.sh
ui/harpoon-desktop/src-tauri/Cargo.lock ui/harpoon-desktop/src/App.tsx ui/harpoon-desktop/index.html ui/harpoon-desktop/package.json
ui/harpoon-desktop/package-lock.json ui/harpoon-desktop/vite.config.ts""".split()
        for p in old: self.assertTrue(run([p])["dmg"], p)
        for p in ("deploy-cli/src/lib.rs", "assets/guest/harpoon-initramfs.cpio.gz", "harpoon/MIN_MACOS", "harpoon/entitlements.plist", "ui/harpoon-desktop/scripts/sign-app.sh"):
            self.assertTrue(run([p])["dmg"], p + " ships in the app but did not trigger the DMG job before")

    def test_no_tracked_file_crashes_the_classifier(self):
        counts = {"full": 0, "selective": 0}
        for f in tracked():
            r = run([f]); counts["full" if r["full"] else "selective"] += 1
        print("\n  tracked files: %(selective)d classified, %(full)d unknown or orchestration (full)" % counts)


if __name__ == "__main__":
    unittest.main(verbosity=1)
