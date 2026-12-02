#!/bin/sh
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Determine source: if run from staged dist, SCRIPT_DIR is dist/harpoon-*/ and contains bin/lib
# If run from repo, SCRIPT_DIR is harpoon/
if [ -d "$SCRIPT_DIR/bin" ] && [ -d "$SCRIPT_DIR/lib" ]; then
  SRC="$SCRIPT_DIR"
else
  SRC="$(cd "$SCRIPT_DIR/../dist/harpoon-0.1.0-darwin-arm64" && pwd 2>/dev/null || cd "$SCRIPT_DIR/../dist/harpoon-0.1.0-dev-darwin-arm64" && pwd 2>/dev/null || echo "$SCRIPT_DIR/../dist/harpoon-0.1.0-darwin-arm64")"
fi
if [ ! -d "$SRC/bin" ]; then echo "[install] staged bin not found at $SRC/bin" >&2; exit 1; fi
PREFIX="/usr/local"
if [ "$(uname -m)" != "arm64" ]; then echo "[install] only arm64 supported" >&2; exit 1; fi
# Refuse while any Harpoon engine may be running, using evidence that does not depend on /tmp files (macOS housekeeping can delete the
# old lock file under a live engine, so it is checked but never trusted alone). This is a snapshot and cannot see other users' processes.
# Upgrading from an engine started before the ownership fix needs a controlled `harpoon stop` and confirmation that its virtualization
# helper has exited (see docs/runtime-ownership.md).
# --- ownership check begin
SUPPORT="$HOME/Library/Application Support/Harpoon"
# (overridable only so the test can run this block against fixtures)
LSOF="${HARPOON_LSOF:-/usr/sbin/lsof}"
LEGACY_LOCK="${HARPOON_LEGACY_LOCK:-/tmp/harpoon.lock}"
# If this cannot be checked, do not proceed: "found nothing" is only evidence when the check ran.
if [ ! -x "$LSOF" ]; then
  echo "[install] cannot verify whether Harpoon is running ($LSOF is missing); not proceeding." >&2
  exit 1
fi
busy=""
# 1. the pid file names a live Harpoon process
if [ -r "$SUPPORT/runtime.pid" ]; then
  pid="$(tr -dc '0-9' < "$SUPPORT/runtime.pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && ps -o command= -p "$pid" 2>/dev/null | grep -q harpoon; then busy="runtime.pid names live process $pid"; fi
fi
# 2. something has the persistent disk image open for writing (a running VM and its helper always do; a read-only reader such as an
#    indexer or backup does not count), or holds a lock file open
if [ -z "$busy" ] && [ -e "$SUPPORT/data/harpoon-root.img" ] && "$LSOF" -Fa -- "$SUPPORT/data/harpoon-root.img" 2>/dev/null | grep -qE '^a[wu]'; then busy="the disk image is open for writing"; fi
for f in "$SUPPORT/run/harpoon.lock" "$LEGACY_LOCK"; do
  if [ -z "$busy" ] && [ -e "$f" ] && "$LSOF" -t -- "$f" >/dev/null 2>&1; then busy="$f is held open"; fi
done
if [ -n "$busy" ]; then
  echo "[install] Harpoon appears to be running ($busy). Run 'harpoon stop', confirm the engine and its virtualization helper have exited, then try again." >&2
  exit 1
fi
# --- ownership check end
echo "[install] installing to $PREFIX..." >&2
# need privilege for /usr/local
if [ ! -w "$PREFIX/bin" ] && [ ! -w "$PREFIX" ]; then
  echo "[install] need sudo for $PREFIX" >&2
  SUDO="sudo"
else
  SUDO=""
fi
$SUDO mkdir -p "$PREFIX/bin" "$PREFIX/lib/harpoon"
$SUDO cp "$SRC/bin/harpoon" "$PREFIX/bin/harpoon"
$SUDO chmod +x "$PREFIX/bin/harpoon"
$SUDO cp "$SRC/lib/harpoon/Image-virt" "$PREFIX/lib/harpoon/Image-virt"
$SUDO cp "$SRC/lib/harpoon/harpoon-initramfs.cpio.gz" "$PREFIX/lib/harpoon/harpoon-initramfs.cpio.gz"
# clone-aware for sparse root image
if $SUDO cp -c "$SRC/lib/harpoon/harpoon-root.img" "$PREFIX/lib/harpoon/harpoon-root.img" 2>/dev/null; then :; elif $SUDO ditto "$SRC/lib/harpoon/harpoon-root.img" "$PREFIX/lib/harpoon/harpoon-root.img" 2>/dev/null; then :; else $SUDO cp "$SRC/lib/harpoon/harpoon-root.img" "$PREFIX/lib/harpoon/harpoon-root.img"; fi
$SUDO chmod 644 "$PREFIX/lib/harpoon/"*
# verify
if ! codesign --verify --verbose "$PREFIX/bin/harpoon" 2>&1 | grep -q "valid on disk"; then echo "[install] warning: installed binary not valid" >&2; fi
if ! codesign -d --entitlements :- "$PREFIX/bin/harpoon" 2>&1 | grep -q "com.apple.security.virtualization"; then echo "[install] warning: entitlement missing" >&2; fi
echo "[install] installed:" >&2
ls -lh "$PREFIX/bin/harpoon" "$PREFIX/lib/harpoon/"* 2>&1 | tail -n 10 >&2
echo "[install] done. Try: harpoon version; harpoon doctor" >&2
echo "[install] user data at ~/Library/Application Support/Harpoon/ (preserved)" >&2
