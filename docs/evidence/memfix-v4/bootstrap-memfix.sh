#!/bin/bash
# memfix-v4 bootstrap — the ONE privileged owner action for the Turnstone memory-contract v2 fix.
#
# What it does, in order, BEFORE anything is executed:
#   1. Verifies its own environment (root, exact source-tree hashes as pinned below).
#   2. Copies the reviewed payload + installer into a root-controlled, root-only directory
#      (/srv/turnstone/memfix-v3-<ts>) with 0700 dirs / 0640 files, root:root throughout.
#   3. Re-verifies every copied byte against the pinned hashes (independent of the source tree).
#   4. THEN, and only then, executes the installer FROM the protected copy.
#
# The installer itself never touches the source staging tree and refuses to run from a
# service-writable location.  Nothing here remounts the filesystem; the owner remounts rw
# first (this script detects ro and prints the exact command, then exits).
#
# Run AS ROOT:  bash /var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v4/bootstrap-memfix.sh
#
# Rollback: printed and written to ROLLBACK.txt by the installer inside the protected copy.

set -u

SRC="/var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v4"
DEST_ROOT="/srv/turnstone"
fail() { echo "REFUSED: $*" >&2; exit 1; }
sha() { sha256sum "$1" | awk '{print $1}'; }

[ "$(id -u)" = "0" ] || fail "must run as root"
[ -d "$SRC" ] || fail "source staging tree missing"

# ---- pinned hashes (independently reviewable; re-derive before trusting) ----
PIN_MANIFEST="61a0a3d4ab9b861a9fba8cbd65cae2f40630ca86ebf0d1cbd80735a973478187"
PIN_INSTALLER="4886b5069abc22fb8ad66d7cc7c1d9775790fbe0eb041862e774f22042dfc4da"
PIN_SESS_A="253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb"
PIN_SESS_B="0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6"
PIN_LOWER="bfd345e7799643f1a916f9201d14c4539245a6bfb28d08718a56a1f2d7ab337e"
PIN_MEMJSON="f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab"

# 1. Verify the SOURCE tree against pins before copying anything.
[ "$(sha "$SRC/MANIFEST.sha256")" = "$PIN_MANIFEST" ] || fail "source manifest hash mismatch"
[ "$(sha "$SRC/apply-memfix-v4.sh")" = "$PIN_INSTALLER" ] || fail "source installer hash mismatch"
[ "$(sha "$SRC/payload/turnstone/core/session_5776.py")" = "$PIN_SESS_A" ] || fail "source session_5776 mismatch"
[ "$(sha "$SRC/payload/turnstone/core/session_bd249.py")" = "$PIN_SESS_B" ] || fail "source session_bd249 mismatch"
[ "$(sha "$SRC/payload/turnstone/core/lowering.py")" = "$PIN_LOWER" ] || fail "source lowering mismatch"
[ "$(sha "$SRC/payload/turnstone/tools/memory.json")" = "$PIN_MEMJSON" ] || fail "source memory.json mismatch"
echo "source tree verified against pinned hashes"

# 2. Root fs must be writable for the slot swap; never remount here.
if ! touch "$DEST_ROOT/.memfix-bootstrap-rwtest" 2>/dev/null; then
    echo "REFUSED: root filesystem is read-only.  Operator runs first:"
    echo "    mount -o remount,rw /"
    echo "then re-runs this bootstrap.  After success, restore read-only with:"
    echo "    mount -o remount,ro /"
    rm -f "$DEST_ROOT/.memfix-bootstrap-rwtest" 2>/dev/null
    exit 2
fi
rm -f "$DEST_ROOT/.memfix-bootstrap-rwtest"

# 3. Create the root-controlled copy.
TS=$(date -u +%Y%m%dT%H%M%SZ)
DEST="$DEST_ROOT/memfix-v3-$TS"
mkdir -p "$DEST"
chmod 700 "$DEST"
cp "$SRC/apply-memfix-v4.sh" "$SRC/MANIFEST.sha256" "$DEST/"
cp -r "$SRC/payload" "$DEST/"
find "$DEST" -type d -exec chmod 700 {} +
find "$DEST" -type f -exec chmod 640 {} +
chmod 700 "$DEST/apply-memfix-v4.sh"
find "$DEST" -exec chown root:root {} +

# 4. Independent re-verification of the COPY (not the source).
[ "$(sha "$DEST/MANIFEST.sha256")" = "$PIN_MANIFEST" ] || fail "copied manifest mismatch"
[ "$(sha "$DEST/apply-memfix-v4.sh")" = "$PIN_INSTALLER" ] || fail "copied installer mismatch"
[ "$(sha "$DEST/payload/turnstone/core/session_5776.py")" = "$PIN_SESS_A" ] || fail "copied session_5776 mismatch"
[ "$(sha "$DEST/payload/turnstone/core/session_bd249.py")" = "$PIN_SESS_B" ] || fail "copied session_bd249 mismatch"
[ "$(sha "$DEST/payload/turnstone/core/lowering.py")" = "$PIN_LOWER" ] || fail "copied lowering mismatch"
[ "$(sha "$DEST/payload/turnstone/tools/memory.json")" = "$PIN_MEMJSON" ] || fail "copied memory.json mismatch"
( cd "$DEST" && sha256sum --check --strict MANIFEST.sha256 >/dev/null ) || fail "copied manifest --check failed"
echo "protected copy verified byte-exact at $DEST (root:root, 0700/0640)"

# 5. Execute the installer from the protected copy.  Installer re-verifies baseline CAS
#    against the LIVE slots and handles backup/verify/auto-restore/rollback itself.
exec bash "$DEST/apply-memfix-v4.sh" --dest "$DEST"
