#!/bin/sh
# Runtime state reconciliation (UC-002): the three pure decision layers, each with its tests and then MUTATION CHECKS: a copy of the source
# with one rule disabled must FAIL the same tests, so a test that cannot notice its rule being removed cannot pass.
#   1. harpoon/Sources/RuntimeClassification.swift   evidence -> state and machine-readable reasons (Swift)
#   2. ui/harpoon-desktop/src-tauri/src/runtime_state.rs   what the desktop does with a status (Rust, no dependencies: plain rustc)
#   3. ui/harpoon-desktop/src/lib/lifecycle.ts   how the UI follows a status (TypeScript, node's own test runner)
# No VM, no runtime, no production path. One compile at a time; before each, memory pressure and swap are checked and the script STOPS
# ("NOT RUN", exit 3, never a pass) rather than load a host that is short of memory. Usage: sh harpoon/regression-runtime-classification.sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
SRC="$ROOT/harpoon/Sources"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail() { echo "runtime classification FAIL: $*" >&2; exit 1; }

# A swap floor only means something where a LARGE swap exists (macOS grows a small one on demand; a CI runner has none).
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

# ---- 1. Swift ------------------------------------------------------------------------------------------------------------------------
echo "== classifier (Swift, real source)"
swift_build() { d="$tmp/swift-$1"; mkdir -p "$d"; cp "$ROOT/harpoon/regression-runtime-classification-test.swift" "$d/main.swift"; guard "compile swift $1"
  nice -n 15 xcrun swiftc -j1 -module-cache-path "$tmp/mc" "$2" "$d/main.swift" -o "$d/t" >"$d/build.log" 2>&1 || { cat "$d/build.log" >&2; fail "did not compile ($1)"; }; }
swift_build base "$SRC/RuntimeClassification.swift"
"$tmp/swift-base/t" || fail "classifier tests"
swift_mutation() { # <label> <old> <new>
  mkdir -p "$tmp/m-$1"; mutate "$SRC/RuntimeClassification.swift" "$tmp/m-$1/RuntimeClassification.swift" "$2" "$3"
  swift_build "m-$1" "$tmp/m-$1/RuntimeClassification.swift"
  if "$tmp/swift-m-$1/t" >"$tmp/swift-m-$1/out" 2>&1; then cat "$tmp/swift-m-$1/out" >&2; fail "tests still PASS with the rule removed: $1"; fi
  echo "  mutation caught: swift $1"
}
swift_mutation startup-grace   'if let age = e.ageSeconds, age >= startupGrace() {' 'if false, let age = e.ageSeconds {'
swift_mutation live-by-lock    'if live {
            var reasons' 'if identified {
            var reasons'
swift_mutation serving-needs-socket 'if e.dockerSocketExists && e.dockerReady {' 'if true {'
swift_mutation stopping        'if e.stopRequested {' 'if false {'
swift_mutation unverified      'if e.dockerUnverified {' 'if false {'
swift_mutation stale           'if e.pidRecorded { return RuntimeClassification(state: "stale"' 'if false { return RuntimeClassification(state: "stale"'
swift_mutation found-engine    'if !c.live && found {' 'if false {'
swift_mutation mismatch        'else if c.live, !v.socketOwnerPids.isEmpty, let pid = recordedPid, !v.socketOwnerPids.contains(pid) {' 'else if false, c.live, let pid = recordedPid {'

# ---- 2. Rust -------------------------------------------------------------------------------------------------------------------------
echo "== desktop decision module (Rust, plain rustc)"
RS="$ROOT/ui/harpoon-desktop/src-tauri/src/runtime_state.rs"
rust_run() { guard "rustc $1"; nice -n 15 rustc --edition 2021 --test "$2" -o "$tmp/rust-$1" >"$tmp/rust-$1.log" 2>&1 || { cat "$tmp/rust-$1.log" >&2; fail "did not compile ($1)"; }; "$tmp/rust-$1"; }
rust_run base "$RS" >"$tmp/rust-base.out" 2>&1 || { cat "$tmp/rust-base.out" >&2; fail "decision tests"; }
echo "  ok   $(grep -c ' ... ok' "$tmp/rust-base.out") decision tests"
rust_mutation() { mkdir -p "$tmp/rm-$1"; mutate "$RS" "$tmp/rm-$1/runtime_state.rs" "$2" "$3"
  if rust_run "m-$1" "$tmp/rm-$1/runtime_state.rs" >"$tmp/rm-$1/out" 2>&1; then cat "$tmp/rm-$1/out" >&2; fail "tests still PASS with the rule removed: rust $1"; fi
  echo "  mutation caught: rust $1"; }
rust_mutation live-stopped   'if live { Step::Unreachable } else { start_or_wait(f) }' 'start_or_wait(f)'
rust_mutation degraded-start 'if f.live == Some(false) { start_or_wait(f) } else { Step::Unreachable }' 'start_or_wait(f)'
rust_mutation ready          'if f.docker_ready == Some(true) { Step::Ready } else { Step::Wait }' 'Step::Ready'
rust_mutation timeout       'if f.live == Some(true) { Step::Unreachable } else { Step::Failed }' 'Step::Failed'
rust_mutation expansion      'if f.expansion_active { Step::Wait } else { Step::Start }' 'Step::Start'

# ---- 3. TypeScript -------------------------------------------------------------------------------------------------------------------
echo "== UI logic (TypeScript, node's test runner)"
NODE=${NODE:-node}
major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$major" -lt 22 ]; then for c in "$HOME"/.nvm/versions/node/v22*/bin/node; do [ -x "$c" ] && NODE=$c; done; major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0); fi
[ "$major" -ge 22 ] || { echo "NOT RUN: the UI tests need Node 22 or newer (--experimental-strip-types); found $major" >&2; exit 3; }
LIB="$ROOT/ui/harpoon-desktop/src/lib"
ts_run() { d=$1; "$NODE" --experimental-strip-types --no-warnings --test "$d/lifecycle.test.mjs" >"$d/out" 2>&1; }
mkdir -p "$tmp/ts-base"; cp "$LIB/lifecycle.ts" "$LIB/lifecycle.test.mjs" "$LIB/diskCapacity.ts" "$tmp/ts-base/"
ts_run "$tmp/ts-base" || { cat "$tmp/ts-base/out" >&2; fail "UI logic tests"; }
echo "  ok   $(grep -E '^# pass' "$tmp/ts-base/out" | tr -d '# ') UI logic tests"
ts_mutation() { d="$tmp/ts-$1"; mkdir -p "$d"; cp "$LIB/lifecycle.test.mjs" "$LIB/diskCapacity.ts" "$d/"; mutate "$LIB/lifecycle.ts" "$d/lifecycle.ts" "$2" "$3"
  if ts_run "$d"; then cat "$d/out" >&2; fail "tests still PASS with the rule removed: ts $1"; fi
  echo "  mutation caught: ts $1"; }
ts_mutation unreachable    'return status?.state === "degraded" && status.live !== false;' 'return false;'
ts_mutation phase          'if (isUnreachable(status)) return phase === "unreachable" ? null : "unreachable";' 'if (false) return phase === "unreachable" ? null : "unreachable";'
ts_mutation no-start       '&& !isUnreachable(status) && !status.diskExpansion?.active;' '&& !status.diskExpansion?.active;'
ts_mutation not-stopped    'status.state === "stopping" || isUnreachable(status)) return "docker-not-ready";' 'status.state === "stopping") return "docker-not-ready";'
ts_mutation hold           'if (phase === "unreachable" && ctx.holdUnreachable && ' 'if (false && '
ts_mutation timeout        'return last?.live === true ? "unreachable" : "failed";' 'return "failed";'
ts_mutation start-phase    'if (phase === "unreachable") return false;
  if (!status) return true;' 'if (!status) return true;'
ts_mutation panel          'if (isUnreachable(status)) return false;
  return !status?.diskExpansion?.active;' 'return !status?.diskExpansion?.active;'

echo "runtime classification: ALL PASSED (guard self-test, three layers, 21 mutation checks)"
