# Runtime logging

How big `harpoon.log` can get, how it is rotated, and how diagnostics read it. Written for UC-003: a production engine's log reached 684,078,451
bytes in about 17 days, roughly 623 MB of it in a three-day burst of per-request lines, and one `harpoon status --json` then peaked at about 1.38 GB
because it read the whole file into a `String`. Ownership is [runtime ownership](runtime-ownership.md); how a state is decided is [runtime state](runtime-state.md).

## Where the log comes from

`harpoon start` opens `harpoon.log` and hands that one open file to the engine as its standard output **and** standard error. Everything the engine
logs, including a plain `fputs(stderr)`, therefore lands in it through a single inherited descriptor. The engine is the only continuous writer. A
foreground `harpoon run` writes to the terminal, or to wherever the person redirected it, and nothing of Harpoon's rotates that.

## Rotation

| | |
|---|---|
| Who | The **engine**, while it runs. The launcher also moves the previous run's log into the history before each start. |
| When | When the file the engine writes to reaches **16 MiB**. The size is looked at after every 256 KiB written, so one file can overshoot by about that much. |
| History kept | **3** files: `harpoon.log.1` (newest) … `harpoon.log.3` (oldest, dropped at the next rotation). |
| Most it can hold | (3 + 1) × 16 MiB = **64 MiB**, plus the overshoot. Rotation is renames only: no byte is copied, so it needs **no temporary disk**. |
| Overrides | `HARPOON_LOG_MAX_BYTES` (64 KiB to 1 GiB) and `HARPOON_LOG_KEEP` (1 to 9). A value that is not a number in range is ignored. |

Why these numbers: the measured steady state is about 2.2 MB a day, so 16 MiB is about a week of an idle engine in one file, and four files cover about a
month of history. 16 MiB keeps `harpoon logs`, `tail` and an editor instant. 64 MiB in all is small next to the persistent disk (the smallest is 2 GiB) and
three orders of magnitude under the log that was observed.

### How it works, and what it does not assume

Renaming a file that a process has open does not move that process: it keeps writing to the renamed file. So the engine does not rely on the rename.
To rotate, it (under one lock, so concurrent writers see a single moment of change):

1. creates `harpoon.log.next` (exclusive, mode 0600);
2. renames `harpoon.log` → `.1` → `.2` → `.3` (the oldest is unlinked first);
3. renames `.next` to `harpoon.log`;
4. `dup2()`s the new file over its own descriptor 2, so every writer in the process follows at once;
5. writes `HARPOON_LOG_ROTATED generation=N previousBytes=… keep=… maxBytes=…` as the new file's first line.

The file is always opened for append, so the launcher's truncation or a shared offset can never leave a hole. A child process that inherited the old descriptor
keeps the old file until it exits, which is bounded by its own lifetime.

Rotation applies only when the engine's stderr **is** `harpoon.log` (same device and inode). It starts only after the engine owns the namespace, so an engine that
was refused (`HARPOON_ALREADY_RUNNING`) never touches the running engine's log or markers.

### Failure and interruption

- A rotation that fails (a read-only or full directory, a permission change) **never takes the engine down**. Nothing changes, the log keeps growing, the
  attempt is retried every 60 seconds, and the failure is written once per 10 minutes as `HARPOON_LOG_ROTATE_FAILED errno=…`. The bound does not hold while it fails.
- A write that fails (a full disk) is dropped; logging never throws or blocks the engine on an error.
- If the engine is killed mid-rotation, every step was a rename, so nothing is half-written: at worst `harpoon.log` is briefly absent (the next start creates it),
  one history slot is empty, or a stale `harpoon.log.next` remains (removed by the next start and by the next rotation). The oldest file may have been dropped.
- The first line of a killed engine's active file may end without a newline.

## What diagnostics read

No diagnostic reads the whole log. A read costs the same whether the log is 1 MiB or 684 MB.

| Reader | Needs | Reads |
|---|---|---|
| `harpoon status` (`statusSnapshot`), `doctor`, `mgmt`, `syncGuestFilesystem` | Whether this engine session has said `HARPOON_RUNNING`, `HARPOON_MGMT_READY`, `SHUTDOWN_INITIATED` | **`runtime.markers`** (see below); for an engine that predates it, a bounded window: the first and last 256 KiB of the log |
| management failure reason | The last `HARPOON_MGMT_` line | The last 256 KiB |
| `harpoon start` wait loop and its failure tail | What this start just wrote | The first and last 256 KiB; the last 8 or 16 KiB for the tail |
| `harpoon logs --lines N` | The last N lines | `tail -n N` (constant memory) |
| `harpoon logs` | The whole log, on purpose | Copied in 64 KiB chunks to standard output |
| Desktop (Diagnostics, log tail) | Recent lines | `harpoon logs --lines N`; unchanged |

### Session markers (`runtime.markers`)

A fact the engine states **once** at boot (`HARPOON_RUNNING`) would rotate out of a long-lived log, so the engine records three fixed words in a tiny file next to
`runtime.json`:

```
session <pid> <engine start, seconds since 1970>
HARPOON_RUNNING <time>
HARPOON_MGMT_READY <time>
SHUTDOWN_INITIATED <time>
```

Only those three names are accepted, the file is replaced atomically (temp file and rename), and a reader reads at most 16 KiB of it. It is created when the
engine takes ownership of the namespace and rewritten on each new marker.

**A marker belongs to the session that wrote it.** A reader uses the file only if that pid is alive, is a Harpoon engine, and started when the file says. A file left by an
engine that has exited (a crash, a normal stop), or whose pid was reused, is history and is ignored. So `SHUTDOWN_INITIATED` from an earlier run can never make a new
engine look as if it is stopping, and an old failure line in `harpoon.log.1` is never read at all. The failure the runtime *reports* (`failure` in `status`) comes from
`runtime.json`, not from log text.

An engine that was started by an older build has no markers file; for it the readers fall back to the bounded window above, which keeps working for the one-session
log such a build writes. That fallback applies only while that engine is alive.

## Log volume

Every Docker API request used to write four to six lines (`BRIDGE_ACCEPT`, `BRIDGE_VSOCK_CONNECTED`, `HARPOON_HTTP_REQUEST`, `proxy start streaming`, …), and the
management and balloon bridges and the port synchronizer wrote per-connection and per-10-second lines. They are now **trace** lines, written only with
`HARPOON_LOG_TRACE=1` in the engine's environment:

- `BRIDGE_ACCEPT`, `BRIDGE_VSOCK_CONNECTED`, `HARPOON_HTTP_REQUEST`, `HARPOON_HTTP_HIJACK`, `HARPOON_TRANSLATION_APPLIED` (Docker bridge)
- `HARPOON_MGMT_ACCEPT`, `HARPOON_MGMT_VSOCK_CONNECTED`, `HARPOON_TRANSLATION_REQUEST`, `…_CLIENT_FLAGS`, `…_NO_CHANGE` (management bridge)
- `HARPOON_BALLOON_CONTROL_ACCEPT`, `…_READ`, `…_EOF`, `…_LINE`, `HARPOON_BALLOON_TARGET_REQUEST`
- `HARPOON_PORT_SYNC_START` and `HARPOON_PORT_VSOCK_CONNECT` (every 10 seconds), and `HARPOON_PORT_SYNC_RESULT` **unless it differs from the previous one**

Everything else is unchanged and still always logged: every failure (`…_FAILED`, `…_FAILURE`, `BRIDGE_CLOSE` with a reason, `BRIDGE_BUSY`, `…_REJECT`,
`…_FALLBACK`), lifecycle transitions (`HARPOON_RUNNING`, `SHUTDOWN_INITIATED`, `HARPOON_STATE`), port forwards starting, stopping or failing, ownership decisions.
A changed port sync result is logged, so a container starting or stopping is visible at normal verbosity.

## Limits

- Rotation does not apply to a foreground `harpoon run` whose stderr is a terminal or the person's own file; bound that yourself.
- While a rotation keeps failing, the log is not bounded. The failure is in the log and is retried.
- A request burst at normal verbosity is now only its failures. With `HARPOON_LOG_TRACE=1` a burst can still fill 16 MiB quickly and rotate often; the history then holds minutes, not days.
- An engine started before this change keeps its single unbounded log until it is restarted; `harpoon status` reads that log in bounded windows regardless.
- The bounded fallback window can miss a one-time marker that lies between the first and last 256 KiB of a **legacy** log. That affects only readiness when Docker cannot be probed from a sandboxed caller.

## Tests

| Script | What it proves |
|---|---|
| `harpoon/regression-runtime-log.sh` | `RuntimeLog.swift` behaviour (policy bounds, rotation chain, retention, concurrent writers during rotation, rotation failure and retry, abnormal termination by `SIGKILL` at random points, normal shutdown, marker staleness) with mutation checks; peak memory and time of the diagnostic reads of a 1 MiB, 100 MiB and 684,078,451-byte log (sparse fixtures); and, through the built binary, `status`, `logs` and a start's rotation in a private namespace. |

CI additionally measures the whole-file read at 684 MB, which a development Mac with little free memory is not asked to do.
