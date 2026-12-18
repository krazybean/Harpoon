#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

say() {
  printf '\n==> %s\n' "$*"
}

need() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: required tool not found: $1" >&2
    exit 127
  }
}

# Step selection. A local run executes every step (the default, and the complete validation). CI sets
# HARPOON_VALIDATE_GROUPS to a space-separated subset chosen by tools/ci/classify.py (docs/ci.md). Groups: build runtime
# workflows vmworkflows release frontend tauri. A step runs if any of its groups is selected, and a selected group pulls in what it
# consumes: runtime and tauri need the built runtime, tauri needs the built frontend (src-tauri embeds ../dist).
# HARPOON_VALIDATE_LIST=1 prints "<selected 0|1><TAB><groups><TAB><title>" for every step and runs nothing (tools/ci/test_ci.py uses it).
SELECTED="${HARPOON_VALIDATE_GROUPS:-all}"
for g in $SELECTED; do
  case "$g" in all|build|runtime|workflows|vmworkflows|release|frontend|tauri) ;; *) echo "ERROR: unknown validation group: $g" >&2; exit 2 ;; esac
done
case " $SELECTED " in *" runtime "*|*" tauri "*) SELECTED="$SELECTED build" ;; esac
case " $SELECTED " in *" tauri "*) SELECTED="$SELECTED frontend" ;; esac

step() { # step "<groups>" "<title>": announce and return 0 if the step is selected, else return 1
  want=0
  case " $SELECTED " in *" all "*) want=1 ;; esac
  for g in $1; do
    case " $SELECTED " in *" $g "*) want=1 ;; esac
  done
  if [ "${HARPOON_VALIDATE_LIST:-}" = 1 ]; then printf '%s\t%s\t%s\n' "$want" "$1" "$2"; return 1; fi
  if [ "$want" = 1 ]; then say "$2"; return 0; fi
  printf '\n==> SKIPPED (groups not selected: %s): %s\n' "$1" "$2"
  return 1
}

if [ "${HARPOON_VALIDATE_LIST:-}" != 1 ]; then
need xcrun
need node
need npm
need cargo

case "$(uname -s)" in
  Darwin) ;;
  *)
    echo "ERROR: Harpoon validation requires macOS because the runtime links Virtualization.framework." >&2
    exit 2
    ;;
esac

NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
# Node 22 is required: the frontend unit tests import TypeScript modules with
# --experimental-strip-types, which Node 20 rejects.
if [ "$NODE_MAJOR" != "22" ]; then
  echo "ERROR: Harpoon desktop validation requires Node 22; found $(node --version)." >&2
  echo "See docs/building.md for the supported Node/NVM setup." >&2
  exit 2
fi
fi

if step "build" "Build Harpoon runtime"; then
bash harpoon/build.sh

fi

if step "runtime" "Run CLI parity regression suite"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/cli-parity-test.sh

fi

if step "runtime" "Run lifecycle isolation regression suite (private namespace, fake engine)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-lifecycle-isolation.sh

fi

if step "runtime" "Run guest stale-runtime regression (init text, sandboxed)"; then
bash tools/guest-builder/regression-guest-stale-runtime.sh

fi

if step "runtime" "Run engine ownership regression (private namespaces, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-engine-ownership.sh

fi

if step "runtime" "Run runtime ownership regression (real sources, mutation-checked; no VM, no production path)"; then
sh harpoon/regression-runtime-ownership.sh

fi

if step "runtime" "Run installer safeguards (fixtures and a fake HOME only; never installs or removes anything)"; then
sh harpoon/regression-install-safeguards.sh

fi

if step "runtime" "Run engine-level ownership checks (private namespaces, no VM; production-disk checks only on a disposable CI home)"; then
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then export HARPOON_DISPOSABLE_HOME=1; fi
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-ownership-engine.sh

fi

if step "runtime" "Run runtime state classification (Swift, Rust and UI decision layers, mutation-checked; no VM)"; then
sh harpoon/regression-runtime-classification.sh

fi

if step "runtime" "Run runtime state scenarios (stand-in engine in private namespaces, including the UC-001 incident; no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-state.sh

fi

if step "runtime" "Run bounded runtime logging (rotation, bounded reads, memory and time at 1 MiB / 100 MiB / 684 MB; no VM)"; then
# CI has the memory to measure the pre-change whole-file read at the size of the incident (about twice the file); a developer Mac measures it to 100 MiB.
HARPOON_LEGACY_MAX_MB="${HARPOON_LEGACY_MAX_MB:-$([ -n "${GITHUB_ACTIONS:-}" ] && echo 700 || echo 100)}" HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-log.sh

fi

if step "runtime" "Run config precedence regression (private namespace, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-config-precedence.sh

fi

if step "runtime" "Run root disk regression (private namespace, fake template, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-root-disk.sh

fi

if step "runtime" "Run disk size regression (private namespaces, fake template, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-size.sh

fi

if step "runtime" "Run disk expansion regression (private namespaces, stand-in process, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-expand.sh

fi

if step "runtime" "Run disk reclaim regression (private namespace, stand-in process, fake guest management socket, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-reclaim.sh

fi

if step "runtime" "Run bridge connection lifecycle regression (socketpair doubles, no VM)"; then
sh harpoon/regression-bridge-pair.sh

fi

if step "runtime" "Run resource safeguard regression (serial collector flood, memory admission, guest idle loop; mutation-checked, no VM)"; then
sh harpoon/regression-resource-safeguards.sh

fi

if step "runtime vmworkflows" "Run VM test containment regression (fake engines and helpers, mutation-checked, no VM)"; then
sh harpoon/regression-vm-test-guard.sh

fi

if step "runtime" "Run namespace disk status regression (private namespace, read-only, no VM)"; then
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-namespace-disk-status.sh

fi

if step "runtime" "Run asset resolution regression (scratch binary, private namespaces, no VM)"; then
sh harpoon/regression-asset-resolution.sh

fi

if step "runtime workflows" "Run lifecycle safety regression suite"; then
python3 harpoon/regression-lifecycle-safety.py

fi

if step "runtime" "Run host path translation regression suite"; then
sh harpoon/regression-host-path.sh

fi

if step "runtime" "Run published-port routing regression"; then
sh harpoon/regression-published-port-route.sh

fi

if step "runtime" "Run deterministic host path fuzz suite"; then
sh harpoon/fuzz-host-path.sh
fi

UI_DIR="$ROOT/ui/harpoon-desktop"

if step "release runtime workflows" "Run CI classifier, gate and validation inventory tests"; then
python3 -I tools/ci/test_ci.py
fi

if step "release" "Run release tooling preflight"; then
sh tools/release-preflight.sh

fi

if step "frontend" "Install reproducible frontend dependencies when needed"; then
if [ ! -d "$UI_DIR/node_modules" ]; then
  (
    cd "$UI_DIR"
    npm ci
  )
fi

fi

if step "frontend" "Run frontend unit tests"; then
(
  cd "$UI_DIR"
  npm test
)

fi

if step "frontend" "Build frontend"; then
(
  cd "$UI_DIR"
  npm run build
)

fi

if step "tauri" "Check Tauri Rust backend"; then
cargo check --locked --manifest-path "$UI_DIR/src-tauri/Cargo.toml"

fi

if step "tauri" "Run Tauri Rust backend tests"; then
cargo test --locked --manifest-path "$UI_DIR/src-tauri/Cargo.toml"
fi

[ "${HARPOON_VALIDATE_LIST:-}" = 1 ] && exit 0
case " $SELECTED " in
  *" all "*) printf '\nHARPOON_VALIDATION_PASS\n' ;;
  *) printf '\nHARPOON_VALIDATION_PASS_PARTIAL groups=%s (not a complete validation)\n' "$SELECTED" ;;
esac
