#!/bin/sh
# Engine-level runtime ownership checks (UC-001) on a BUILT binary, in throwaway namespaces. Never boots a VM: every `run` is given a
# nonexistent --kernel, so even a broken guard stops at validation (exit 5, "kernel not found") before anything starts, and the tests only
# ever expect a refusal or that validation error.
#
# NOTHING HERE TOUCHES A REAL PRODUCTION PATH ON A DEVELOPMENT MAC. Foundation derives "production" from the account's home directory and
# ignores $HOME, so the checks that need a production disk run only when HARPOON_DISPOSABLE_HOME=1 (an ephemeral CI runner) and only if no
# Harpoon support directory exists yet; otherwise they are reported SKIP. Usage: HARPOON_BIN=... sh harpoon/regression-runtime-ownership-engine.sh
# Where the host cannot virtualize (hosted CI), `run` exits 3 after the lock and isolation steps; the checks that need to get past that are
# reported SKIP, never PASS.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${HARPOON_BIN:-$SCRIPT_DIR/build/harpoon}"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
skip() { echo "SKIP: $*"; }
[ -x "$BIN" ] || fail "Harpoon binary not found/executable: $BIN"
T="$(mktemp -d /tmp/hp-own.XXXXXX)"; PIDS=""
CREATED_FILE=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done; [ -n "$CREATED_FILE" ] && rm -f "$CREATED_FILE"; case "$T" in /tmp/hp-own.*) rm -rf "$T";; esac; }
trap cleanup EXIT
FREE="$T/free.img"; head -c 1048576 /dev/zero > "$FREE"
# run <namespace> [args...] -> prints stderr to $T/err, exit code to stdout. Nothing is inherited from the caller's environment.
run() { ns=$1; shift; env -i PATH=/usr/bin:/bin HOME="$HOME" HARPOON_TEST_TMPDIR="$T/$ns" "$BIN" run --kernel /nonexistent --initramfs /nonexistent "$@" >"$T/out" 2>"$T/err" && echo 0 || echo $?; }
unsupported() { grep -q "Virtualization not supported" "$T/err"; }
holder() { # holder <path> <rw|ro> [flock]
  python3 -I -c "
import os,sys,fcntl,time
fd=os.open(sys.argv[1],{'rw':os.O_RDWR|os.O_CREAT,'ro':os.O_RDONLY}[sys.argv[2]],0o600)
if len(sys.argv)>3: fcntl.flock(fd,fcntl.LOCK_EX)
open(sys.argv[1]+'.ready','w').write('1'); time.sleep(120)" "$@" & PIDS="$PIDS $!"
  i=0; while [ ! -e "$1.ready" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
}

# 1. An isolated namespace never uses the production disk: by path, symlink or hard link, wherever the disk was named. (CI only.)
if [ "${HARPOON_DISPOSABLE_HOME:-}" != 1 ]; then
  skip "production-disk isolation checks need HARPOON_DISPOSABLE_HOME=1 (an ephemeral CI runner); the path logic is covered by the standalone suite"
else
  SUPPORT="$HOME/Library/Application Support/Harpoon"; PROD="$SUPPORT/data/harpoon-root.img"
  if [ -e "$PROD" ] || [ -e "$SUPPORT/runtime.pid" ] || [ -e "$SUPPORT/runtime.json" ]; then
    skip "a Harpoon disk or runtime file already exists at $SUPPORT: never touching it (these checks are for a disposable home only)"
  else
    mkdir -p "$SUPPORT/data"; head -c 1048576 /dev/zero > "$PROD"; CREATED_FILE="$PROD"
    ln "$PROD" "$T/hard.img"; ln -s "$PROD" "$T/sym.img"
    RUN_BEFORE=$(ls -lA "$SUPPORT/run" 2>&1 | cksum)
    for d in "$PROD" "$T/sym.img" "$T/hard.img"; do
      rc=$(run iso1 --disk "$d")
      [ "$rc" = 5 ] && grep -q "production persistent disk" "$T/err" || fail "isolated run with --disk $d exited $rc: $(cat "$T/err")"
    done
    pass "an isolated namespace refuses the production disk by path, symlink and hard link (exit 5)"
    [ "$(stat -f %z "$PROD")" = 1048576 ] || fail "the production-disk fixture changed"
    [ "$(ls -lA "$SUPPORT/run" 2>&1 | cksum)" = "$RUN_BEFORE" ] || fail "an isolated run changed the production lock directory"
    pass "…and it neither modified that disk nor touched the production lock directory"
  fi
fi

# 2. The namespace lock is held by an engine: a second one is refused (exit 10), and the lock lives in the namespace root.
mkdir -p "$T/iso2"
holder "$T/iso2/harpoon.lock" rw flock 2>/dev/null || true
rc=$(run iso2 --disk "$FREE")
[ "$rc" = 10 ] && grep -q HARPOON_ALREADY_RUNNING "$T/err" || fail "occupied namespace exited $rc: $(cat "$T/err")"
pass "an occupied namespace refuses a second engine (exit 10) and names HARPOON_ALREADY_RUNNING"

# 3. Another process writing the disk refuses the start before anything else; a read-only holder does not.
mkdir -p "$T/iso3"; D3="$T/d3.img"; head -c 1048576 /dev/zero > "$D3"
holder "$D3" rw
rc=$(run iso3 --disk "$D3")
if [ "$rc" = 3 ] && unsupported; then skip "this host cannot virtualize: disk-holder checks stop at the support check (covered by the standalone suite)"
else
  [ "$rc" = 10 ] && grep -q "open for writing" "$T/err" || fail "writer-held disk exited $rc: $(cat "$T/err")"
  ! grep -q "starting VM" "$T/iso3/harpoon.log" 2>/dev/null || fail "a VM start was logged"
  pass "a disk open for writing by another process refuses the start (exit 10)"
  D4="$T/d4.img"; head -c 1048576 /dev/zero > "$D4"; mkdir -p "$T/iso4"; holder "$D4" ro
  rc=$(run iso4 --disk "$D4")
  [ "$rc" = 5 ] && grep -q "kernel not found" "$T/err" || fail "a read-only holder changed the outcome: exit $rc: $(cat "$T/err")"
  pass "a read-only holder is ignored (the run proceeds to validation and stops there; nothing booted)"
  # 4. A live owner of the namespace's endpoint refuses the start, whatever disk it uses and even though its pathname is gone.
  mkdir -p "$T/iso5"
  python3 -I -c "
import socket,sys,os,time
s=socket.socket(socket.AF_UNIX);s.bind(sys.argv[1]);s.listen(0);os.unlink(sys.argv[1])
open(sys.argv[2],'w').write('1');time.sleep(120)" "$T/iso5/harpoon-docker.sock" "$T/iso5.ready" & PIDS="$PIDS $!"
  i=0; while [ ! -e "$T/iso5.ready" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  rc=$(run iso5 --disk "$FREE")
  [ "$rc" = 10 ] && grep -q "endpoint" "$T/err" || fail "endpoint owner exited $rc: $(cat "$T/err")"
  pass "a live owner of the Docker socket (pathname already unlinked) on a different disk refuses the start"
fi

# 5. The lock location: persistent in production, inside the root in a namespace.
mkdir -p "$T/iso6"
lp=$(env -i PATH=/usr/bin:/bin HOME="$HOME" HARPOON_TEST_TMPDIR="$T/iso6" "$BIN" status --json | python3 -I -c "import sys,json; print(json.load(sys.stdin)['lockPath'])")
[ "$lp" = "$T/iso6/harpoon.lock" ] || fail "namespace lock path is $lp"
pass "a namespace's lock lives inside its root ($lp)"
echo "engine-level ownership checks: done"
