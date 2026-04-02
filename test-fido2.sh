#!/usr/bin/env bash
# Quick manual test script for the FIDO2 gvfs integration.
# Run AFTER deploying with:  devbox run deploy
#
# What to test:
#   1. UV token path  — no PIN dialog should appear, mount succeeds on key touch
#   2. PIN token path — PIN dialog appears, enter PIN, mount succeeds
#   3. Passphrase fallback — decline/cancel PIN → standard passphrase dialog appears
#   4. Regression — non-FIDO2 LUKS volume still goes straight to passphrase dialog

set -euo pipefail

BLOCK=/dev/sdb3
OBJ=/org/freedesktop/UDisks2/block_devices/sdb3

echo "=== FIDO2 gvfs integration test ==="
echo ""

# Ensure device is locked
echo "[setup] Checking lock state of $BLOCK..."
CLEARTEXT=$(gdbus call --system \
  --dest org.freedesktop.UDisks2 \
  --object-path "$OBJ" \
  --method org.freedesktop.DBus.Properties.Get \
  org.freedesktop.UDisks2.Encrypted CleartextDevice 2>&1)
if echo "$CLEARTEXT" | grep -qv "objectpath '/'"; then
  echo "[setup] Device appears unlocked — locking first..."
  CTOBJ=$(echo "$CLEARTEXT" | grep -oP "objectpath '\K[^']+")
  gdbus call --system \
    --dest org.freedesktop.UDisks2 \
    --object-path "$OBJ" \
    --method org.freedesktop.UDisks2.Encrypted.Lock "{}"
fi
echo "[setup] Device is locked. Ready."
echo ""

echo "=== Test 1: gio mount (triggers full gvfs flow) ==="
echo "  Open a file manager or run:  gio mount -d $BLOCK"
echo "  Expected for UV token:   key touch prompt → mount succeeds (no PIN dialog)"
echo "  Expected for PIN tokens: PIN dialog → enter PIN → key touch → mount succeeds"
echo ""

echo "=== Test 2: Passphrase fallback ==="
echo "  Same as above but cancel / dismiss the PIN dialog."
echo "  Expected: standard LUKS passphrase dialog appears immediately after."
echo ""

echo "=== Watching journal for gvfs-udisks2 messages ==="
echo "  Run in a separate terminal:"
echo "    journalctl --user -f -u gvfs-udisks2-volume-monitor"
echo ""
echo "  Key log lines to look for:"
echo "    'has_fido2_token: found systemd-fido2'  (once the debug message is added)"
echo "    'UnlockWithTokens'                        in strace if needed"
echo ""

echo "=== Check EnrolledTokenTypes via D-Bus (should show systemd-fido2) ==="
gdbus call --system \
  --dest org.freedesktop.UDisks2 \
  --object-path "$OBJ" \
  --method org.freedesktop.DBus.Properties.Get \
  org.freedesktop.UDisks2.Encrypted EnrolledTokenTypes

echo ""
echo "Done. Trigger a mount via a file manager or 'gio mount -d $BLOCK' to test."
