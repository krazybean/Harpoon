#!/bin/sh
# Bounded runtime logging (UC-003).
#   1. RuntimeLog.swift's behaviour (regression-runtime-log-test.swift), then MUTATION CHECKS: a copy with one rule disabled must FAIL the
#      same tests, so a test that cannot notice its rule being removed cannot pass.
#   2. Memory and time of the diagnostic reads against a log of 1 MiB, 100 MiB and 684,078,451 bytes (the size of the incident), measured
#      as peak RSS by /usr/bin/time -l. The fixtures are SPARSE (a head, a hole, a tail): the harness never allocates their size.
#      The pre-change read (the whole file into a String) is measured only up to HARPOON_LEGACY_MAX_MB (default 100): it needs about twice
#      the file in memory, which a host short of memory must not be asked for. CI sets 700.
#   3. With HARPOON_BIN (and optionally HARPOON_BEFORE_BIN, a binary built before this change): `harpoon status --json`, `logs` and a start
#      in a private namespace (HARPOON_TEST_TMPDIR) against those logs. No VM, no production path.
# Memory pressure and swap are checked before every compile and every measurement; the script STOPS ("NOT RUN", exit 3, never a pass).
# Usage: [HARPOON_BIN=...] [HARPOON_BEFORE_BIN=...] sh harpoon/regression-runtime-log.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
SRC="$ROOT/harpoon/Sources"
tmp=$(mktemp -d /tmp/hp-log.XXXXXX); trap 'case "$tmp" in /tmp/hp-log.*) rm -rf "$tmp";; esac' EXIT
fail() { echo "runtime log FAIL: $*" >&2; exit 1; }
LEGACY_MAX_MB=${HARPOON_LEGACY_MAX_MB:-100}

swap_unsafe() { t=$(printf %s "$1" | sed -nE 's/.*total = ([0-9.]+)M.*/\1/p' | cut -d. -f1); t=${t:-0}
  f=$(printf %s "$1" | sed -nE 's/.*free = ([0-9.]+)M.*/\1/p' | cut -d. -f1); f=${f:-0}
  [ "$t" -ge 2048 ] && [ "$f" -lt "${HARPOON_MIN_SWAP_FREE_MIB:-500}" ]; }
swap_unsafe "vm.swapusage: total = 0.00M  used = 0.00M  free = 0.00M" && fail "guard: a host with no swap was reported as out of swap"
swap_unsafe "vm.swapusage: total = 20480.00M  used = 20000.00M  free = 480.00M" || fail "guard: exhausted swap was not detected"
guard() {
  p=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)
  [ "$p" -ge 4 ] && { echo "NOT RUN: critical memory pressure ($1)" >&2; exit 3; }
  if swap_unsafe "$(sysctl -n vm.swapusage 2>/dev/null || true)"; then echo "NOT RUN: swap is nearly exhausted ($1)" >&2; exit 3; fi
  return 0
}
mutate() { # mutate <srcfile> <dstfile> <old> <new> : exactly one occurrence of <old>
  python3 -I - "$1" "$2" "$3" "$4" <<'PY' || fail "mutation did not apply to $(basename "$1"): $3"
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
if s.count(old) != 1: sys.exit(1)
open(dst, "w").write(s.replace(old, new))
PY
}

# ---- 1. behaviour + mutations ---------------------------------------------------------------------------------------------------------
echo "== RuntimeLog (real source)"
build() { d="$tmp/b-$1"; mkdir -p "$d"; cp "$ROOT/harpoon/regression-runtime-log-test.swift" "$d/main.swift"; guard "compile $1"
  nice -n 15 xcrun swiftc -j1 -module-cache-path "$tmp/mc" "$2" "$d/main.swift" -o "$d/t" >"$d/build.log" 2>&1 || { cat "$d/build.log" >&2; fail "did not compile ($1)"; }; }
build base "$SRC/RuntimeLog.swift"
"$tmp/b-base/t" >"$tmp/base.out" 2>&1 || { grep -v "^  ok" "$tmp/base.out" >&2; fail "runtime log tests"; }
echo "  ok   $(grep -c '^  ok' "$tmp/base.out") checks"
mutation() { # <label> <old> <new>
  mkdir -p "$tmp/m-$1"; mutate "$SRC/RuntimeLog.swift" "$tmp/m-$1/RuntimeLog.swift" "$2" "$3"
  build "m-$1" "$tmp/m-$1/RuntimeLog.swift"
  if "$tmp/b-m-$1/t" >"$tmp/b-m-$1/out" 2>&1; then fail "tests still PASS with the rule removed: $1"; fi
  echo "  mutation caught: $1"
}
mutation no-shift       'var i = keep - 1' 'var i = 0'
mutation no-size-limit  'Int(st.st_size) >= policy.maxBytes, Date()' 'Int(st.st_size) >= policy.maxBytes * 10000, Date()'
mutation no-redirect    'if dup2(nfd, fd) < 0 { close(nfd); return }' 'if nfd < 0 { close(nfd); return }'
mutation failure-spam   'Date().timeIntervalSince(lastFailureNote) > 600' 'true'
# two layers check the same thing (the descriptor is the log, before and after reopening it): both are removed
mutation any-descriptor 'a.st_ino == b.st_ino else { return false }
        let nfd = open(logPath, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard nfd >= 0 else { return false }
        var c = stat()
        guard fstat(nfd, &c) == 0, c.st_dev == a.st_dev, c.st_ino == a.st_ino, dup2(nfd, descriptor) >= 0 else { close(nfd); return false }' 'true else { return false }
        let nfd = open(logPath, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard nfd >= 0 else { return false }
        guard dup2(nfd, descriptor) >= 0 else { close(nfd); return false }'
mutation any-marker     'known.contains(String(parts[0])) { m.seen' 'true { m.seen'
mutation stale-markers  'guard processAlive, processIsHarpoon else { return false }' 'guard true else { return false }'
mutation tail-boundary  'if start > 0, let nl = bytes.firstIndex(of: 0x0A) { bytes.removeSubrange(0...nl) }' ''
mutation untrusted-env  'if let raw = env["HARPOON_LOG_MAX_BYTES"], let v = Int(raw), v >= minMaxBytes, v <= maxMaxBytes' 'if let raw = env["HARPOON_LOG_MAX_BYTES"], let v = Int(raw), v >= 0'
mutation not-append     'O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard nfd >= 0 else { return false }' 'O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        guard nfd >= 0 else { return false }'

# ---- 2. memory and time of the reads --------------------------------------------------------------------------------------------------
PROBE="$tmp/b-base/t"
rss_of() { # rss_of <outfile> <cmd...> -> peak RSS (bytes), elapsed seconds in $tmp/last.real ; stdout of the command to <outfile>
  out=$1; shift
  /usr/bin/time -l "$@" >"$out" 2>"$tmp/time.err" || { cat "$tmp/time.err" >&2; fail "command failed: $*"; }
  awk '/maximum resident set size/ {print $1}' "$tmp/time.err" > "$tmp/last.rss"
  awk '/ real / {print $1}' "$tmp/time.err" > "$tmp/last.real"
  [ -s "$tmp/last.rss" ] || fail "no RSS reported for $*"
  cat "$tmp/last.rss"
}
mib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1048576 }'; }
echo "== diagnostic reads of a log of growing size (peak RSS and elapsed; sparse fixtures)"
printf '  %-14s %-10s %14s %10s\n' "log size" "read" "peak RSS MiB" "seconds"
first_bounded=0; last_bounded=0
for size in 1048576 104857600 684078451; do
  guard "fixture $size"
  "$PROBE" mkfixture "$tmp/fx.log" "$size"
  rss=$(rss_of "$tmp/probe.out" "$PROBE" probe-bounded "$tmp/fx.log"); secs=$(cat "$tmp/last.real")
  grep -q "running=true" "$tmp/probe.out" || fail "the bounded read lost HARPOON_RUNNING at $size bytes"
  printf '  %-14s %-10s %14s %10s\n' "$(mib "$size") MiB" "bounded" "$(mib "$rss")" "$secs"
  [ "$first_bounded" = 0 ] && first_bounded=$rss; last_bounded=$rss
  if [ "$size" -le $((LEGACY_MAX_MB * 1048576 + 1048576)) ]; then
    guard "legacy read $size"
    lrss=$(rss_of "$tmp/probe.out" "$PROBE" probe-legacy "$tmp/fx.log"); lsecs=$(cat "$tmp/last.real")
    printf '  %-14s %-10s %14s %10s\n' "$(mib "$size") MiB" "whole file" "$(mib "$lrss")" "$lsecs"
    if [ "$size" -ge 104857600 ]; then [ "$lrss" -gt "$size" ] || fail "the whole-file read of $size bytes did not need its size in memory: the measurement is not measuring what it claims"; fi
  else
    printf '  %-14s %-10s %14s %10s\n' "$(mib "$size") MiB" "whole file" "not measured here (HARPOON_LEGACY_MAX_MB=$LEGACY_MAX_MB)" "-"
  fi
done
# constant memory: the 684 MB log costs no more than the 1 MiB one, within the noise of the process itself
[ "$last_bounded" -le $((first_bounded + 8 * 1048576)) ] || fail "bounded read memory grew with the log: $(mib "$first_bounded") MiB at 1 MiB, $(mib "$last_bounded") MiB at 684 MB"
echo "  ok   bounded reads are constant: $(mib "$first_bounded") MiB at 1 MiB, $(mib "$last_bounded") MiB at 684 MB"

# ---- 3. through the built binary ------------------------------------------------------------------------------------------------------
BIN=${HARPOON_BIN:-}
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then echo "(no HARPOON_BIN: the built-binary scenarios were NOT RUN)"; echo "runtime log: PASSED (behaviour, 10 mutation checks, memory and time); built-binary scenarios not run"; exit 0; fi
NSN=0
ns() { NSN=$((NSN + 1)); NS="$tmp/ns$NSN"; mkdir -p "$NS/data"; head -c 1048576 /dev/zero > "$NS/data/harpoon-root.img"; }
hb() { b=$1; shift; env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" "$b" "$@"; }
echo "== harpoon status --json with a log of growing size (built binary, private namespace)"
printf '  %-14s %-8s %14s %10s  %s\n' "log size" "binary" "peak RSS MiB" "seconds" "state"
first_after=0; last_after=0; ref_state=""
for size in 1048576 104857600 684078451; do
  guard "status $size"
  ns; "$PROBE" mkfixture "$NS/harpoon.log" "$size"
  # a previous run's log, rotated, with a failure in it: history must not read as this runtime's failure
  printf '[2026-11-01T00:00:00Z] HOST_VZ_START_FAILURE\n[2026-11-01T00:00:01Z] HARPOON_STATE stopped -> failed reason=old\n' > "$NS/harpoon.log.1"
  rss=$(rss_of "$tmp/st.out" env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" "$BIN" status --json); secs=$(cat "$tmp/last.real")
  state=$(python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print(d['state'], d.get('reasons'), d.get('failure'))" "$tmp/st.out")
  [ -n "$ref_state" ] || ref_state=$state
  [ "$state" = "$ref_state" ] || fail "status changed with the size of the log: '$state' vs '$ref_state'"
  case "$state" in "stopped [] None") ;; *) fail "a stopped runtime with an old failure in a rotated log did not read as plainly stopped: $state";; esac
  printf '  %-14s %-8s %14s %10s  %s\n' "$(mib "$size") MiB" "after" "$(mib "$rss")" "$secs" "$state"
  [ "$first_after" = 0 ] && first_after=$rss; last_after=$rss
  if [ -n "${HARPOON_BEFORE_BIN:-}" ] && [ -x "${HARPOON_BEFORE_BIN:-}" ] && [ "$size" -le $((LEGACY_MAX_MB * 1048576 + 1048576)) ]; then
    guard "status before $size"
    brss=$(rss_of "$tmp/st0.out" env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" "$HARPOON_BEFORE_BIN" status --json); bsecs=$(cat "$tmp/last.real")
    printf '  %-14s %-8s %14s %10s\n' "$(mib "$size") MiB" "before" "$(mib "$brss")" "$bsecs"
    python3 -I - "$tmp/st0.out" "$tmp/st.out" <<'PY' || fail "the classification differs between the old and the new binary"
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
keys = ("state", "live", "reasons", "missingEndpoints", "dockerReady", "failure")
sys.exit(0 if all(a.get(k) == b.get(k) for k in keys) else 1)
PY
  fi
done
[ "$last_after" -le $((first_after + 16 * 1048576)) ] || fail "status memory grew with the log: $(mib "$first_after") MiB at 1 MiB, $(mib "$last_after") MiB at 684 MB"
echo "  ok   status memory is constant: $(mib "$first_after") MiB at 1 MiB, $(mib "$last_after") MiB at 684 MB; the classification does not depend on the log's size or on a rotated log's failures"

echo "== harpoon logs prints a large log in chunks, and --lines reads only its end"
ns; "$PROBE" mkfixture "$NS/harpoon.log" 684078451
rss=$(rss_of "$tmp/logs.out" env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" "$BIN" logs); secs=$(cat "$tmp/last.real")
[ "$(wc -c < "$tmp/logs.out")" -eq 684078451 ] || fail "harpoon logs did not print the whole file"
printf '  %-28s %14s %10s\n' "logs (684 MB, all of it)" "$(mib "$rss") MiB" "$secs s"
[ "$rss" -le $((first_after + 16 * 1048576)) ] || fail "harpoon logs held the file in memory: $(mib "$rss") MiB"
rss=$(rss_of "$tmp/logs2.out" env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" "$BIN" logs --lines 3)
[ "$(wc -l < "$tmp/logs2.out" | tr -d ' ')" = 3 ] && grep -q "recent line 199" "$tmp/logs2.out" || fail "harpoon logs --lines 3 did not return the last three lines"
printf '  %-28s %14s\n' "logs --lines 3 (684 MB)" "$(mib "$rss") MiB"

echo "== a start rotates the previous run's log into a bounded chain, and the engine begins its session markers"
guard "start"
ns; for i in "" .1 .2 .3; do echo "old run $i" > "$NS/harpoon.log$i"; done
hb "$BIN" start --kernel /nonexistent/kernel >"$tmp/start.out" 2>&1 || true
[ ! -e "$NS/harpoon.log.4" ] || fail "more history than the retention limit"
grep -q "old run $" "$NS/harpoon.log.1" 2>/dev/null || fail "the previous log did not become .1"
grep -q "old run .1" "$NS/harpoon.log.2" 2>/dev/null || fail ".1 did not become .2"
grep -q "old run .2" "$NS/harpoon.log.3" 2>/dev/null || fail ".2 did not become .3"
! grep -rq "old run .3" "$NS" || fail "the oldest log was not dropped"
echo "  ok   chain: harpoon.log(.1 .2 .3), oldest dropped, none beyond the limit"

echo "== the engine itself (no VM: it takes ownership, then stops at a nonexistent kernel) rotates a log that is already over the limit, and keeps session markers"
guard "engine"
ns; head -c 70000 /dev/zero | tr '\0' 'o' > "$NS/harpoon.log"; echo "" >> "$NS/harpoon.log"
env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" HARPOON_LOG_MAX_BYTES=65536 HARPOON_LOG_KEEP=2 "$BIN" run --kernel /nonexistent/kernel >/dev/null 2>>"$NS/harpoon.log" || true
[ -f "$NS/harpoon.log.1" ] && head -c 10 "$NS/harpoon.log.1" | grep -q oooooooooo || fail "the engine did not rotate the over-size log into harpoon.log.1"
head -1 "$NS/harpoon.log" | grep -q HARPOON_LOG_ROTATED || fail "the new log does not begin with HARPOON_LOG_ROTATED: $(head -c 200 "$NS/harpoon.log")"
grep -q HARPOON_LOCK_ACQUIRED "$NS/harpoon.log.1" || fail "the line written before rotation was activated is not in the history"
grep -q "isSupported=" "$NS/harpoon.log" || fail "the engine's lines did not follow the redirect into the new log"
grep -Eq "config validation failed|Virtualization not supported" "$NS/harpoon.log" || fail "a plain stderr write (not through log()) did not follow the redirect into the new log"
head -1 "$NS/runtime.markers" | grep -Eq '^session [0-9]+ [0-9.]+$' || fail "the engine did not begin its session markers"
echo "  ok   rotated at startup size, history in .1, the new log starts with HARPOON_LOG_ROTATED, plain stderr writes followed it, markers begun"
echo "runtime log: ALL PASSED (behaviour, 10 mutation checks, memory and time at 1 MiB / 100 MiB / 684 MB, built-binary scenarios)"
