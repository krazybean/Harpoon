#!/bin/sh
# install.sh / uninstall.sh refuse while Harpoon may be running (UC-001). Extracts the marked ownership-check block from each script and
# runs it against disposable fixtures with a fake $HOME (a shell honors $HOME, unlike Foundation) and overridden lsof/legacy-lock paths, so
# it never looks at a real production path and never installs or removes anything. Usage: sh harpoon/regression-install-safeguards.sh
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d /tmp/hp-inst.XXXXXX)"; PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done; case "$T" in /tmp/hp-inst.*) rm -rf "$T";; esac; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
H="$T/home"; S="$H/Library/Application Support/Harpoon"; mkdir -p "$S/data" "$S/run"
IMG="$S/data/harpoon-root.img"; head -c 65536 /dev/zero > "$IMG"
extract() { # extract <script> -> a runnable file with only the marked block
  { echo '#!/bin/sh'; echo 'set -eu'; sed -n '/^# --- ownership check begin/,/^# --- ownership check end/p' "$1"; echo 'echo CLEAR'; } > "$T/check-$(basename "$1")"
}
check() { # check <script> [env...] -> prints "CLEAR" (exit 0) or the refusal (exit 1)
  s=$1; shift; env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$H" HARPOON_LEGACY_LOCK="$T/legacy.lock" "$@" sh "$T/check-$(basename "$s")" 2>&1 && echo "rc=0" || echo "rc=1"
}
hold() { # hold <path> <rw|ro> [lock]  (background fixture; waits until it holds the file)
  rm -f "$T/ready"
  python3 -I -c "
import os,sys,fcntl,time
fd=os.open(sys.argv[1],{'rw':os.O_RDWR|os.O_CREAT,'ro':os.O_RDONLY}[sys.argv[2]],0o600)
if len(sys.argv)>3: fcntl.flock(fd,fcntl.LOCK_EX)
open(sys.argv[4],'w').write('1');time.sleep(60)" "$1" "$2" "${3:-}" "$T/ready" & HP=$!; PIDS="$PIDS $HP"
  i=0; while [ ! -e "$T/ready" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
}
for script in install.sh uninstall.sh; do
  extract "$SCRIPT_DIR/$script"
  grep -q 'ownership check begin' "$T/check-$script" || fail "$script has no marked ownership check"
  out=$(check "$script"); echo "$out" | grep -q 'rc=0' && echo "$out" | grep -q CLEAR || fail "$script refused with nothing running: $out"
  pass "$script: nothing running, nothing refused"
  hold "$IMG" rw; HW=$HP
  out=$(check "$script"); echo "$out" | grep -q 'rc=1' && echo "$out" | grep -q 'open for writing' || fail "$script allowed a writer of the disk image: $out"
  kill "$HW"; wait "$HW" 2>/dev/null || true
  pass "$script: refuses while something has the disk image open for writing"
  hold "$IMG" ro; HR=$HP
  out=$(check "$script"); echo "$out" | grep -q 'rc=0' || fail "$script refused a read-only reader: $out"
  kill "$HR"; wait "$HR" 2>/dev/null || true
  pass "$script: a read-only reader of the image is not a reason to refuse"
  hold "$S/run/harpoon.lock" rw lock; HL=$HP
  out=$(check "$script"); echo "$out" | grep -q 'rc=1' || fail "$script allowed a held namespace lock: $out"
  kill "$HL"; wait "$HL" 2>/dev/null || true
  hold "$T/legacy.lock" rw lock; HL=$HP
  out=$(check "$script"); echo "$out" | grep -q 'rc=1' || fail "$script allowed a held legacy lock: $out"
  kill "$HL"; wait "$HL" 2>/dev/null || true
  pass "$script: refuses while the namespace lock or the legacy lock is held"
  sleep 300 & SP=$!; PIDS="$PIDS $SP"; echo "$SP" > "$S/runtime.pid"
  out=$(check "$script"); echo "$out" | grep -q 'rc=0' || fail "$script refused a pid file naming a live process that is not harpoon: $out"
  kill "$SP"; wait "$SP" 2>/dev/null || true
  python3 -I -c "import time; time.sleep(300)" harpoon-fake-engine & FP=$!; PIDS="$PIDS $FP"; echo "$FP" > "$S/runtime.pid"
  out=$(check "$script"); echo "$out" | grep -q 'rc=1' && echo "$out" | grep -q 'runtime.pid' || fail "$script allowed a pid file naming a live harpoon process: $out"
  kill "$FP"; wait "$FP" 2>/dev/null || true; rm -f "$S/runtime.pid"
  pass "$script: a pid file counts only when it names a live process that is harpoon"
  out=$(check "$script" HARPOON_LSOF="$T/no-such-lsof"); echo "$out" | grep -q 'rc=1' && echo "$out" | grep -q 'cannot verify' || fail "$script proceeded without lsof: $out"
  pass "$script: if the check cannot run, it does not proceed"
done
echo "install safeguards: ALL PASSED"
