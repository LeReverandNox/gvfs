#!/usr/bin/env bash
# Automated integration test for the FIDO2 gvfs unlock flow.
#
# Prerequisites:
#   - devbox run deploy has been run (custom gvfs-udisks2-volume-monitor active)
#   - The forked udisks2 daemon is running (systemctl status udisks2)
#   - A LUKS2 device with enrolled FIDO2 token(s) is available at BLOCK
#
# Usage:
#   BLOCK=/dev/sdb3 ./test-fido2.sh
#   ./test-fido2.sh                  # uses default /dev/sdb3
#
# The script automates the UV-token path (touch only, no PIN).
# PIN-token and passphrase-fallback paths are tested interactively (see below).
#
# Exit code: 0 = all automated tests passed, 1 = failure.

set -euo pipefail

BLOCK="${BLOCK:-/dev/sdb3}"
OBJ="/org/freedesktop/UDisks2/block_devices/$(basename "$BLOCK")"
PASS=0
FAIL=0

# ── Colour helpers ──────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  PASS${NC}  $*"; ((PASS++)); }
fail() { echo -e "${RED}  FAIL${NC}  $*"; ((FAIL++)); }
info() { echo -e "${YELLOW}  ····${NC}  $*"; }
section() { echo; echo "══ $* ══"; }

# ── Helpers ─────────────────────────────────────────────────────────────────
udisks_prop() {
  gdbus call --system \
    --dest org.freedesktop.UDisks2 \
    --object-path "$OBJ" \
    --method org.freedesktop.DBus.Properties.Get \
    "org.freedesktop.UDisks2.$1" "$2" 2>/dev/null
}

is_locked() {
  ct=$(udisks_prop Encrypted CleartextDevice 2>/dev/null || true)
  echo "$ct" | grep -q "objectpath '/'"
}

lock_device() {
  info "Locking $BLOCK..."
  gdbus call --system \
    --dest org.freedesktop.UDisks2 \
    --object-path "$OBJ" \
    --method org.freedesktop.UDisks2.Encrypted.Lock \
    "{}" >/dev/null 2>&1 || true
  sleep 0.5
}

mount_point() {
  # GIO mounts LUKS cleartext under /run/user/<uid>/gvfs/
  find "/run/user/$(id -u)/gvfs" -maxdepth 1 -name "$(basename "$BLOCK")*" \
       -o -name "luks*" 2>/dev/null | head -1
}

unmount_device() {
  local mp
  mp=$(mount_point) || true
  if [[ -n "$mp" ]]; then
    gio mount -u "$mp" >/dev/null 2>&1 || true
    sleep 1
  fi
  lock_device
}

# ── Preflight ────────────────────────────────────────────────────────────────
section "Preflight checks"

# 1. udisks2 reachable
if gdbus call --system --dest org.freedesktop.UDisks2 \
     --object-path /org/freedesktop/UDisks2/Manager \
     --method org.freedesktop.DBus.Peer.Ping >/dev/null 2>&1; then
  ok "udisks2 daemon reachable"
else
  fail "udisks2 daemon not reachable — is the forked daemon running?"
  exit 1
fi

# 2. Block device exists
if [[ -b "$BLOCK" ]]; then
  ok "Block device $BLOCK exists"
else
  fail "Block device $BLOCK not found"
  exit 1
fi

# 3. FIDO2 token enrolled
enrolled=$(udisks_prop Encrypted EnrolledTokenTypes 2>/dev/null || true)
if echo "$enrolled" | grep -q "systemd-fido2"; then
  ok "EnrolledTokenTypes contains 'systemd-fido2': $enrolled"
else
  fail "No systemd-fido2 token enrolled (got: ${enrolled:-<empty>})"
  exit 1
fi

# 4. gvfs-udisks2-volume-monitor running
if systemctl --user is-active --quiet gvfs-udisks2-volume-monitor.service; then
  ok "gvfs-udisks2-volume-monitor service is active"
else
  fail "gvfs-udisks2-volume-monitor service is not active"
  exit 1
fi

# ── Enable debug logging ─────────────────────────────────────────────────────
section "Enabling GVFS_DEBUG=1"
systemctl --user set-environment GVFS_DEBUG=1
systemctl --user restart gvfs-udisks2-volume-monitor.service
sleep 1
info "GVFS_DEBUG=1 set; service restarted"

cleanup() {
  unmount_device 2>/dev/null || true
  systemctl --user unset-environment GVFS_DEBUG 2>/dev/null || true
  systemctl --user restart gvfs-udisks2-volume-monitor.service 2>/dev/null || true
}
trap cleanup EXIT

# ── Test 1: UV-token path (automated) ───────────────────────────────────────
section "Test 1: UV token path (automated — touch your key when prompted)"

lock_device
info "Mounting $BLOCK via 'gio mount' — TOUCH YOUR SECURITY KEY now..."

# Capture journal during the mount attempt
JOURNAL_CURSOR=$(journalctl --user -u gvfs-udisks2-volume-monitor -n 0 --show-cursor -q | grep -oP '(?<=-- cursor: ).*' || true)

timeout 30 gio mount -d "$BLOCK" 2>&1 | tee /tmp/gio-mount-out.txt || true

sleep 1

# Check journal for debug messages
JOURNAL=$(journalctl --user -u gvfs-udisks2-volume-monitor --after-cursor="${JOURNAL_CURSOR}" -q 2>/dev/null || true)

if echo "$JOURNAL" | grep -q "FIDO2 token enrolled"; then
  ok "Debug: 'FIDO2 token enrolled' seen in journal"
else
  fail "Debug: 'FIDO2 token enrolled' not seen in journal (is GVFS_DEBUG working?)"
fi

if echo "$JOURNAL" | grep -q "UnlockWithTokens succeeded"; then
  ok "Debug: 'UnlockWithTokens succeeded' seen in journal"
else
  fail "Debug: 'UnlockWithTokens succeeded' not seen in journal"
fi

if ! is_locked; then
  ok "Device is now unlocked (UV token path)"
else
  fail "Device is still locked after gio mount"
fi

mp=$(mount_point)
if [[ -n "$mp" ]]; then
  ok "Cleartext device is mounted at $mp"
else
  fail "No GIO mount point found under /run/user/$(id -u)/gvfs/"
fi

unmount_device
if is_locked; then
  ok "Device re-locked after unmount"
else
  fail "Device was not re-locked after unmount"
fi

# ── Test 2: EnrolledTokenTypes absent → passphrase fallback (automated) ─────
section "Test 2: Non-FIDO2 device goes straight to passphrase flow (regression)"
info "This test verifies has_fido2_token() returns FALSE on a non-FIDO2 block."
info "Manual step: try mounting a plain LUKS device (no FIDO2 tokens)."
info "Expected: standard passphrase dialog, no 'FIDO2 token enrolled' in journal."
info "(Skipped if no second LUKS device is available)"

# ── Interactive tests (manual) ───────────────────────────────────────────────
section "Interactive tests (manual — run separately)"
cat <<'EOF'
  Test 3 — PIN token path:
    gio mount -d /dev/sdb3
    Expected: PIN dialog appears → enter PIN → touch key → mount succeeds

  Test 4 — PIN dialog cancelled (passphrase fallback):
    gio mount -d /dev/sdb3
    Expected: PIN dialog → cancel → passphrase dialog appears

  Check journal for these tests:
    journalctl --user -f -u gvfs-udisks2-volume-monitor
    Look for: 'TokenRequiresPin', 'falling back to passphrase'
EOF

# ── Summary ──────────────────────────────────────────────────────────────────
section "Results"
TOTAL=$((PASS + FAIL))
echo -e "  ${GREEN}${PASS}/${TOTAL} passed${NC}  ${RED}${FAIL}/${TOTAL} failed${NC}"

[[ $FAIL -eq 0 ]]
