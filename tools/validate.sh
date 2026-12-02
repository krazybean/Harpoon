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

say "Build Harpoon runtime"
bash harpoon/build.sh

say "Run CLI parity regression suite"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/cli-parity-test.sh

say "Run lifecycle isolation regression suite (private namespace, fake engine)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-lifecycle-isolation.sh

say "Run guest stale-runtime regression (init text, sandboxed)"
bash tools/guest-builder/regression-guest-stale-runtime.sh

say "Run engine ownership regression (private namespaces, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-engine-ownership.sh

say "Run runtime ownership regression (real sources, mutation-checked; no VM, no production path)"
sh harpoon/regression-runtime-ownership.sh

say "Run installer safeguards (fixtures and a fake HOME only; never installs or removes anything)"
sh harpoon/regression-install-safeguards.sh

say "Run engine-level ownership checks (private namespaces, no VM; production-disk checks only on a disposable CI home)"
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then export HARPOON_DISPOSABLE_HOME=1; fi
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-ownership-engine.sh

say "Run runtime state classification (Swift, Rust and UI decision layers, mutation-checked; no VM)"
sh harpoon/regression-runtime-classification.sh

say "Run runtime state scenarios (stand-in engine in private namespaces, including the UC-001 incident; no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-state.sh

say "Run bounded runtime logging (rotation, bounded reads, memory and time at 1 MiB / 100 MiB / 684 MB; no VM)"
# CI has the memory to measure the pre-change whole-file read at the size of the incident (about twice the file); a developer Mac measures it to 100 MiB.
HARPOON_LEGACY_MAX_MB="${HARPOON_LEGACY_MAX_MB:-$([ -n "${GITHUB_ACTIONS:-}" ] && echo 700 || echo 100)}" HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-runtime-log.sh

say "Run config precedence regression (private namespace, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-config-precedence.sh

say "Run root disk regression (private namespace, fake template, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-root-disk.sh

say "Run disk size regression (private namespaces, fake template, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-size.sh

say "Run disk expansion regression (private namespaces, stand-in process, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-expand.sh

say "Run disk reclaim regression (private namespace, stand-in process, fake guest management socket, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-disk-reclaim.sh

say "Run bridge connection lifecycle regression (socketpair doubles, no VM)"
sh harpoon/regression-bridge-pair.sh

say "Run resource safeguard regression (serial collector flood, memory admission, guest idle loop; mutation-checked, no VM)"
sh harpoon/regression-resource-safeguards.sh

say "Run VM test containment regression (fake engines and helpers, mutation-checked, no VM)"
sh harpoon/regression-vm-test-guard.sh

say "Run namespace disk status regression (private namespace, read-only, no VM)"
HARPOON_BIN="$ROOT/harpoon/build/harpoon" sh harpoon/regression-namespace-disk-status.sh

say "Run asset resolution regression (scratch binary, private namespaces, no VM)"
sh harpoon/regression-asset-resolution.sh

say "Run lifecycle safety regression suite"
python3 harpoon/regression-lifecycle-safety.py

say "Run host path translation regression suite"
sh harpoon/regression-host-path.sh

say "Run published-port routing regression"
sh harpoon/regression-published-port-route.sh

say "Run deterministic host path fuzz suite"
sh harpoon/fuzz-host-path.sh

UI_DIR="$ROOT/ui/harpoon-desktop"

say "Run release tooling preflight"
sh tools/release-preflight.sh

say "Install reproducible frontend dependencies when needed"
if [ ! -d "$UI_DIR/node_modules" ]; then
  (
    cd "$UI_DIR"
    npm ci
  )
fi

say "Run frontend unit tests"
(
  cd "$UI_DIR"
  npm test
)

say "Build frontend"
(
  cd "$UI_DIR"
  npm run build
)

say "Check Tauri Rust backend"
cargo check --locked --manifest-path "$UI_DIR/src-tauri/Cargo.toml"

say "Run Tauri Rust backend tests"
cargo test --locked --manifest-path "$UI_DIR/src-tauri/Cargo.toml"

printf '\nHARPOON_VALIDATION_PASS\n'
