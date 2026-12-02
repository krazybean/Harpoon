# Runtime ownership and admission safety

This page is about what stops a second engine. How the runtime's state is *reported* (including an engine that is alive but unreachable) is [runtime state](runtime-state.md).

This describes what Harpoon guarantees about who owns the persistent VM disk and the runtime namespace, what it does not, and how to
move from an engine that predates these safeguards. It was written for UC-001: a live engine whose lock file and sockets had vanished
from `/tmp` while it kept serving, which made every ownership check that depended on those names read "nothing is running".

## What is guaranteed, and what is not

| Property | Provided by | Limits |
|---|---|---|
| A persistent disk image is attached by at most one VM at a time | **Virtualization.framework**, which takes an exclusive non-blocking `flock` on the image while a VM runs. Harpoon does not add a lock of its own here; it must not (see below). | Observed on **macOS 27.0.1 only** ([evidence](evidence/uc-001-vz-disk-ownership/README.md)). It is undocumented behavior of the framework, not a contract, and Harpoon supports older macOS versions where it has not been checked. It protects only against VMs started through the framework. |
| A second engine does not start while another writes the disk | A process scan before the VM is built (`ProcessScan`): any other process with the disk image open for writing refuses the start, by device and inode (so a second path, a symlink or a hard link is the same file), whether or not it holds a lock | **A snapshot, not an atomic lock**: a process that opens the file after the scan is not seen, and neither is a file mapped without a descriptor. It cannot inspect processes of other users (for example root daemons): those are reported and tolerated, so a root-owned writer is invisible. A process of this user that cannot be inspected makes the scan *incomplete* and the start is refused. |
| Two engines never share a runtime namespace | A non-blocking `flock` on a lock file in `~/Library/Application Support/Harpoon/run/`, plus the scan refusing any live process that holds a UNIX socket bound to one of the namespace's endpoints (whether or not the socket's name still exists, and whatever disk that process uses) | The lock belongs to the file's inode. Removing the file's *name* does not release it, but a new engine could then create a new lock at that name; the endpoint scan is what still stops it. |
| A socket is not removed unless it is provably stale | `SocketRemoval`, see [endpoint removal](#endpoint-removal-rules) | A check followed by `unlink` has a small window that cannot be closed on macOS; the removal re-checks the node's identity and ownership immediately before. |
| An existing disk is changed only while exclusively owned | `DiskMutation`, see [disk mutation](#disk-mutation) | Advisory locking: a process that ignores `flock` and has the file open is caught only by the scan. |
| A new disk is created at most once and never over anything | `DiskProvisioning`, see [disk mutation](#disk-mutation) | None known. |
| Memory reservations survive housekeeping | The admission registry lives in `~/Library/Application Support/Harpoon/run/admission`, not in `/tmp` | An older engine's registry in `/tmp` is read for the migration period and never modified. |

**Not guaranteed:** protection against an older Harpoon binary that does not take these steps, against a process of another user, against
a non-Harpoon writer that opens the disk after a scan, or against anything on a macOS version where the framework does not lock the image.
The framework's lock is taken by whichever process starts a VM, so on the tested version it should also stop an older Harpoon's VM from
attaching an image a newer one holds, and the reverse. **That was inferred, not tested with an older Harpoon build**, which is why a
controlled shutdown is still required before moving between versions.

### Why Harpoon must not lock the disk image itself

An exclusive `flock` held by Harpoon on the image makes the framework's own lock fail, and **the VM then refuses to start** with
`VZErrorDomain code 2, "Invalid virtual machine configuration. The storage device attachment is invalid."`. A shared lock does the same.
This was measured, including with the lock held by the starting process itself (the first design for this fix did exactly that and was
rejected). The consequence is the structure here: Harpoon takes an exclusive lock on the image only while it changes the file, and releases
it before any VM starts.

## Lock order

Every step is non-blocking except the short admission lock. Nothing is held while waiting for anything else, so there is no cycle.

1. The private lock directory `~/Library/Application Support/Harpoon/run/` is created or checked: a real directory (not a symlink) that this
   user owns and nobody else can write to. Anything else refuses the start (exit 12).
2. The namespace lock `run/harpoon.lock` (`run/harpoon-lifecycle.lock` for the CLI's start/stop serialization).
   Held by another engine: exit 10, `HARPOON_ALREADY_RUNNING`.
3. The legacy lock `/tmp/harpoon.lock` (production only), taken **at startup and created if absent**, so that older tools and older
   binaries still see a running engine. Held by an older engine: exit 10, and its file is never truncated, replaced or removed. It carries
   no safety of its own and nothing depends on it: macOS housekeeping may delete it at any time, and it is **never recreated while the
   engine runs** (nothing revisits it after startup). A test namespace never takes it.
4. The isolated-namespace disk check: a namespace under `HARPOON_TEST_TMPDIR` refuses (exit 5) the production disk named by any route
   (`--disk`, `HARPOON_DISK`, config), by path, symlink, `/tmp` alias or hard link.
5. Provisioning, only when no disk exists (atomic, see below).
6. The process scan for other writers of the disk and other owners of the namespace's endpoints. Held: exit 10. Cannot be established: exit 12.
   The scan is repeated for up to 5 seconds before it refuses (3 seconds in `harpoon start`'s early check and for disk changes), because a
   restart begins while the previous engine's virtualization helper is still exiting and must not be mistaken for a competitor. A real
   competitor is still there when the time is up.
7. Validation, then memory admission (exit 11 if denied), then the VM.

In a test namespace (`HARPOON_TEST_TMPDIR`) the lock directory is the namespace root itself, so isolated tests never touch the production
lock directory.

Sockets, the stop file and the control socket stay in `/tmp`, because the documented Docker context is `unix:///tmp/harpoon-docker.sock`.
The Docker socket path is unchanged, so Docker contexts and `DOCKER_HOST` need no change.

## Disk mutation

Every change to an *existing* disk (`harpoon disk resize`, `harpoon disk expand`) goes through `DiskMutation.withExclusive`:

- the path is resolved once and opened once, `O_NOFOLLOW`; every later step uses that one descriptor, never the pathname;
- an exclusive non-blocking `flock` is taken on it and held only for the change. A running VM holds the framework's lock, so the change is
  refused while one runs. The lock is released before the function returns, so a VM can start afterwards;
- the scan must be complete and find no other writer (this catches a writer that did not take a lock);
- the inode must be the one the caller planned against, and the pathname must still name it before and after; a disk replaced in between
  is reported and the replacement is left untouched;
- if the lock, scan or identity cannot be established, nothing is changed.

A *new* disk (`DiskProvisioning.createFromTemplate`) is built under a private name in the same directory (an APFS clone where possible),
sized and synced there, and published with an exclusive rename. Competing creators each build their own copy and exactly one publishes;
a symlink, dangling or not, or a file already at the destination is never followed or replaced. A crashed creator's leftover temporary
file is removed only when the process id in its name is gone.

## Endpoint removal rules

`SocketRemoval.removeStale` unlinks an existing socket node only when every one of these holds, and otherwise leaves it:

1. the engine holds its namespace lock **and that lock still has its name** (if the name was taken away, ownership is ambiguous and it refuses);
2. the node is a socket (`lstat`): a regular file, directory or symlink, including a symlink to a socket, is refused;
3. a complete process scan finds no live process bound to the path;
4. a connection is **refused** (`ECONNREFUSED`). Any other outcome (accepted, would-block, timeout, anything else) refuses. The probe can only
   *veto*; a failed connection never authorizes anything. A process that has bound its socket but not yet called `listen()` also gets
   `ECONNREFUSED`, which is why the scan in step 3 is what actually decides;
5. the node still has the identity it had when first inspected, and a second scan still finds no owner, immediately before the `unlink`.

Anything unreadable refuses. There is no automatic socket repair: a missing socket under a live engine is reported, not recreated.

## When a process cannot be inspected

The scan can only describe what the kernel will let this user see. The cases differ, and the line between them matters:

- **Another user's process** (root and system daemons: 213 of 730 on the test Mac) cannot be listed. It is recorded and tolerated. The
  consequence is the one limit stated above: a root-owned writer is invisible.
- **A process of this user whose descriptors cannot be listed at all, or whose owner is unknown**, is a *blocking* gap: nothing about it
  is known, so the start is refused (exit 12) and the message names the process.
- **A single descriptor the kernel refuses to describe** on an otherwise readable process is recorded and named but tolerated. This is not
  hypothetical: on an ordinary Mac several of the user's own system agents (`lsd`, `routined`, `dmd`, `ScreenTimeAgent`, and others) each
  have one such descriptor. Treating it as incomplete would refuse every start, permanently; an earlier revision of this change did exactly
  that and was corrected.
- **A process that is exiting** can fail between the process table being read and being inspected. It is looked at again before it
  counts, and a zombie is skipped. Only failures that could block are re-checked, so a scan stays at tens of milliseconds.

If a process of yours truly cannot be inspected and you have confirmed it is unrelated to Harpoon, start once with
`HARPOON_OWNERSHIP_ACKNOWLEDGE_UNINSPECTABLE_PIDS=<pid>[,<pid>]`. It names pids rather than switching the check off, applies to that run
only, is logged, and never hides a process that *can* be inspected.

## Installing and uninstalling

`install.sh` and `uninstall.sh` refuse while Harpoon may be running, using evidence that does not depend on `/tmp` files: `runtime.pid`
naming a live Harpoon process, anything holding the disk image **open for writing** (a read-only reader such as an indexer does not count),
or anything holding a lock file. If `lsof` is missing they refuse, because "found nothing" is only evidence when the check ran. They cannot
see other users' processes. `regression-install-safeguards.sh` runs the check block of each script against fixtures.

## Evidence for the framework's behavior

[`docs/evidence/uc-001-vz-disk-ownership/`](evidence/uc-001-vz-disk-ownership/README.md) holds the experiment procedure, the programs and the
recorded output. In short, on macOS 27.0.1: a running VM's helper holds the image under an exclusive `flock` (non-blocking probes of both
`LOCK_EX` and `LOCK_SH` are refused through any path, symlink or hard link); a second VM on the same image fails immediately with the error
above, and six of six simultaneous starts produced exactly one winner; any `flock` held by anyone else makes a start fail immediately rather
than wait; the lock is released within a quarter of a second of the VM stopping, the client being killed, or the helper being killed.
These experiments were **not re-run for this change** and were not run on any other macOS version.

## Upgrading from an engine that predates these safeguards

An engine started by an older build keeps its lock in `/tmp/harpoon.lock`, may no longer have it, and takes none of the steps above.
Installing a new build does not change it. **Do not rely on any file under `/tmp` to decide it is gone.**

1. Back up what you rely on (see [installation](installation.md)); a Postgres container's `pg_dump` over its forwarded port works without
   the Docker socket.
2. Stop the old engine with the **old** tooling it was started with, in a controlled way: `harpoon stop` (or quit Harpoon). If its sockets
   are missing, `harpoon stop` still works from the pid file (`~/Library/Application Support/Harpoon/runtime.pid`); it cannot run its
   guest-filesystem sync step without the management socket and says so.
3. **Confirm** that both the engine and its virtualization helper have exited: no `harpoon run` process, and nothing with the disk image
   open: `lsof ~/Library/Application\ Support/Harpoon/data/harpoon-root.img` prints nothing. The new engine refuses to start while anything
   holds it open for writing, and `install.sh`/`uninstall.sh` refuse the same way.
4. Install and start the new build. Containers with restart policy `no` need to be started again.

Going back to an older build is not protected: an older engine knows nothing of the run directory, the scan or the endpoint rules. If you
must, stop the new engine first and confirm its helper has exited, as above. Beside a running new engine an older one is held back only by
the framework's disk lock (on the tested macOS version) and by the legacy lock if that file still exists.

## Tests

| Test | Covers | Needs |
|---|---|---|
| `harpoon/regression-runtime-ownership.sh` | The sources compiled with `harpoon/regression-runtime-ownership-test.swift` (about 110 checks), then **18 mutation checks**: each safeguard is disabled in a copy and the same tests must fail. Its resource guard has a self-test, including the no-swap case of a CI runner. | A Mac with Xcode tools. Stops with "NOT RUN" (exit 3) if memory pressure is critical or a *large* swap is nearly used up; that is never a pass. |
| `harpoon/regression-install-safeguards.sh` | The ownership check block of `install.sh` and `uninstall.sh`, against fixtures and a fake `$HOME`. | Nothing; never installs or removes anything. |
| `harpoon/regression-runtime-ownership-engine.sh` | A built `harpoon run` in throwaway namespaces: occupied namespace, writer-held disk, read-only holder, live endpoint owner, lock location. The `--disk` production-isolation checks run only with `HARPOON_DISPOSABLE_HOME=1` (CI). It can never boot a VM (nonexistent `--kernel`). | A built binary. Hosted CI cannot virtualize, so checks that must get past the support check report SKIP there. |
| `harpoon/regression-resource-safeguards.sh` | Memory admission, including the registry location change. | Xcode tools |
| `harpoon/regression-lifecycle-isolation.sh`, `harpoon/regression-engine-ownership.sh` | Isolated namespaces never touch the production lock directory or the legacy lock. | CI only: they inspect production paths by design, so do not run them on a Mac that is serving. |

Not covered by an automated test: the guarantee that a second VM on the same image is refused (it needs a VM; see the evidence), and
behavior on macOS versions other than 27.0.1.
