# Evidence: how Virtualization.framework treats a disk image (UC-001)

These are the experiments behind [runtime ownership](../../runtime-ownership.md). They answer one question the fix depends on:
**does the framework itself stop two VMs from attaching one writable disk image, and does a lock Harpoon holds on that image get in the way?**

Result, on **macOS 27.0.1 (26A434), Apple Silicon, one host, one run each**: the framework takes an exclusive, non-blocking `flock` on the image
when a VM starts and holds it until the VM is gone; a lock held by anyone else makes the start fail immediately; a second VM on the same
image is refused. Nothing here shows what older macOS versions do, and none of it was re-run when the fix was written.

## What was run

All of it used disposable 32 MiB images of zeros and a kernel-only guest (1 vCPU, 128 MiB, one virtio block device; no network, serial,
vsock or balloon), under a unique directory in `/private/tmp`. The guest has no root filesystem: "started" means `VZVirtualMachine.start`
completed and the framework's helper process holds the image. No production disk, socket, lock or Application Support path was used.

| Experiment | Question | Observed | Output |
|---|---|---|---|
| S1.0 construction | Does building an attachment, validating a configuration or constructing a `VZVirtualMachine` open or lock the image? | No. No holder appears, an independent `flock(LOCK_EX\|LOCK_NB)` still succeeds, no helper is spawned. The framework touches the image only when the VM starts. | `results/s1-construction.txt` |
| S2 scanner | Can a process scan find writable and read-only holders by inode, through hard links, symlinks and aliases, and find a socket's owner after its name was unlinked? How are uninspectable processes reported? | Yes. 514 processes inspected in about 20 ms; 213 processes of other users cannot be listed (`EPERM`). | `results/s2-process-scan.txt` |
| E1 positive control | Start a VM with no external lock; who holds what? | `START_OK` in 0.11 s. The helper holds the image with the kernel's `FHASLOCK` flag. `LOCK_EX` **and** `LOCK_SH` probes are refused (`EAGAIN`) through path, hard link and symlink. Released 0.02 s after the VM stops. | `results/e1-positive-control.txt` |
| E2 external lock | Hold `LOCK_EX`, or `LOCK_SH`, on a separate descriptor, or in the starting process itself, then start. | All four fail within about 0.1 s, never blocking: `VZErrorDomain code=2`, "Invalid virtual machine configuration. The storage device attachment is invalid." | `results/e2-external-lock.txt` |
| E3 concurrent writable attachment | Start A, then B on the same image by path, hard link and symlink. | B fails with the same error each time. A is unaffected (alive, same helper, no state change). | `results/e3-e5-concurrent-and-lifetime.txt` |
| E3b start race | Launch two VMs on one image at the same instant, six times. | Exactly one winner every time. | same file |
| E4 lock semantics | Probes while a VM runs and after. | `LOCK_EX` and `LOCK_SH` both refused while running, both granted after; identical through every spelling of the path. | E1 and E3 outputs |
| E5 lifetime and abnormal ends | Is the lock held throughout? Released when the client or the helper is killed? | Held at every probe for 10 s. Client `SIGKILL`: helper and lock gone in 0.23 s. Helper `SIGKILL`: the client gets `DID_STOP_WITH_ERROR` and the lock is released in 0.02 s. | same file |

The `FHASLOCK` flag (`0x4000` in the descriptor's open flags, read with `proc_pidfdinfo`) was calibrated first: `lsof` on macOS shows no lock markers at
all, so it cannot answer this question. The calibration showed `flock()` sets the flag and `fcntl` locks do not.

## What is observed and what is inferred

- **Observed:** every row above.
- **Inferred, not seen:** that the framework uses `flock(LOCK_EX|LOCK_NB)` specifically (it was not traced; an equivalent `O_EXLOCK` open would look the same); that the
  start-time lock is what refuses the second VM (consistent with E2, which refuses on a lock alone); that an older Harpoon build behaves like the lab program.
- **Not tested:** other macOS versions; read-only attachments and other caching modes; behavior under real guest I/O; Intel.
- The framework's error is the same generic code for a disk in use as for many other attachment faults. The error alone proves nothing about the cause.

## Reproducing

This **starts virtual machines**. Only run it on a Mac that is not serving production, after checking free memory and swap (the harness aborts and
kills only its own processes if pressure reaches level 4 or swap free drops below 400 MiB). Needs Xcode tools, Python 3 and an arm64 Linux `Image` kernel.

```sh
cd docs/evidence/uc-001-vz-disk-ownership/programs
swiftc -o vzlab vzlab.swift                     # self-contained: the VM runner and the `holders` fd inspector
codesign --force -s - --entitlements ../../../../harpoon/entitlements.plist vzlab   # needs the virtualization entitlement
UC_KERNEL_SRC=/path/to/arm64/Image UC_PROD_IDENTITY=<dev:ino of your real disk, optional> python3 -I e1.py
python3 -I e2.py && python3 -I e35.py
```

`lab.py` is the harness (resource watchdog, only-own-process bookkeeping, scoped cleanup); `e1.py`, `e2.py`, `e35.py` are the experiments.
`s1-construction-spike.swift` and `s2-scan-spike.swift` are the construction and scanner spikes: each has top-level code, so copy it to a
`main.swift` and compile it together with `harpoon/Sources/ProcessScan.swift`. `fdflags.swift` is the descriptor-flag reader. Expect to adapt
paths: these are research programs, kept so the result can be checked, not a supported tool.
