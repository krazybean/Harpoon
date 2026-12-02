# Unreleased changes (after v2.0.0-rc.5)

Changes merged to `main` after the [v2.0.0-rc.5 testing prerelease](v2.0.0-rc.5.md) (source commit `c5d2cb8`) that are not in any published release. The changes recorded so far are below.

When a change lands that users or testers should know about, add a section below with its behavior, its evidence and its limits. Do not describe a change as released until a tagged release contains it.

What shipped in rc.5 (everything merged after rc.4) is in the [rc.5 notes](v2.0.0-rc.5.md); what shipped in rc.4 is in [changes since rc.3](changes-since-rc.3.md). The baseline for the stable 2.0.0 draft is rc.5 as a testing build only; see the [v2.0.0 draft notes](v2.0.0.md).

## Bounded runtime logging (UC-003)

A production engine's `harpoon.log` reached 684 MB in about 17 days (about 623 MB of it in a three-day burst of per-request lines), rotation happened only when
`harpoon start` ran, and one `harpoon status --json` read the whole file into a `String` and peaked at about 1.38 GB.

In `main` only (no release contains it):

- **The engine rotates its own log while it runs**: at 16 MiB, keeping 3 older files (64 MiB at most), by renames and a `dup2` of its own stderr (renaming a file does
  not move a process that has it open). A failed rotation never stops the engine; it is retried and reported. `HARPOON_LOG_MAX_BYTES` and `HARPOON_LOG_KEEP` override.
- **No diagnostic reads the whole log.** Readiness and shutdown markers the engine states once are kept in a small `runtime.markers` file that belongs to one engine
  session, so an old failure or marker can never be read as the current runtime's. Other reads are bounded windows or `tail`.
- **Routine per-request and per-connection lines are trace lines** (`HARPOON_LOG_TRACE=1`); failures, lifecycle lines and a changed port-sync result are still always logged.
- Compatibility: `status`, `doctor`, `logs` and the desktop's diagnostics keep their output and their meaning. See [runtime logging](../runtime-logging.md).

Limits: an engine already running keeps its unbounded log until it restarts (its reads are bounded now); rotation does not apply to a foreground `harpoon run` writing to a terminal.

## Runtime ownership and admission safety (UC-001)

An engine whose `/tmp` lock file and sockets had disappeared kept serving, while status reported "starting" and doctor reported nothing wrong. The cause of the *sockets* disappearing is **not established**; the lock file and the memory reservation are plain files that macOS's daily `/tmp` housekeeping is built to remove. **rc.5 and every earlier build have this weakness.**

What changes, in `main` only (no release contains it):

- The namespace lock, the CLI lifecycle lock and the memory-admission registry move to `~/Library/Application Support/Harpoon/run/` (private, validated). Public socket paths and Docker contexts are unchanged.
- A start is refused (exit 10) when another process has the disk image open for writing, or holds a socket bound to the namespace's endpoints, even if its lock file and the socket's name are gone; and (exit 12) when that cannot be established.
- Existing disks are changed (`disk resize`, `disk expand`) only through one locked descriptor of the planned inode; new disks are created atomically and never over or through anything.
- A socket is removed only when it is provably stale. A failed connection no longer authorizes removal.
- A start failure that the framework reports as `VZErrorDomain 2` gets an added sentence **only** when a process that started earlier has the disk open for writing.
- An isolated test namespace refuses the production disk named through `--disk`, by alias or hard link. `install.sh` and `uninstall.sh` refuse while `runtime.pid` names a live engine or anything holds the disk image open for writing or a lock open, and refuse if they cannot check.
- `harpoon start` and the engine wait up to a few seconds for a previous engine's virtualization helper to finish exiting before refusing, so a restart is not mistaken for a competitor. The legacy `/tmp/harpoon.lock` is taken (created if absent) at startup so older tools still see the engine; nothing depends on it and it is not recreated while the engine runs.

Limits: the scan is a snapshot and cannot see other users' processes; exclusive attachment of the disk itself is provided by Virtualization.framework, observed on macOS 27.0.1 only. Moving from a build that predates this needs a controlled shutdown of the old engine and confirmation that its virtualization helper has exited. See [runtime ownership](../runtime-ownership.md) for the guarantees, the migration steps and the evidence. Not changed: status and doctor wording, log rotation, automatic socket repair.

## Runtime state reporting for an engine that is alive but unreachable (UC-002)

An engine whose Docker, management and control sockets and lock had vanished while it kept running was reported as `starting` indefinitely, the desktop waited out its 60-second startup timeout, and `harpoon doctor` reported 16 passed, 0 warnings, 0 failures. **rc.5 and earlier builds do this.**

What changes, in `main` only (no release contains it):

- **`harpoon status`** reports `degraded` (with `live: true`) for an engine that is alive, older than a 180-second startup grace, and not ready, with machine-readable `reasons` and `missingEndpoints`; `starting` now means an engine that is genuinely still within its grace; `stopping` is reported when a stop was requested. New `--verify` adds a process scan (about 120 ms, never polled) that finds an engine whose runtime files are gone. `status --json` gains `reasons`, `missingEndpoints`, `live`, `stopRequested`, `startupGraceSeconds`, `endpoints`, `processAgeSeconds`, `ageSource` and, with `--verify`, `verification`; nothing that existed changed. A running engine with only its management or control socket missing stays `running`, with the reason.
- **The desktop** stops waiting as soon as it identifies such an engine, says which endpoints are missing and that the applications may still be serving, never starts a second engine, and never stops, restarts or repairs the one it found. Start is unavailable, the Deployments views are told "not ready" (not "stopped"), and the window returns to ready by itself when Docker answers.
- **`harpoon doctor`** exits 1 with a prominent `FAIL  RUNTIME UNREACHABLE` first, a FAIL for each missing endpoint, and FAIL or WARN for disagreements between the runtime files and the observed processes. It never says "VM stopped" about a live engine. An intentionally stopped runtime is still clean.
- `harpoon disk resize|expand` treat a live, unreachable engine as busy.

Compatibility, the full reason-code list and the limits are in [runtime state](../runtime-state.md). Not changed: log reads and rotation (UC-003), automatic socket repair, any restart or stop of a degraded engine.
