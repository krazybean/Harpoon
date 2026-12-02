#!/bin/sh
set -eu
PREFIX="/usr/local"
PURGE=0
if [ "${1:-}" = "--purge" ]; then PURGE=1; fi
echo "[uninstall] checking Harpoon status..." >&2
if harpoon status 2>&1 | grep -q "running" 2>/dev/null; then
  echo "[uninstall] Harpoon is running. Run 'harpoon stop' first." >&2
  exit 1
fi
# `harpoon status` can be wrong about a live engine whose runtime files are gone, and --purge deletes the persistent disk. Evidence that
# does not depend on /tmp files stops the uninstall (a snapshot; it cannot see other users' processes).
# --- ownership check begin
SUPPORT="$HOME/Library/Application Support/Harpoon"
# (overridable only so the test can run this block against fixtures)
LSOF="${HARPOON_LSOF:-/usr/sbin/lsof}"
LEGACY_LOCK="${HARPOON_LEGACY_LOCK:-/tmp/harpoon.lock}"
# If this cannot be checked, do not proceed: "found nothing" is only evidence when the check ran.
if [ ! -x "$LSOF" ]; then
  echo "[uninstall] cannot verify whether Harpoon is running ($LSOF is missing); not proceeding." >&2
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
  echo "[uninstall] Harpoon appears to be running ($busy). Run 'harpoon stop', confirm the engine and its virtualization helper have exited, then try again." >&2
  exit 1
fi
# --- ownership check end
if [ ! -w "$PREFIX/bin" ] && [ -f "$PREFIX/bin/harpoon" ]; then SUDO="sudo"; else SUDO=""; fi
if [ -f "$PREFIX/bin/harpoon" ]; then
  $SUDO rm -f "$PREFIX/bin/harpoon"
  echo "[uninstall] removed $PREFIX/bin/harpoon" >&2
fi
if [ -d "$PREFIX/lib/harpoon" ]; then
  $SUDO rm -rf "$PREFIX/lib/harpoon"
  echo "[uninstall] removed $PREFIX/lib/harpoon" >&2
fi
# never remove user data by default
USER_DATA="$HOME/Library/Application Support/Harpoon"
if [ $PURGE -eq 1 ]; then
  echo "[uninstall] --purge: removing $USER_DATA" >&2
  # strict validation: only remove if path is exactly that
  case "$USER_DATA" in
    "$HOME/Library/Application Support/Harpoon") rm -rf "$USER_DATA" 2>/dev/null || true; echo "[uninstall] purged user data" >&2 ;;
    *) echo "[uninstall] refusing to purge unexpected path $USER_DATA" >&2; exit 1 ;;
  esac
  # also check fallback
  rm -rf /tmp/harpoon-runtime 2>/dev/null || true
else
  echo "[uninstall] preserved user data at $USER_DATA (use --purge to remove)" >&2
fi
# Docker context: only remove if owned
if command -v docker >/dev/null 2>&1; then
  if docker context inspect harpoon 2>&1 | grep -q "unix:///tmp/harpoon-docker.sock"; then
    echo "[uninstall] removing harpoon Docker context" >&2
    docker context rm harpoon 2>&1 | tail -n 3 || true
    # if current was harpoon, switch to default
    if [ "$(docker context show 2>&1 | tr -d '\n')" = "harpoon" ]; then docker context use default 2>&1 | tail -n 3 || true; fi
  else
    echo "[uninstall] harpoon context not owned, not removing" >&2
  fi
fi
echo "[uninstall] done" >&2
