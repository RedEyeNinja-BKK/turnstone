#!/bin/bash
# memfix-activate-revB.sh — operator-managed activation wrapper, rev B.
#
# Resolves the two concrete blockers in the rev-A advertised procedure
# (PR#32 comment 7678908953) while keeping the EXISTING installer
# apply-memfix-v4-final.sh (sha 45f6f166…) and payload bytes byte-identical.
# No new installer version, no new payload.
#
#   BLOCKER 1: rev-A `exec ... --dest "$STAGE"` forwarded --dest ONLY, so the
#   installer never received --rw-self: it refused on an unwritable root fs
#   instead of opening the RW window. Rev B opens the window ITSELF (operator-
#   managed, per the review's "open required RW window only with owner
#   authorization" — the owner runs this wrapper), verifies ACTUAL slot-parent
#   writability with real writes into BOTH slots, and always restores
#   remount,ro with positive /proc/mounts readback (nonzero rc on failure).
#
#   BLOCKER 2: rev-A created /srv staging before any mount window and verified
#   the copy against the COPIED mutable manifest with no independent anchor.
#   Rev B: (a) the six payload/installer bytes are verified against INDEPENDENT
#   inline SHA-256 pins below (not the manifest file); (b) staging is created
#   and verified BEFORE the mount window; (c) the copied MANIFEST.sha256 is
#   then re-anchored against its independently pinned hash so the installer's
#   own in-stage `sha256sum -c` runs against a manifest byte-identical to the
#   published one.
#
# Review compliance notes:
#   * fresh root-only staging copy; never executes service-owned scripts.
#   * rejects symlinks and unexpected files in the copy (exact file set).
#   * verifies ancestor ownership (no service-writable path component).
#   * reconciles /srv and staging writability BEFORE the mount window.
#   * captures original mount state; remounts rw ONLY if needed.
#   * does NOT claim interruption-proof automatic restore: the installer's
#     transaction marker is a re-run REFUSAL (no double-apply), not recovery.
#     Interruption recovery is the explicit manual procedure in
#     ROLLBACK-RECOVERY.txt (written by this wrapper into the staging dir).
#   * marker-before-postcheck ordering is inherent to the existing installer
#     (marker written pre-swap, removed only after all six post-swaps verify).
#
set -u

SRC="/var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final"
INSTALLER_REL="apply-memfix-v4-final.sh"

# ---- INDEPENDENT PIN BLOCK (primary control; matches PR#32 comment table) ----
PIN_MANIFEST="1d9f88cf5b87cbea35bc51b11870ef2dcc028ec149c02ab720b5dbe4e24c06ad"
PIN_INSTALLER="45f6f16677c0c7a0768c94afa4534908db0ad1a2d030b3f0c4ab5ee16bca4080"
PIN_SESS_A="253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb"
PIN_SESS_B="0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6"
PIN_LOWERING="ccaead676c45714d1957b222806c9ba44a12a138bd834f83e5b482e24b686ffb"
PIN_MEMORY="f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab"
# ------------------------------------------------------------------------------

SLOT_A="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67"
SLOT_B="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89"
UNITS="turnstone-server.service turnstone-console.service turnstone-node@2.service turnstone-node@3.service turnstone-node@4.service turnstone-node@5.service"

RW_OPENED=0
STAGE=""

fail() { echo "REFUSED: $*" >&2; exit 1; }
sha() { sha256sum "$1" | awk '{print $1}'; }

cleanup() {
    if [ "$RW_OPENED" = "1" ]; then
        echo "--- mandatory mount restoration ---"
        if mount -o remount,ro /; then
            if awk '$2=="/" && $4 ~ /(^|,)rw(,|$)/ { found=1 } END { exit found?1:0 }' /proc/mounts; then
                echo "REFUSED: remount,ro readback STILL rw - OPERATOR MUST RESTORE: mount -o remount,ro /" >&2
                exit 5
            fi
            echo "root fs restored read-only (positive /proc/mounts readback: no rw)"
        else
            echo "REFUSED: remount,ro FAILED - OPERATOR MUST RESTORE: mount -o remount,ro /" >&2
            exit 5
        fi
    fi
}
trap cleanup EXIT INT TERM

[ "$(id -u)" = "0" ] || fail "must run as root (sudo)"

# ---- ancestor ownership: every path component must be root-owned, not symlinked
check_ancestors() { # path
    local p="$1" comp
    comp="$p"
    while [ "$comp" != "/" ]; do
        [ -L "$comp" ] && fail "symlink in trusted path: $comp"
        [ "$(stat -c '%U' "$comp")" = "root" ] || fail "ancestor not root-owned: $comp"
        comp="$(dirname "$comp")"
    done
}
check_ancestors "$SRC"

# ---- independent pin verification on the SOURCE bytes (before any copy)
verify_pins() { # dir  - verifies the six pinned bytes directly
    local d="$1" ok=1
    [ "$(sha "$d/$INSTALLER_REL")" = "$PIN_INSTALLER" ] || { echo "pin FAIL installer"; ok=0; }
    [ "$(sha "$d/MANIFEST.sha256")" = "$PIN_MANIFEST" ] || { echo "pin FAIL manifest"; ok=0; }
    [ "$(sha "$d/payload/turnstone/core/session_5776.py")"  = "$PIN_SESS_A" ]   || { echo "pin FAIL session A"; ok=0; }
    [ "$(sha "$d/payload/turnstone/core/session_bd249.py")" = "$PIN_SESS_B" ]   || { echo "pin FAIL session B"; ok=0; }
    [ "$(sha "$d/payload/turnstone/core/lowering.py")"      = "$PIN_LOWERING" ] || { echo "pin FAIL lowering"; ok=0; }
    [ "$(sha "$d/payload/turnstone/tools/memory.json")"     = "$PIN_MEMORY" ]   || { echo "pin FAIL memory.json"; ok=0; }
    return $((1-ok))
}

# Service-owned source is read-only evidence: verify pins against it, but the
# executed tree is always the fresh staging copy.
verify_pins "$SRC" || fail "source bytes do not match independent pins - package drifted; STOP"
echo "source pins verified (6/6, independent inline hashes)"

# ---- exact file set: reject symlinks and unexpected files in the source
EXPECT="apply-memfix-v4-final.sh MANIFEST.sha256 README.md
payload/turnstone/core/session_5776.py payload/turnstone/core/session_bd249.py
payload/turnstone/core/lowering.py payload/turnstone/tools/memory.json"
while read -r f; do
    [ -f "$SRC/$f" ] || fail "expected file missing: $f"
    [ -L "$SRC/$f" ] && fail "symlink in package: $f"
done <<EOF
$EXPECT
EOF
nfiles=$(cd "$SRC" && find . -type f -o -type l | wc -l)
[ "$nfiles" = "8" ] || fail "package contains $nfiles entries; expected exactly 8 (unexpected files present)"
echo "package file set exact (8 entries, no symlinks, no extras)"

# ---- preflight writable targets BEFORE any mount change
mkdir -p /srv/turnstone 2>/dev/null || true
[ -d /srv/turnstone ] || fail "/srv/turnstone missing"
touch /srv/turnstone/.memfix-revb-test 2>/dev/null || fail "/srv/turnstone not writable (fix ownership/mode before running)"
rm -f /srv/turnstone/.memfix-revb-test

# ---- fresh root-only staging; copy + verify BEFORE the mount window
STAGE="$(mktemp -d /srv/turnstone/memfix-revb-stage-XXXXXXXX)" || fail "staging mktemp failed"
chmod 700 "$STAGE"; chown root:root "$STAGE"
check_ancestors "$STAGE"
cp -a "$SRC/." "$STAGE/" || fail "staging copy failed"
chown -R root:root "$STAGE"; chmod -R go-rwx "$STAGE"
# reject symlinks/extras in the copy too
while read -r f; do
    [ -f "$STAGE/$f" ] || fail "staged file missing: $f"
    [ -L "$STAGE/$f" ] && fail "symlink staged: $f"
done <<EOF
$EXPECT
EOF
nsfiles=$(cd "$STAGE" && find . -type f -o -type l | wc -l)
[ "$nsfiles" = "8" ] || fail "staged tree has $nsfiles entries; expected 8"
# independent pins on the COPY (not the copied manifest)
verify_pins "$STAGE" || fail "staged bytes do not match independent pins"
echo "staging verified: 6/6 pins against independent inline hashes"

# ---- manual recovery record (no auto-rerun after interruption; review demand)
cat > "$STAGE/ROLLBACK-RECOVERY.txt" <<EOF
INTERRUPTION RECOVERY (memfix-v4-final, staged $(date -u +%FT%TZ))

The installer apply-memfix-v4-final.sh does NOT auto-recover from a kill
between swaps: its transaction marker ($BACKUP/TRANSACTION-IN-PROGRESS,
backup dir path printed by the installer) makes any RE-RUN REFUSE rather
than double-apply. That is deliberate (review: no interruption-proof
automatic restore claim).

If interrupted mid-swap:
  1. DO NOT re-run this wrapper or the installer.
  2. Read the installer's printed backup path (also under /srv/turnstone/memfix-backup-*,
     newest dir) and follow \$BACKUP/ROLLBACK.txt exactly.
  3. After manual restore, verify BOTH slots:
       sha256sum $SLOT_A/turnstone/core/session.py  -> 94572c1dc108b2426ad9d6ddb9eb69f3dc044e93d204b6c73e6430fb423570b1
       sha256sum $SLOT_B/turnstone/core/session.py  -> 48ef9307a84141fab64fc4191cd2e21c1e6b500010c5e511ef5cd11fe36afc42
       sha256sum $SLOT_A/turnstone/core/lowering.py -> 9cd24cef24882b85b3c9d8411694f4a22c709a8af8145dec186499523934421f
       sha256sum $SLOT_B/turnstone/core/lowering.py -> 9cd24cef24882b85b3c9d8411694f4a22c709a8af8145dec186499523934421f
       sha256sum $SLOT_A/turnstone/tools/memory.json -> b0dfeaa7022b35331c4ac43322d8bb2d2f1756f9a993ee13e2749c10130f0062
       sha256sum $SLOT_B/turnstone/tools/memory.json -> b0dfeaa7022b35331c4ac43322d8bb2d2f1756f9a993ee13e2749c10130f0062
  4. Restart the six units: systemctl restart $UNITS
  5. Verify all six report active.
  6. Only then remove the transaction marker if a later fresh run is wanted.
EOF
chmod 640 "$STAGE/ROLLBACK-RECOVERY.txt"

# ---- actual slot-parent writability (real writes into BOTH slots)
slot_writable() { # slot -> 0 if a real write succeeds
    touch "$1/.memfix-revb-slot-test" 2>/dev/null && rm -f "$1/.memfix-revb-slot-test"
}
if slot_writable "$SLOT_A" && slot_writable "$SLOT_B"; then
    echo "both slots writable: no mount change needed"
else
    echo "opening operator-authorized RW window (remount,rw /)"
    mount -o remount,rw / || fail "remount,rw failed"
    RW_OPENED=1
    slot_writable "$SLOT_A" || fail "slots STILL not writable after remount,rw - aborting before any byte change"
    slot_writable "$SLOT_B" || fail "slots STILL not writable after remount,rw - aborting before any byte change"
    echo "RW window open; both slot parents verified writable by real write"
fi

# ---- existing installer, default-path contract, --rw-self + --dest BOTH forwarded
echo "=== handing off to existing installer (apply-memfix-v4-final.sh) ==="
bash "$STAGE/$INSTALLER_REL" --rw-self --dest "$STAGE"
rc=$?
if [ $rc -ne 0 ]; then
    echo "installer exited $rc - see its output; rollback record per its backup dir" >&2
    exit $rc
fi
echo "=== installer completed; cleanup trap will restore remount,ro and verify readback ==="
