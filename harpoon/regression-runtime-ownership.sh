#!/bin/sh
# Runtime ownership and admission safety (UC-001), as behaviour. Compiles the REAL sources (ProcessScan, RuntimeOwnership, MemoryAdmission)
# with the test program and runs it, then MUTATION-CHECKS each safeguard: a copy with that safeguard disabled must FAIL the same tests.
# A mutation that does not apply, does not compile, or does not make the tests fail fails this script.
# No VM, no Docker, no engine and no production path: every file is a disposable fixture under /tmp; holders are child processes.
#
# Compiles and tests run one at a time. Before each compile this checks host memory pressure and swap and STOPS (exit 3, "not run") rather
# than add load to a host that is short of memory. Exit 3 is never a pass. Usage: sh harpoon/regression-runtime-ownership.sh [--no-mutations]
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
SRC="$ROOT/harpoon/Sources"
TEST="$ROOT/harpoon/regression-runtime-ownership-test.swift"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "runtime ownership FAIL: $*" >&2; exit 1; }
# A swap floor only means something where swap exists and can run out. macOS grows a small swap file on demand, and a hosted CI runner has
# none at all (total = 0): there "free = 0" is not an emergency, and treating it as one failed the whole validation job (PR #243).
swap_unsafe() { # swap_unsafe "<vm.swapusage text>": succeeds when a LARGE swap is nearly used up
  t=$(printf %s "$1" | sed -nE 's/.*total = ([0-9.]+)M.*/\1/p' | cut -d. -f1); t=${t:-0}
  f=$(printf %s "$1" | sed -nE 's/.*free = ([0-9.]+)M.*/\1/p' | cut -d. -f1); f=${f:-0}
  [ "$t" -ge 2048 ] && [ "$f" -lt "${HARPOON_MIN_SWAP_FREE_MIB:-500}" ]
}
guard_selftest() {
  swap_unsafe "vm.swapusage: total = 0.00M  used = 0.00M  free = 0.00M  (encrypted)" && fail "guard: a host with NO swap (a CI runner) was reported as out of swap"
  swap_unsafe "vm.swapusage: total = 20480.00M  used = 20000.00M  free = 480.00M  (encrypted)" || fail "guard: exhausted large swap was not detected"
  swap_unsafe "vm.swapusage: total = 1024.00M  used = 900.00M  free = 124.00M  (encrypted)" && fail "guard: small swap, which macOS grows on demand, was reported as exhausted"
  swap_unsafe "vm.swapusage: total = 20480.00M  used = 100.00M  free = 20380.00M  (encrypted)" && fail "guard: plentiful swap was reported as exhausted"
  swap_unsafe "" && fail "guard: unreadable swap state was reported as exhausted"
  return 0
}
guard() {
  p=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)
  [ "$p" -ge 4 ] && { echo "NOT RUN: critical memory pressure ($1)" >&2; exit 3; }
  if swap_unsafe "$(sysctl -n vm.swapusage 2>/dev/null || true)"; then echo "NOT RUN: swap is nearly exhausted ($1)" >&2; exit 3; fi
  return 0
}
guard_selftest
build() { # build <out> <test.swift> <source...>
  out=$1; test=$2; shift 2
  d=$(dirname "$out"); mkdir -p "$d"; cp "$test" "$d/main.swift"
  guard "compile $(basename "$d")"
  nice -n 15 xcrun swiftc -j1 -module-cache-path "$tmp/mc" "$@" "$d/main.swift" -o "$out" >"$d/build.log" 2>&1 || { cat "$d/build.log" >&2; fail "did not compile: $out"; }
}
mutate() { # mutate <srcfile> <label> <old> <new> [<old2> <new2>] : exactly one occurrence of each <old>
  mkdir -p "$tmp/mut/$2"
  python3 -I - "$1" "$tmp/mut/$2/$(basename "$1")" "$@" <<'PY' || fail "mutation '$2' did not apply to $(basename "$1")"
import sys
src, dst = sys.argv[1:3]
pairs = sys.argv[5:]
s = open(src).read()
for i in range(0, len(pairs) - 1, 2):
    if s.count(pairs[i]) != 1: sys.exit(1)
    s = s.replace(pairs[i], pairs[i + 1])
open(dst, "w").write(s)
PY
}
PS="$SRC/ProcessScan.swift"; RO="$SRC/RuntimeOwnership.swift"; MA="$SRC/MemoryAdmission.swift"

echo "== runtime ownership (real source)"
build "$tmp/t/t" "$TEST" "$PS" "$RO" "$MA"
guard "run"
"$tmp/t/t" || fail "runtime ownership tests"
[ "${1:-}" = "--no-mutations" ] && { echo "mutation checks skipped by request (NOT a full run)"; exit 0; }

expect_fail() { # expect_fail <label> <ProcessScan.swift> <RuntimeOwnership.swift> <MemoryAdmission.swift>
  build "$tmp/m-$1/t" "$TEST" "$2" "$3" "$4"
  guard "run mutation $1"
  if "$tmp/m-$1/t" >"$tmp/m-$1/out" 2>&1; then cat "$tmp/m-$1/out" >&2; fail "tests still PASS with the safeguard removed: $1"; fi
  echo "  mutation caught: $1"
}
echo "== mutation checks: each disabled safeguard must fail the tests"
M() { l=$1; shift; mutate "$RO" "$l" "$@"; expect_fail "$l" "$PS" "$tmp/mut/$l/RuntimeOwnership.swift" "$MA"; }
M disklock      'if locked {' 'if true {'
M mutwriters    'if let w = scan.writers.first {' 'if false, let w = scan.writers.first {'
M refusewriters 'if let w = r.writers.first {' 'if false, let w = r.writers.first {'
M refuseowners  'if let s = r.sockets.first {' 'if false, let s = r.sockets.first {'
M failclosed    'if !r.complete {' 'if false {'
# The socket-type check is layered (the connection probe also vetoes a regular file; revalidation re-checks the type), so BOTH type checks go.
M sockettype    'guard (st.st_mode & S_IFMT) == S_IFSOCK else { return .refused("\(path) is not a socket' 'guard true || (st.st_mode & S_IFMT) == S_IFSOCK else { return .refused("\(path) is not a socket' '(again.st_mode & S_IFMT) == S_IFSOCK, identity(again) == first' 'true, identity(again) == first'
# Completeness is checked twice (first scan and the rescan immediately before removal), so BOTH go.
M removescan    'guard scan.complete else { return .refused("the process scan was incomplete, so ownership' 'guard true else { return .refused("the process scan was incomplete, so ownership' 'guard rescan.complete, rescan.sockets.isEmpty else {' 'guard rescan.sockets.isEmpty else {'
M identity      'identity(again) == first' 'true'
M namespacename 'guard own.runLock.pathStillNamesLock else {' 'guard true else {'
M exclusivepub  'renamex_np(tmp, dest, UInt32(RENAME_EXCL))' 'renamex_np(tmp, dest, 0)'
M expectedid    'if let want = expecting, want != id {' 'if false {'
M settlescan    'if r == nil || Date() >= deadline { return r }' 'if true { return r }'
M settlemut     'if Date() >= deadline { return .failure(why) }' 'if true { return .failure(why) }'
M legacycreate  'switch FileLock.acquire(lp, create: true) {' 'switch FileLock.acquire(lp, create: false) {'
M fdleak        'let e = errno; close(fd)' 'let e = errno'
M templatelink  'let template = String(cString: rbuf)' 'let template = template'
mutate "$PS" ackpid 'let ack = wouldBlock && acknowledged.contains(pid)' 'let ack = false'
expect_fail ackpid "$tmp/mut/ackpid/ProcessScan.swift" "$RO" "$MA"
mutate "$PS" rechecknarrow 'if listed.failed != 0 && (owner.uid == nil || owner.uid == me) {' 'if listed.failed != 0 {'
expect_fail rechecknarrow "$tmp/mut/rechecknarrow/ProcessScan.swift" "$RO" "$MA"
mutate "$MA" legacyscan 'if let legacy = legacyDirectory {' 'if let legacy = Optional<String>.none {'
expect_fail legacyscan "$PS" "$RO" "$tmp/mut/legacyscan/MemoryAdmission.swift"
echo "runtime ownership: ALL PASSED (guard self-test, tests and 19 mutation checks)"
