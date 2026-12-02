# Unreleased changes (after v2.0.0-rc.5)

Changes merged to `main` after the [v2.0.0-rc.5 testing prerelease](v2.0.0-rc.5.md) (source commit `c5d2cb8`) that are not in any published release. The one change recorded so far is below.

When a change lands that users or testers should know about, add a section below with its behavior, its evidence and its limits. Do not describe a change as released until a tagged release contains it.

What shipped in rc.5 (everything merged after rc.4) is in the [rc.5 notes](v2.0.0-rc.5.md); what shipped in rc.4 is in [changes since rc.3](changes-since-rc.3.md). The baseline for the stable 2.0.0 draft is rc.5 as a testing build only; see the [v2.0.0 draft notes](v2.0.0.md).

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
