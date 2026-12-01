# rc.5 acceptance checklist

Status: **plan only. No item below has been run for rc.5, and none is waived.** It consolidates the gates in the [rc.5 notes](v2.0.0-rc.5.md), the [2.0.0 draft](v2.0.0.md#release-gates) and the [startup reliability gate](v2.0.0-startup-reliability.md). It adds no new scope.

Every result recorded against this list must say which build it used (DMG SHA-256 once one exists), the Mac model and macOS version, the date, and the exact commands, and must keep failures visible. A development build proves nothing about the packaged application.

## Environments

| Id | What | Why it is needed |
|---|---|---|
| **A** | An Apple Silicon Mac with **no Harpoon state** (never installed, or a fresh macOS user and a Mac with nothing on port 7480 or `/tmp/harpoon-*.sock`) | Fresh install, first launch, packaged OAuth and Collectiv, restart persistence, upgrade/rollback, expansion and cleanup, and Mac A of the 30-cycle campaign |
| **B** | A second Apple Silicon Mac | Mac B of the 30-cycle campaign |
| **R** | A dedicated Mac for the self-hosted runner (may be A or B only while no production engine runs on it) | Stage 7 |
| **P** | The development or production Mac that already serves applications | **Not an acceptance environment.** The packaged desktop cannot be isolated here: it never reads `HARPOON_TEST_TMPDIR` (a release build ignores it by design), its sockets are `/tmp/harpoon-docker.sock` and `/tmp/harpoon-mgmt.sock`, its state is `~/Library/Application Support/Harpoon` and `com.harpoon.desktop`, and the router port 7480 is fixed. The VM guard refuses to run while a production engine holds the lock. |

Nothing in this plan stops, restarts or replaces anything on P.

## The checklist

Order matters where a step needs the one before it. **Script** names an existing script; **manual** means no script exists.

| # | Criterion | Environment | Script or method | Can share with |
|---|---|---|---|---|
| 1 | **DMG integrity, signature, notarization, stapling, Gatekeeper.** Built by `universal-dmg.yml`, then signed and notarized without rebuilding, then verified. | Build host, then A for `spctl` | `tools/release/macos/sign-existing-dmg.sh` (stages: sign, `--sign-dmg`, `--submit-to-apple`), `tools/release/macos/verify-release-assets.sh`, `tools/release/macos/verify-signatures.sh`, `tools/verify-bundle.sh`, `tools/check-release-bundle-capabilities.sh`. CI: `signing-tooling` covers the scripts, not the artifact. Gatekeeper on a quarantined copy: manual `spctl -a -vv`, `xcrun stapler validate`. | Nothing. This produces the artifact the rest depend on. |
| 2 | **Fresh install** of that DMG on a separate Apple Silicon Mac | A | **Manual** (drag to Applications, first open without any Gatekeeper override) | 3 to 5 follow it in one session |
| 3 | **First launch and runtime readiness**: the desktop starts the runtime, Docker reaches ready, `harpoon doctor` has no failure, the `harpoon` Docker context exists | A | `harpoon doctor` and `harpoon status --json` (scripts exist); the first-launch UI check is **manual** | Combine with 2 |
| 4 | **Docker container execution**: `docker run --rm alpine:3.20 echo OK` (pull needs internet) | A | **Manual** command (the same check rc.4 used) | Combine with 3 |
| 5 | **Guest networking and gateway routing**: a published port answers on loopback, the app router on `:7480` answers, `<id>.harpoon.localhost:7480` routes | A | Loopback publish: `harpoon/regression-loopback-publish.sh` runs against a development runtime, not the packaged app. Router and hostname checks: **manual** with `curl -H "Host: …" http://127.0.0.1:7480/`. | Combine with 6 (an application is needed to route to) |
| 6 | **Packaged Collectiv deployment using isolated test data**: register the source in the packaged desktop, deploy with its confirmation, application reachable. Use a disposable database and no production data. The deployment must use the packaged desktop's own path, which supplies the guest forward address itself; a hand-run CLI needs `--forward-address <guest address from runtime.json forwardTarget>` or the marker-free preliminary check refuses. | A | **Manual.** `tools/deploy-acceptance/real_docker_acceptance.py` exercises replacement and recovery with a disposable busybox application through the CLI against an engine; it is not a packaged-desktop test. | Combine with 5, 7 and 8 |
| 7 | **Google OAuth with a consistent origin.** Give Collectiv the localhost alias (`HARPOON_LOCALHOST_ALIAS=on`), register `http://localhost:7480` and `http://localhost:7480/api/auth/callback/google` with the provider, then **start sign-in at `http://localhost:7480`** (not at the hostname) with clean cookies. Pass: the callback succeeds with no "State cookie was missing". The 2026-11-19 development attempt failed exactly there and was not retried. Use a test OAuth client and a test account. | A | **Manual** (needs a person and a Google test client) | Combine with 6 |
| 8 | **Application and database persistence after restart**: quit and relaunch Harpoon, then stop and start the runtime; the application and its disposable database answer and the data written before are present; a `restart: unless-stopped` application returns without a deploy | A | **Manual.** rc.4's hard-kill recovery ran as a script against a disposable runtime, not from the app. | Combine with 6 and 7; do it last |
| 9 | **Storage: visibility, expansion and cleanup.** Resources shows the disk meter and Storage Breakdown; `harpoon disk expand` (user-confirmed) works; Clean Up Review then Apply on **disposable** artifacts removes only what the Review showed and a second Review finds nothing; cache stage `after-images` is exercised if images hold cache | A | `harpoon/regression-disk-expand.sh`, `harpoon/regression-disk-reclaim.sh` (stand-in doubles, development only); the packaged flow is **manual**. `tools/stage-8-disk-reclamation-check.sh` is a runner job (see Stage 7). Apply needs the live-change authorization phrase, supplied by the person. | Combine with 6 (it leaves artifacts) |
| 10 | **Stage 7 persistence consistency** | R | `tools/stage-7-consistency-check.sh` via `.github/workflows/stage-7-consistency.yml` (see below) | Nothing: it needs an empty Docker baseline |
| 11 | **Startup reliability: 30 cold start/stop cycles on each of two Macs**, per the [specification](v2.0.0-startup-reliability.md): per-cycle UTC time, model, macOS, free disk, hashes, exit status, VZ diagnostic, status JSON before and after, Docker readiness, UI actionable; recovery rules after any failed start | A and B | **No script exists** (the document says "specification only"). One has to be written and reviewed, or the cycles run by hand and logged. `harpoon/regression-vm-lifecycle.sh` and the VM guard are building blocks, not the campaign. | Run on a copy of the test disk, after 2 to 9, on the same build. Do not mix with other tests in a cycle. |
| 12 | **Upgrade and rollback with disposable data**: install rc.4, `docker run` Alpine, create a named volume with a marker, stop; install rc.5 over it; the marker and image survive and `harpoon doctor` is clean. Then stop rc.5, restore the backed-up data directories, reinstall rc.4: it starts and Docker is ready. Check the alias definition before downgrading (an older Harpoon refuses the reserved name). Docker contexts: `harpoon` context present, stale socket recovery. | A (a copy of the data directories, backed up first) | **Manual**; the minimal checks are written in the [2.0.0 draft](v2.0.0.md#minimal-checks-proposed-for-upgrade-rollback-and-docker-contexts) | Before 2 for the rc.4 half, so it needs its own clean state |

### What can be combined, and what cannot

- **One session on A** can cover 2, 3, 4, 5, 6, 7, 8 and 9, in that order, **if** the machine starts clean and rc.4 was not installed first. Item 12 needs rc.4 installed first, so it is its own clean session (12 before 2), after which item 2's "fresh install" must be repeated on a machine with no state, because an upgrade is not a fresh install. Do not count a combined session as separate passes: each criterion still needs its own recorded result.
- **Item 11** must be separate from everything else: a cycle is stop, start, record. Extra work in the same VM invalidates the cycle's conditions.
- **Item 10** needs an empty Docker baseline, so it cannot share a Mac with a running application.
- **Item 6 and item 7** can share one Collectiv deployment, but OAuth must be tried only after item 5 shows routing works.

### Steps with no script or needing a person

2, 3 (first-launch UI), 4, 5 (router), 6, 7 (a person with a Google test client), 8, 9 (packaged flow and the live-change phrase), 11 (the campaign script), 12, and Gatekeeper on a quarantined download in item 1.

## Stage 7: restoring the macOS self-hosted runner

Nothing here has been done. **Do not register or start a runner without approval.**

**Findings**

- `.github/workflows/stage-7-consistency.yml` runs weekly (Sunday 06:00 UTC) and on dispatch, with `runs-on: [self-hosted, macOS, harpoon]` and a 45-minute timeout. `stage-8-disk-reclamation.yml` is manual and has the same labels.
- GitHub lists one runner for the repository: `vps-b284e85b-harpoon` (`self-hosted, Linux, X64, build`). It cannot run these jobs. No Mac runner is registered, so the last three scheduled runs queued for 24 hours and were cancelled with no steps.
- A runner directory exists on the development Mac (`~/actions-runner/harpoon`, runner name `juancastro-mac-harpoon`, with an installed LaunchAgent plist), but it is **not running and GitHub no longer lists it**, so its credentials should be treated as stale.
- The check refuses on a Mac that is serving: `tools/stage-7-consistency-check.sh` fails with "baseline is not empty; preserved existing containers" if `docker --context harpoon ps -a` shows any container, and the VM guard (`tools/vm-test-guard.py`) refuses with exit 75 when a production engine already holds `/tmp/harpoon.lock`. **Do not restore this runner on the Mac that serves Collectiv, juancastro.me or PostgreSQL.**

**Requirements for the runner Mac**

- Apple Silicon, with Virtualization.framework usable, Xcode command-line tools and a Swift toolchain, Rust (stable), Node 22, Python 3, Git, and network access to the Alpine mirror (the 2026-11-08 run failed at "Build guest assets" on a transient mirror error).
- At least 15 GiB free disk (the VM guard's admission threshold) and normal memory pressure with no swapping.
- No Harpoon engine running and an empty `harpoon` Docker context.
- A user session that stays logged in, because the runner is a per-user service.

**Commands** (run on the runner Mac, as the user that will own it; the URL and token come from the repository's Settings, Actions, Runners page, **New self-hosted runner**, macOS, ARM64; the token is single-use and short-lived and must not be stored):

```sh
# 1. Remove any stale local registration, if one exists
cd ~/actions-runner/harpoon
./svc.sh stop 2>/dev/null; ./svc.sh uninstall 2>/dev/null
./config.sh remove --token <REMOVAL_TOKEN>      # only if it is still registered; otherwise delete the stale .runner/.credentials files by hand

# 2. Register with exactly the labels the workflows request
./config.sh --url https://github.com/krazybean/Harpoon \
            --token <REGISTRATION_TOKEN> \
            --name <mac-name>-harpoon \
            --labels harpoon \
            --work _work                         # macOS and self-hosted are added automatically; the labels become self-hosted,macOS,ARM64,harpoon

# 3. Install and start it as a per-user service
./svc.sh install
./svc.sh start
./svc.sh status
```

**Verify**

```sh
gh api repos/krazybean/Harpoon/actions/runners --jq '.runners[]|"\(.name) \(.status) \([.labels[].name]|join(","))"'
gh workflow run "Stage 7 consistency" --ref main
gh run watch                                      # the job should start within a minute; the guest build and Stage 7 take most of the 45 minutes
```

A pass is a completed run whose "Run Stage 7 persistence consistency check" step succeeded, with the `stage-7-consistency-logs` artifact attached. Record the run id here. Until then Stage 7 stays **STALE, NOT CURRENTLY VERIFIED**.

**Decisions this needs from the owner**

- Which Mac becomes the runner (a dedicated or test Mac, per the findings above).
- Whether to keep the weekly schedule. With no runner, every scheduled run is wasted and shows as cancelled; either restore the runner or disable the schedule. Neither is done here.
- Whether the Linux `build` runner should be left alone. These jobs cannot use it.

## Order of execution

1. Merge the release-preparation PR (documentation and version only).
2. Build the unsigned DMG in CI from the merged commit; confirm the version checks in the workflow pass.
3. Sign, notarize and staple; run the item 1 verifications.
4. Item 12 (upgrade and rollback), on a prepared clean Mac, then reset it to clean.
5. Items 2 to 9 on a clean Mac A.
6. Item 11 on A and B.
7. Item 10 once a runner exists.
8. Only then: fill the deferred values in the [rc.5 notes](v2.0.0-rc.5.md#deferred-until-an-artifact-exists), tag and publish, with approval at each step.
