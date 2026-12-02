# Runtime state

What `harpoon status` reports, how the state is decided, and how the desktop, `harpoon doctor` and scripts should read it. Written for
UC-002: a live engine whose Docker, management and control sockets and lock had vanished was reported as `starting` indefinitely, the
desktop waited out its startup timeout, and `harpoon doctor` reported 16 passed, 0 warnings, 0 failures. Disk and namespace *ownership*
(what stops a second engine) is [runtime ownership](runtime-ownership.md); this page is about *reporting*.

## States

| State | Meaning | `live` | Start offered |
|---|---|---|---|
| `stopped` | Nothing is running and nothing claims to be. An intentional stop is not an alarm. | false | yes |
| `starting` | An engine is alive, not ready, and **younger than the startup grace** (180 s: the engine abandons a boot after 120 s, plus launch and provisioning). It may still become ready. | true | no |
| `running` | An engine is alive and Docker answers. `reasons` may still list missing endpoints (see below). | true | no |
| `stopping` | An engine is alive and a stop was requested (the stop file exists). | true | no |
| `stale` | Runtime metadata names a process that is not a live Harpoon, and nothing else is alive. | false | yes |
| `failed` | Nothing is alive and the runtime recorded a failure. | false | yes |
| `degraded` | **Either** an engine is alive, older than the startup grace, and not ready (`live: true`), **or** a socket exists with no engine behind it (`live: false`). | see left | only when `live` is false |

`stopping` is new in what `status` produces; consumers already tolerated it. No other state was added. `booting` appears in some consumers
but `status` has never produced it.

**`live` is the field to act on.** It is true whenever an engine process or a lock holder exists. Whatever `state` says, nothing may start
another engine, or assume the workloads are gone, while `live` is true. A `degraded` status from a runtime that does not send `live`
(one older than this change) must be treated as live.

## How a state is decided

Evidence is cheap on purpose: the status is polled every few seconds. It is gathered by `statusSnapshot()` and decided by the pure function
`RuntimeClassifier.classify` (`harpoon/Sources/RuntimeClassification.swift`), in this order:

1. **Live** means: `runtime.pid` names a live Harpoon process, **or** the namespace lock (or the legacy lock) is held.
2. If live and a stop was requested: `stopping`.
3. If live and the Docker socket exists and answers: `running`.
4. If live and Docker readiness cannot be probed (a sandboxed caller): `starting` with `docker-readiness-unverified`. It is never called ready,
   and never called degraded without evidence.
5. If live and not ready: the engine's **age** decides. Younger than the grace: `starting`. Not younger: `degraded` with the reasons below.
   If the age cannot be established: `starting` with `process-age-unknown`, because an engine is not accused without evidence.
6. If not live: a recorded failure is `failed`; a pid file naming nothing alive is `stale`; a Docker socket is `degraded` (`live: false`);
   otherwise `stopped`.

**Age** comes from the best source available: the engine process's own start time (`ageSource: process`); else the start time of whatever holds
the lock (`lock-holder`, for a foreground `run` engine with no pid file); else the start time recorded in `runtime.json`
(`recorded-start`). A lock *file's* timestamp is never used: the file is reused across restarts.

A missing socket never makes a live engine `stopped`, and a live process never makes an engine `running`: readiness is Docker answering.
The state is derived on every call and never latched, so an engine that regains its endpoints is `running` on the next status.

Only inside a test namespace (`HARPOON_TEST_TMPDIR`), `HARPOON_TEST_STARTUP_GRACE=<seconds>` shortens the grace so tests need not wait three
minutes. It has no effect elsewhere.

## `harpoon status --json`

Everything that existed is unchanged. Added:

| Field | Meaning |
|---|---|
| `reasons` | Array of stable codes (below). Empty for a clean `running` or `stopped`. |
| `missingEndpoints` | Subset of `["docker", "management", "control"]` whose socket pathname does not exist. |
| `live` | See above. |
| `stopRequested` | The stop file exists. |
| `startupGraceSeconds` | The grace in force. |
| `endpoints` | `{docker, management, control}`, each `{path, exists}`; `docker` and `management` also have `answers`. |
| `processAgeSeconds`, `ageSource` | Age of the engine and where it came from; absent when it cannot be established. |
| `verification` | Only with `--verify`: `{complete, socketOwnerPids, diskWriterPids, uninspectablePids}`. |

`harpoon status` still exits 0 for every state, as before. `harpoon doctor` exits 1 when anything FAILs.

### Reason codes

A consumer that does not know a code must treat it as informational.

| Code | Where | Meaning |
|---|---|---|
| `startup-in-progress` | starting | Alive, younger than the grace. |
| `process-age-unknown` | starting | The engine's age could not be established. |
| `docker-readiness-unverified` | starting | Docker could not be probed from this caller. |
| `engine-not-ready-after-startup` | degraded | Alive, older than the grace, still not ready. |
| `docker-socket-missing` | degraded | The Docker socket pathname does not exist. |
| `docker-not-answering` | degraded | The Docker socket exists but the daemon does not answer. |
| `management-socket-missing` | degraded, running | The management socket pathname does not exist. |
| `control-socket-missing` | degraded, running | The control socket pathname does not exist. |
| `lock-not-held` | any live | The engine is alive but the namespace lock is missing or not held. The lock is not the ownership authority. |
| `pid-file-stale` | live or stale | `runtime.pid` names something that is not a live Harpoon. |
| `pid-file-missing` | live | A lock holder with no pid file (a foreground `run`). |
| `stop-requested` | stopping | The stop file exists. |
| `socket-without-runtime` | degraded (`live: false`) | A leftover socket with nothing behind it. |
| `runtime-failure-recorded` | failed | The runtime recorded a failure. |
| `engine-found-without-metadata` | degraded (`--verify`) | The runtime files say nothing is running; a process owns the endpoints or has the disk open for writing. |
| `ownership-mismatch` | any live (`--verify`) | The recorded pid is not the process that owns the endpoints. |
| `ownership-unverifiable` | any (`--verify`) | A process of this user could not be inspected, so the answer rests on what could be seen. |

A `running` engine whose **management** or **control** socket is missing stays `running` (Docker serves, and scripts and the desktop wait for
`running`), with the reason listed; the desktop already shows a banner for `running` with `mgmtReady: false`.

## `--verify`: looking at processes

`harpoon status --verify` (and `--json --verify`) adds the process scan from [runtime ownership](runtime-ownership.md). It can find what the
runtime files cannot: an engine whose pid file and runtime.json are gone. It reads every process's descriptors, so it is **not** for polling:
about 120 ms against about 20 ms for a plain status (measured on a development Mac). `harpoon doctor` always uses it, and the desktop uses it
once, before it decides to start an engine. The scan only ever *adds* evidence of a live engine or says it could not tell; it never turns a live
engine into a stopped one. A `stopped` answer with `ownership-unverifiable` rests on the runtime files alone, and says so.

## What each consumer does

**Desktop.** At launch it reads the status. If the state is `stopped` or `stale` it takes one verified status before starting anything. A live
engine that cannot be reached completes the bootstrap as *unreachable* (not as a failed start, and not as a timeout), names the missing
endpoints and the engine's PID and age, says the applications may still be serving, and offers **Open Diagnostics** and **Check again**. It
never offers Start, never starts another engine, and never stops, restarts or repairs the one it found. Start stays unavailable until the
status says nothing is alive: a plain poll (which only reads the runtime files) cannot clear an unreachable result that a process scan found, or
that a startup deadline reached with the engine still alive (its age unknown); only Docker answering, a recorded failure, or **Check again** (which
looks at the processes) can. A startup wait that runs out of time with an engine alive reports it unreachable, not "startup timed out". The Deployments views are told "not ready", never "stopped". The header badge reads DEGRADED. If the same
engine regains Docker, the next status moves the window to ready by itself.

**`harpoon doctor`.** Always verified. A live engine that cannot be reached produces a prominent `FAIL  RUNTIME UNREACHABLE` line and one FAIL per
missing endpoint, first in the output, and exit code 1. The runtime files disagreeing with the observed processes (`engine-found-without-metadata`,
`ownership-mismatch`) are FAILs; a missing lock or stale pid file beside a live engine, a missing control socket, and ownership that could not be
fully verified are WARNs. It never says "VM stopped" about an engine that is alive. An intentionally stopped runtime still produces no runtime alarm.
The summary line keeps the format the desktop parses.

**`harpoon start`.** Unchanged in behavior: it refuses (exit 10) while an engine is alive, by pid file or, with no pid file, by the ownership scan.
**`harpoon disk resize|expand`** treat a live, unreachable engine as busy and change nothing.

**Scripts.** Read `state` as before; check `live` before acting on `degraded`; ignore reason codes you do not know.

## Recovery

Nothing here repairs anything. A missing socket under a live engine cannot be recreated from outside (a new socket is a different listener from the
one the engine holds). To restore the endpoints: back up what you rely on (a Postgres container's `pg_dump` works through its forwarded port),
stop the engine in a controlled way (`harpoon stop`), confirm the engine and its virtualization helper have exited, and start it again;
containers with restart policy `no` need starting. See [runtime ownership](runtime-ownership.md) for what the new engine checks first.

## Limits

- `stopped` from a plain status rests on the runtime files. Use `--verify` (doctor does) to look at processes. The scan cannot see other users'
  processes, so a root-owned engine would not be found.
- The grace is a constant (180 s). An engine that is still not ready after it is reported degraded even if it would have recovered given longer.
- The existing full-log read in `statusSnapshot` (for `HARPOON_RUNNING`) is unchanged; its cost and the runtime log rotation are UC-003.
- The state says nothing about whether applications are serving; only the engine and its endpoints. A degraded engine's applications may be fine.

## Tests

| Script | What it proves |
|---|---|
| `harpoon/regression-runtime-classification.sh` | The Swift classifier, the desktop's Rust decision module and the UI's TypeScript logic, each with its tests and then mutation checks (21) showing each rule is necessary. |
| `harpoon/regression-runtime-state.sh` | End to end through the built binary, in private namespaces with a stand-in engine: stopped, starting, startup that outlives the grace, **the original UC-001 incident** (degraded, live, three endpoints named, `start` refuses and spawns nothing, doctor exits 1), recovery, a missing management socket, a missing Docker socket, a missing lock, stale metadata, stopping, an engine whose runtime files are gone, and the cost of a polled and a verified status. |
