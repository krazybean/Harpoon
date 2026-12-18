# CI: change-aware validation

Phase 1 of the CI performance work. It reduces unnecessary execution; it does not parallelise suites (Phase 2) or add caches (Phase 3).
Nothing here changes product behaviour, removes a test or a mutation check, or touches repository settings.

## Pieces

| File | Role |
|---|---|
| `tools/ci/classify.py` | Maps changed paths to categories, `tools/validate.sh` groups, and the Swift CodeQL and DMG decisions. Anything it cannot place selects **full**. |
| `tools/ci/gate.py` | Decides the result of the required `validate` check from the jobs it depends on. |
| `tools/ci/test_ci.py` | Classifier, gate, inventory and dependency-coverage tests (no VM, no Harpoon process). Run by the `classify` job and as a `validate.sh` step. |
| `tools/ci/validate-baseline-steps.txt` | The 31 canonical validation steps as of Phase 1. The inventory test fails if one is removed, renamed or reordered. |
| `tools/validate.sh` | Unchanged commands, now each wrapped in `step <groups> <title>`. With no environment it runs every step, exactly as before. |

## The required check

`validate` is the only required status check (ruleset "Protect main branch", GitHub Actions). It is now an aggregate job that always runs:

```
classify (ubuntu)  ->  validation (macOS, only if the classification selects groups)  ->  validate (ubuntu, if: always())
```

`validate` passes only if `classify` succeeded and published a well-formed decision, and `validation` succeeded when the decision required it, or was
`skipped` when the decision selected nothing. Failed, cancelled, missing and unexpectedly skipped or succeeded jobs, malformed outputs and a
"full" decision that does not select every group all fail it. `validation.yml` has no path filter, so the check always reports.

Full validation (`HARPOON_VALIDATE_GROUPS=all`, byte-for-byte the local command) runs for: push to `main`, `workflow_dispatch`, `schedule`, release and merge-queue events,
PRs whose base is not `main`, PRs from `release/*`, `rc/*` or `chore/prepare-*`, an empty or unobtainable diff, any unknown path, and any change to
`tools/ci/**`, `tools/validate.sh` or `validation.yml`.

## Groups and the change-impact matrix

Groups (`tools/validate.sh`): `build` (Swift runtime), `runtime` (the harpoon/tools regression suites, 25 steps), `workflows` and `vmworkflows`
(the two steps that read workflow files), `release` (release preflight), `frontend` (npm ci, tests, build), `tauri` (cargo check, cargo test).
Selecting `runtime` or `tauri` also selects `build`; `tauri` also selects `frontend` (`src-tauri` embeds `../dist`, and `build.rs` consumes `harpoon/build/harpoon`).

| Changed path | Why it matters (what reads it) | Groups selected | CodeQL Swift | DMG |
|---|---|---|---|---|
| `docs/**` (except below), root `*.md`, `LICENSE`, issue templates | read by no validation step (enforced by `test_ci.py`) | none | no | no |
| `docs/configuration.md` | `regression-config-precedence.sh` | runtime | no | no |
| `ui/harpoon-desktop/src/**`, `index.html`, `vite.config.ts`, `tsconfig*`, `assets/` | frontend tests and build; embedded by Tauri | frontend, tauri | no | yes |
| `src/lib/{lifecycle.ts,lifecycle.test.mjs,diskCapacity.ts}` | also compiled by `regression-runtime-classification.sh` | + runtime | no | yes |
| `package.json`, `package-lock.json` | frontend; `version:check` reads both | frontend, tauri, release | no | yes |
| `ui/harpoon-desktop/scripts/**` | `node --check`, `bash -n` in release preflight | release (+ runtime for `.sh`) | no | yes |
| `src-tauri/**` incl. `Cargo.toml`, `Cargo.lock` | cargo check/test; `version:check`; preflight greps `tauri.conf.json`, `build.rs` | build, frontend, tauri, release | no | yes |
| `src-tauri/src/runtime_state.rs` | also compiled by the classification suite | + runtime | no | yes |
| `deploy*/**` (six crates) | `src-tauri` path dependencies (checked against its `Cargo.toml` by `test_ci.py`) | build, frontend, tauri | no | yes |
| `harpoon/**` | Swift runtime and every regression suite; `build.rs` consumes the binary | build, runtime, release, frontend, tauri (= all but the workflow-only groups) | `Sources/`, `build.sh`, `MIN_MACOS`, `entitlements.plist`, any `*.swift` | build inputs only |
| `tools/guest-builder/**` | guest stale-runtime, resource-safeguard and asset suites; preflight | runtime, release | no | yes |
| `assets/**` | asset-resolution suite; preflight; `build.rs` | runtime, release, build, frontend, tauri | no | yes |
| `tools/release/**`, `verify-bundle.sh`, `check-*.sh`, `release-preflight.sh` | release preflight and its mocked-GitHub suites | release (+ runtime for `.sh`) | no | yes |
| `tools/vm-test-guard.py`, `vm-guard-reexec.sh`, `vm-backed-tests.txt` | VM containment suite | runtime, vmworkflows | no | no |
| any `*.sh` anywhere | `regression-vm-test-guard.sh` inventories `git ls-files '*.sh'`; syntax checks | runtime (an unknown directory is still full) | no | no |
| `.github/workflows/stage-7-*.yml`, `stage-8-*.yml` | VM containment checks their sweep step | workflows, vmworkflows | no | no |
| other `.github/workflows/*.yml` | `regression-lifecycle-safety.py` globs all workflows | workflows | `codeql.yml` only | `universal-dmg.yml` only |
| `.github/dependabot.yml` | read by nothing in validation | none | no | no |
| `tools/ci/**`, `tools/validate.sh`, `validation.yml` | the classifier and the orchestration | **all (full)** | yes | yes |
| anything else (`init`, `.gitignore`, root `package.json`, other `tools/**`, new top-level paths) | not traced | **all (full)** | yes | yes |

Decisions that are deliberately conservative: renames count both paths, deletions count, a diff that cannot be read is full, an empty PR diff is full,
and a Cargo or npm dependency update is a packaging change (the DMG job still runs for it).

## CodeQL

* JavaScript/TypeScript and Rust (self-hosted runner, no build) are unchanged and always run.
* `Analyze (swift)` is its own job (same check name) gated by classification. It runs on `main`, on the weekly schedule, on manual runs, and on PRs that touch
  Swift inputs, CodeQL configuration or anything unclassified. It is skipped only when classification explicitly reports `false`; a failed classification runs the analysis.
  The analysis still compiles the real sources under the tracer. No cached binary is used.
* The check is not required, so a skipped Swift analysis cannot block a merge, and `main` still receives the full analysis.

### The roughly 40x Swift instrumentation overhead (investigated, not changed)

Facts from the logs of run 50104577054: the uninstrumented `harpoon/build.sh` takes 30 s in `validate`; under CodeQL it takes 19 min 28 s.
The tracer is injected with `DYLD_INSERT_LIBRARIES=.../libtrace.dylib` and the extractor runs with `CODEQL_EXTRACTOR_SWIFT_THREADS=3`, `RAM=6144`.
`build.sh` issues one `swiftc` invocation over 34 source files for one slice, so extraction cannot be spread across invocations.
`codeql.yml` uses `macos-latest` (image `macos-26-arm64`) while validation uses `macos-15`.
Not established: how the time divides between the extractor and the frontend. Candidates for a later, separately reviewed change: measuring a single run with extractor
diagnostics, comparing against `macos-15`, and whether a debug-optimisation build under the tracer is equally representative. None is applied here.

## Dependabot

Minor and patch updates are grouped per ecosystem (`npm-minor-patch`, `cargo-minor-patch`, `actions-minor-patch`). `codeql-action` init, analyze and upload-sarif
form one group including majors so they stay synchronised. Majors, `@tauri-apps/*`, `tauri*`, `objc2*`, `rusqlite`, `libsqlite3-sys`, `vite` and `@vitejs/*` remain one PR each.
The `@vitejs/plugin-react` 6.x ignore is preserved. The six deployment crates have no Dependabot entry; covering them is a separate task.
Existing Dependabot PRs were not touched; Dependabot may supersede some of them on its own once this lands.

## Local use

```
python3 -I tools/ci/test_ci.py                       # classifier, gate, inventory
git diff --name-status -M origin/main | python3 tools/ci/classify.py --files-from -
HARPOON_VALIDATE_LIST=1 sh tools/validate.sh          # step inventory with selection; runs nothing
sh tools/validate.sh                                  # complete validation (unchanged)
```

## Rollback

Revert the Phase 1 merge commit. That restores the single `validate` job running `sh tools/validate.sh`, the matrix CodeQL workflow, the path-filtered DMG workflow
and the previous Dependabot configuration. The required check keeps its name throughout, so no repository setting needs to change either way.
