#!/bin/sh
# Runtime state reconciliation (UC-002), end to end through a BUILT binary. Every scenario lives in its own private namespace
# (HARPOON_TEST_TMPDIR) with a stand-in engine (a process whose path contains "harpoon") and, where a scenario needs one, a fake Docker
# endpoint. Never boots a VM, never touches a production path; every `start` is given a nonexistent kernel and, against a live engine, is
# refused before anything is spawned. Usage: HARPOON_BIN=harpoon/build/harpoon sh harpoon/regression-runtime-state.sh
#
# The point of the scenarios is the original incident: an engine that is alive (and, in reality, serving) with its Docker, management and
# control sockets and its lock gone must read as DEGRADED and LIVE (not "starting" forever, not "stopped"), `start` must refuse and spawn
# nothing, `doctor` must fail loudly, and the same engine must read as running again the moment Docker answers.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="${HARPOON_BIN:-$SCRIPT_DIR/build/harpoon}"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
[ -x "$BIN" ] || fail "Harpoon binary not found/executable: $BIN"
T="$(mktemp -d /tmp/hp-state.XXXXXX)"; PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done; case "$T" in /tmp/hp-state.*) rm -rf "$T";; esac; }
trap cleanup EXIT

# --- a stand-in engine: an executable whose path says "harpoon", so isHarpoonProcess accepts it; it can hold a file open like the VM helper
cat > "$T/fake.swift" <<'EOF'
import Darwin
setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.count > 1 { _ = open(CommandLine.arguments[1], O_RDWR) }
print("ready")
sleep(600)
EOF
xcrun swiftc -module-cache-path "$T/mc" "$T/fake.swift" -o "$T/harpoon-fake-engine" >"$T/fake-build.log" 2>&1 || { cat "$T/fake-build.log" >&2; fail "cannot build the stand-in engine"; }

# ns <name> -> creates a namespace root and exports NS; run <args...> runs the binary in it with nothing inherited
n=0
ns() { n=$((n + 1)); NS="$T/n$n"; mkdir -p "$NS/data"; : > "$NS/data/harpoon-root.img"; head -c 1048576 /dev/zero > "$NS/data/harpoon-root.img"; }
hb() { env -i PATH=/usr/bin:/bin:/usr/sbin HOME="$HOME" HARPOON_TEST_TMPDIR="$NS" HARPOON_TEST_STARTUP_GRACE="${GRACE:-180}" "$BIN" "$@"; }
engine() { # engine [diskarg] -> starts a stand-in engine, writes runtime.pid and runtime.json for it; sets EPID
  "$T/harpoon-fake-engine" "$@" >"$T/engine.out" 2>&1 & EPID=$!; PIDS="$PIDS $EPID"
  i=0; while ! grep -q ready "$T/engine.out" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
  echo "$EPID" > "$NS/runtime.pid"
  python3 -I - "$NS" "$EPID" <<'PY'
import json, sys, datetime
ns, pid = sys.argv[1], int(sys.argv[2])
json.dump({"pid": pid, "startedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "cpus": 2, "memoryMiB": 1024,
           "diskPath": ns + "/data/harpoon-root.img", "socketPath": ns + "/harpoon-docker.sock", "uuid": "00000000-0000-0000-0000-000000000000",
           "binary": ns + "/harpoon"}, open(ns + "/runtime.json", "w"))
PY
}
docker_up() { # a fake Docker endpoint that answers /_ping, in the namespace
  python3 -I "$SCRIPT_DIR/fake-docker-ping.py" "$NS/harpoon-docker.sock" >"$T/docker.out" 2>&1 & DPID=$!; PIDS="$PIDS $DPID"
  i=0; while [ ! -S "$NS/harpoon-docker.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
}
listener() { # a bound socket (stand-in for the management / control endpoint)
  python3 -I -c "import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); time.sleep(600)" "$1" & PIDS="$PIDS $!"
  i=0; while [ ! -S "$1" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
}
field() { python3 -I -c "import sys,json; d=json.load(sys.stdin); v=d
for k in sys.argv[1].split('.'): v=v.get(k) if isinstance(v,dict) else None
print(json.dumps(v) if not isinstance(v,str) else v)" "$1"; }
status_json() { hb status --json 2>/dev/null; }
expect() { # expect <label> <json-field> <wanted>
  got=$(printf '%s' "$STATUS" | field "$2"); [ "$got" = "$3" ] || fail "$1: $2 is $got, wanted $3 (status: $(printf '%s' "$STATUS" | tr -d '\n ' | cut -c1-400))"
}
has_reason() { printf '%s' "$STATUS" | python3 -I -c "import sys,json; sys.exit(0 if '$1' in json.load(sys.stdin)['reasons'] else 1)"; }

# ---------------------------------------------------------------------------------------------------------------------------------------
# 1. Intentionally stopped: clean, and no alarm.
ns; STATUS=$(status_json)
expect "stopped" state stopped; expect "stopped" live false; expect "stopped" reasons '[]'
hb doctor > "$T/doctor.out" 2>&1 || true
! grep -q "RUNTIME UNREACHABLE" "$T/doctor.out" || fail "doctor raised a runtime alarm for an intentionally stopped runtime"
pass "intentionally stopped: state stopped, live false, no reasons, and doctor raises no runtime alarm"

# 2. Genuine startup in progress: an engine seconds old, nothing listening yet.
ns; engine; GRACE=180; STATUS=$(GRACE=180 status_json)
expect "starting" state starting; expect "starting" live true; has_reason startup-in-progress || fail "starting: no startup-in-progress reason"
pass "genuine startup: a live engine seconds old with no endpoints yet is 'starting'"

# 3. Startup that never finishes: the same engine once it is older than the startup grace.
sleep 2; STATUS=$(GRACE=1 status_json)
expect "startup timeout" state degraded; expect "startup timeout" live true; has_reason engine-not-ready-after-startup || fail "no engine-not-ready-after-startup reason"
pass "startup that outlives the grace is degraded and live, not 'starting' forever"

# 4. THE ORIGINAL INCIDENT: alive for a long time, helper holding the disk, every endpoint pathname gone, lock gone.
ns; engine "$NS/data/harpoon-root.img"; ENGINE_PID=$EPID; sleep 2; GRACE=1
STATUS=$(status_json)
expect "UC-001" state degraded; expect "UC-001" live true; expect "UC-001" pid "$ENGINE_PID"
expect "UC-001" missingEndpoints '["docker", "management", "control"]'
for r in lock-not-held engine-not-ready-after-startup docker-socket-missing management-socket-missing control-socket-missing; do has_reason "$r" || fail "UC-001: missing reason $r"; done
expect "UC-001" endpoints.docker.exists false; expect "UC-001" endpoints.management.exists false; expect "UC-001" endpoints.control.exists false
hb status > "$T/human.out" 2>&1
grep -q "degraded" "$T/human.out" && grep -q "unreachable" "$T/human.out" && grep -q "may still be running and serving" "$T/human.out" || fail "human status does not explain the incident: $(cat "$T/human.out")"
! grep -qE "Harpoon: stopped|VM stopped|is stopped|not running|has stopped" "$T/human.out" || fail "human status claims a live engine is stopped: $(cat "$T/human.out")"
pass "UC-001: degraded + live, pid $ENGINE_PID, all three endpoints named, the lock reported, and the text claims nothing stopped"

before_pid=$(cat "$NS/runtime.pid"); before_json=$(cksum < "$NS/runtime.json")
procs_before=$(pgrep -f harpoon-fake-engine | wc -l | tr -d ' ')
rc=0; hb start --kernel /nonexistent --initramfs /nonexistent >"$T/start.out" 2>&1 || rc=$?
[ "$rc" = 10 ] || fail "UC-001: start against a live engine exited $rc, wanted 10: $(cat "$T/start.out")"
grep -qi "already running" "$T/start.out" || fail "start did not say the engine is already running: $(cat "$T/start.out")"
[ "$(pgrep -f harpoon-fake-engine | wc -l | tr -d ' ')" = "$procs_before" ] || fail "start changed the number of engine processes"
kill -0 "$ENGINE_PID" 2>/dev/null || fail "start signalled or stopped the live engine"
[ "$(cat "$NS/runtime.pid")" = "$before_pid" ] && [ "$(cksum < "$NS/runtime.json")" = "$before_json" ] || fail "start rewrote the live engine's runtime files"
[ ! -e "$NS/harpoon-stop" ] || fail "start asked the live engine to stop"
[ ! -e "$NS/harpoon.log" ] || [ "$(grep -c 'starting VM' "$NS/harpoon.log" 2>/dev/null || true)" = 0 ] || fail "a VM start was logged"
pass "UC-001: start refuses (exit 10), spawns nothing, signals nothing, and leaves the live engine's files and log alone"

rc=0; hb doctor >"$T/doctor.out" 2>&1 || rc=$?
[ "$rc" = 1 ] || fail "UC-001: doctor exited $rc, wanted 1 (an abnormal runtime must not be clean): $(tail -5 "$T/doctor.out")"
grep -q "FAIL  RUNTIME UNREACHABLE" "$T/doctor.out" || fail "doctor has no prominent runtime failure line"
for e in "Docker socket" "management socket" "control socket"; do grep -q "FAIL  endpoint missing: $e" "$T/doctor.out" || fail "doctor does not name the missing $e"; done
summary=$(grep -E '[0-9]+ passed, [0-9]+ warnings, [0-9]+ failures' "$T/doctor.out" | tail -1)
case "$summary" in *" 0 failures"*) fail "doctor summary reads clean: $summary";; esac
! grep -q "VM stopped" "$T/doctor.out" || fail "doctor says the VM is stopped about a live engine"
pass "UC-001: doctor exits 1 with a prominent FAIL, names every missing endpoint, and its summary is not clean ($summary)"

# recovery: Docker comes back; the very same engine reads as running (state is derived, never latched)
docker_up; STATUS=$(status_json)
expect "recovery" state running; expect "recovery" dockerReady true; has_reason docker-socket-missing && fail "recovery still reports the Docker socket missing" || true
has_reason management-socket-missing || fail "recovery: management socket should still be reported missing"
pass "recovery: once Docker answers the same engine is 'running', with the still-missing management and control endpoints listed"
listener "$NS/harpoon-mgmt.sock"; listener "$NS/harpoon-control"; touch "$NS/harpoon.lock"
STATUS=$(status_json); expect "recovery" state running
pass "recovery: with every endpoint back the state is running"

# 5. Missing management socket only (Docker serving): still running, with the reason; scripts that wait for 'running' keep working.
ns; engine; GRACE=1; sleep 2; docker_up; listener "$NS/harpoon-control"; STATUS=$(status_json)
expect "mgmt missing" state running; expect "mgmt missing" missingEndpoints '["management"]'; has_reason management-socket-missing || fail "no management-socket-missing reason"
pass "live engine with only the management socket missing: running, with the reason"

# 6. Missing Docker socket only.
ns; engine; GRACE=1; sleep 2; listener "$NS/harpoon-mgmt.sock"; listener "$NS/harpoon-control"; STATUS=$(status_json)
expect "docker missing" state degraded; expect "docker missing" missingEndpoints '["docker"]'; has_reason docker-socket-missing || fail "no docker-socket-missing reason"
pass "live engine with only the Docker socket missing: degraded, Docker named"

# 7. Missing lock pathname with a live owner, otherwise healthy.
ns; engine; GRACE=1; sleep 2; docker_up; listener "$NS/harpoon-mgmt.sock"; listener "$NS/harpoon-control"; STATUS=$(status_json)
expect "lock missing" state running; has_reason lock-not-held || fail "no lock-not-held reason"
pass "missing lock pathname with a live owner: running, with lock-not-held (the lock is not the ownership authority)"

# 8. Stale PID metadata.
ns; echo 999999 > "$NS/runtime.pid"; STATUS=$(status_json)
expect "stale" state stale; expect "stale" live false; has_reason pid-file-stale || fail "no pid-file-stale reason"
pass "stale PID metadata: stale, not live"

# 9. Stopping.
ns; engine; GRACE=1; sleep 1; docker_up; touch "$NS/harpoon-stop"; STATUS=$(status_json)
expect "stopping" state stopping; has_reason stop-requested || fail "no stop-requested reason"
pass "a live engine with a stop requested: stopping"

# 10. Engine whose runtime files are GONE: plain status cannot see it (stopped); the opt-in process scan finds it, and start still refuses.
ns; engine "$NS/data/harpoon-root.img"; ENGINE_PID=$EPID; rm -f "$NS/runtime.pid" "$NS/runtime.json"; GRACE=1
STATUS=$(status_json); expect "no metadata (plain)" state stopped
STATUS=$(hb status --json --verify 2>/dev/null); expect "no metadata (verified)" state degraded; expect "no metadata (verified)" live true
has_reason engine-found-without-metadata || fail "no engine-found-without-metadata reason"
printf '%s' "$STATUS" | python3 -I -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if $ENGINE_PID in d['verification']['diskWriterPids'] else 1)" || fail "the verification does not list the process holding the disk"
rc=0; hb start --kernel /nonexistent --initramfs /nonexistent >"$T/start.out" 2>&1 || rc=$?
{ [ "$rc" = 10 ] || [ "$rc" = 12 ]; } || fail "start against an engine with no runtime files exited $rc: $(cat "$T/start.out")"
kill -0 "$ENGINE_PID" 2>/dev/null || fail "start disturbed an engine it could not identify"
pass "runtime files gone: plain status says stopped, 'status --verify' finds the engine (degraded, live), and start still refuses"
rc=0; hb doctor >"$T/doctor.out" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -q "FAIL  the runtime files say nothing is running" "$T/doctor.out" || fail "doctor did not report metadata/process disagreement (exit $rc)"
pass "doctor reports the disagreement between the runtime files and the observed processes"

# 11. Cost: the polled path stays cheap, and the opt-in scan stays bounded. (Informational numbers are printed; the bounds are generous.)
ns; engine; GRACE=1; sleep 1
t0=$(python3 -I -c "import time; print(time.time())")
for i in 1 2 3 4 5 6 7 8 9 10; do hb status --json >/dev/null 2>&1; done
t1=$(python3 -I -c "import time; print(time.time())")
hb status --json --verify >/dev/null 2>&1; t2=$(python3 -I -c "import time; print(time.time())")
python3 -I -c "
a,b,c=$t0,$t1,$t2
poll=(b-a)/10; verify=c-b
print('  polled status: %.0f ms each; verified status: %.0f ms' % (poll*1000, verify*1000))
raise SystemExit(0 if poll < 1.5 and verify < 3.0 else 1)" || fail "status is too slow to poll"
pass "a polled status stays cheap and the verified one is bounded"

echo "runtime state scenarios: ALL PASSED"
