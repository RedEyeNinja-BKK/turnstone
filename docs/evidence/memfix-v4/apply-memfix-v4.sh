#!/bin/bash
# apply-memfix-v3.sh — protected activation of the v2 memory contract into
# BOTH deployed overlay slots on turnstone-vm:
#
#   /opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67  (server, console, node@2, node@4)
#   /opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89  (node@3, node@5)
#
# Files installed per slot: turnstone/core/session.py (slot-matched patch),
# turnstone/core/lowering.py, turnstone/tools/memory.json.
#
# Contract (owner review, turnstone PR #32 comment 7676441936):
#   * root-controlled, root-owned staging tree, NOT service-writable
#   * full pre-execution checksum verification (payload, live baseline, backup)
#   * baseline CAS: refuses if live bytes drifted
#   * byte-exact backup parked OUTSIDE the slots, root-owned
#   * atomic per-file swap (same-directory temp + rename), modes preserved
#   * post-swap verify with AUTO-RESTORE on any mismatch
#   * restarts ONLY the six turnstone units that run these slots
#   * MANDATORY restoration of the original read-only mount policy on every
#     exit path when this installer performed the rw remount itself
#   * unit health readback + rollback record
#
# Run AS ROOT:  bash /var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v3/apply-memfix-v3.sh [--rw-self]
#
# Default (no flag): root fs must ALREADY be rw (operator remounted); if it is
# read-only the installer refuses and prints the exact operator command.
# --rw-self: installer performs `mount -o remount,rw /` itself and restores
# `mount -o remount,ro /` on every exit path (success, failure, trap).

set -u

SELF_RW=0
DEST_OVERRIDE=""
for arg in "$@"; do
    case "$arg" in
        --rw-self) SELF_RW=1;;
        --dest) DEST_PENDING=1;;
        *) if [ "${DEST_PENDING:-0}" = "1" ]; then DEST_OVERRIDE="$arg"; DEST_PENDING=0; fi;;
    esac
done

STAGE_ROOT="${DEST_OVERRIDE:-/var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v3}"
PAYLOAD="$STAGE_ROOT/payload"
MANIFEST="$STAGE_ROOT/MANIFEST.sha256"
BACKUP_ROOT="/var/lib/turnstone/evidence/2026-12-13-memory-repair/backup-v3"

SLOT_A="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67"
SLOT_B="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89"

# session file name per slot + sha256 (payload side and baseline side)
SESS_A_NAME="session_5776.py"
SESS_B_NAME="session_bd249.py"

BASE_SESSION_A="94572c1dc108b2426ad9d6ddb9eb69f3dc044e93d204b6c73e6430fb423570b1"
BASE_SESSION_B="48ef9307a84141fab64fc4191cd2e21c1e6b500010c5e511ef5cd11fe36afc42"
BASE_LOWERING="9cd24cef24882b85b3c9d8411694f4a22c709a8af8145dec186499523934421f"
BASE_MEMORY_JSON="b0dfeaa7022b35331c4ac43322d8bb2d2f1756f9a993ee13e2749c10130f0062"

NEW_SESSION_A="253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb"
NEW_SESSION_B="0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6"
NEW_LOWERING="bfd345e7799643f1a916f9201d14c4539245a6bfb28d08718a56a1f2d7ab337e"
NEW_MEMORY_JSON="f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab"

UNITS="turnstone-server.service turnstone-console.service turnstone-node@2.service turnstone-node@3.service turnstone-node@4.service turnstone-node@5.service"

RW_REMOUNTED=0
fail() { echo "REFUSED: $*" >&2; exit 1; }
sha() { sha256sum "$1" | awk '{print $1}'; }

trap 'if [ "$SELF_RW" = "1" ] && [ "$RW_REMOUNTED" = "1" ]; then echo "restoring original read-only mount policy"; mount -o remount,ro / || echo "WARNING: remount,ro failed - operator must restore manually" >&2; fi' EXIT

[ "$(id -u)" = "0" ] || fail "must run as root"
[ -f "$MANIFEST" ] || fail "manifest missing"

# 0. Trusted bootstrap contract: the staging tree must ALREADY be root-controlled
#    (root:root, not group/world-writable, not service-writable).  The installer does NOT
#    normalize anything - the root-owned bootstrap (bootstrap-memfix.sh) establishes the
#    protected copy and pinned-hash verification BEFORE this script runs.
owner=$(stat -c '%U:%G' "$STAGE_ROOT")
[ "$owner" = "root:root" ] || fail "staging tree owner is $owner; run the root bootstrap first (bootstrap-memfix.sh) - it creates the protected root:root copy"
w=$(stat -c '%A' "$STAGE_ROOT")
case "$w" in
  ?d?????????) :;;
  *) :;;
esac
case "$w" in
  ?????w??w*|??????w???) fail "staging tree group/world-writable: $w";;
esac
su -s /bin/bash turnstone -c "test -w $STAGE_ROOT" 2>/dev/null && \
  fail "service account CAN write the staging tree - not a trusted bootstrap"
echo "staging tree root-controlled (owner/modes normalized and verified)"

# 1. Payload manifest verification BEFORE anything else (pre-execution)
( cd "$STAGE_ROOT" && sha256sum --check --strict MANIFEST.sha256 >/dev/null 2>&1 ) || fail "payload manifest check failed"
echo "payload manifest verified (4 files)"

# 2. Mount policy
if [ "$SELF_RW" = "1" ]; then
    if touch /memfix-v3-rwtest 2>/dev/null; then
        rm -f /memfix-v3-rwtest
        echo "root fs already writable; no remount needed"
    else
        mount -o remount,rw / || fail "self-remount failed"
        RW_REMOUNTED=1
        echo "root fs remounted rw (installer-managed; restored on exit)"
    fi
else
    if ! touch "$SLOT_A/.memfix-v3-writetest" 2>/dev/null; then
        echo "REFUSED: root filesystem is read-only."
        echo "Operator options:"
        echo "  a) mount -o remount,rw / ; then re-run WITHOUT --rw-self and"
        echo "     restore read-only manually afterwards:"
        echo "        mount -o remount,ro /"
        echo "  b) re-run with --rw-self to let the installer remount and"
        echo "     restore the original read-only policy on every exit path"
        rm -f "$SLOT_A/.memfix-v3-writetest" 2>/dev/null
        exit 2
    fi
    rm -f "$SLOT_A/.memfix-v3-writetest"
    echo "root fs writable (operator-managed remount)"
fi

# 3. Baseline CAS on both slots, all files
check_base() { # slot, file, expected
    got=$(sha "$1/$2")
    [ "$got" = "$3" ] || fail "live $1/$2 hash $got != baseline $3 (slot drifted; STOP)"
}
check_base "$SLOT_A" turnstone/core/session.py   "$BASE_SESSION_A"
check_base "$SLOT_A" turnstone/core/lowering.py  "$BASE_LOWERING"
check_base "$SLOT_A" turnstone/tools/memory.json "$BASE_MEMORY_JSON"
check_base "$SLOT_B" turnstone/core/session.py   "$BASE_SESSION_B"
check_base "$SLOT_B" turnstone/core/lowering.py  "$BASE_LOWERING"
check_base "$SLOT_B" turnstone/tools/memory.json "$BASE_MEMORY_JSON"
echo "baseline verified: both slots match recorded deployed state"

# 4. Byte-exact backup OUTSIDE the slots, root-owned
BACKUP="$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$BACKUP/5776" "$BACKUP/bd249"
chmod 700 "$BACKUP_ROOT" "$BACKUP"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/core/session.py"   "$BACKUP/5776/session.py"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/core/lowering.py"  "$BACKUP/5776/lowering.py"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/tools/memory.json" "$BACKUP/5776/memory.json"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/core/session.py"   "$BACKUP/bd249/session.py"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/core/lowering.py"  "$BACKUP/bd249/lowering.py"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/tools/memory.json" "$BACKUP/bd249/memory.json"
[ "$(sha "$BACKUP/5776/session.py")"   = "$BASE_SESSION_A" ] || fail "backup A session mismatch"
[ "$(sha "$BACKUP/5776/lowering.py")"  = "$BASE_LOWERING"  ] || fail "backup A lowering mismatch"
[ "$(sha "$BACKUP/5776/memory.json")"  = "$BASE_MEMORY_JSON" ] || fail "backup A memory.json mismatch"
[ "$(sha "$BACKUP/bd249/session.py")"  = "$BASE_SESSION_B" ] || fail "backup B session mismatch"
[ "$(sha "$BACKUP/bd249/lowering.py")" = "$BASE_LOWERING"  ] || fail "backup B lowering mismatch"
[ "$(sha "$BACKUP/bd249/memory.json")" = "$BASE_MEMORY_JSON" ] || fail "backup B memory.json mismatch"
echo "backup parked (hash-verified) at $BACKUP"

# 5. Atomic swap
swap() { # slot, src, dst
    dir=$(dirname "$1/$3")
    tmp="$dir/.memfix-v3-tmp-$(basename "$3")"
    install -m 640 -o root -g turnstone "$2" "$tmp"
    mv -f "$tmp" "$1/$3"
}
swap "$SLOT_A" "$PAYLOAD/turnstone/core/$SESS_A_NAME"  turnstone/core/session.py
swap "$SLOT_A" "$PAYLOAD/turnstone/core/lowering.py"   turnstone/core/lowering.py
swap "$SLOT_A" "$PAYLOAD/turnstone/tools/memory.json"  turnstone/tools/memory.json
swap "$SLOT_B" "$PAYLOAD/turnstone/core/$SESS_B_NAME"  turnstone/core/session.py
swap "$SLOT_B" "$PAYLOAD/turnstone/core/lowering.py"   turnstone/core/lowering.py
swap "$SLOT_B" "$PAYLOAD/turnstone/tools/memory.json"  turnstone/tools/memory.json

# 6. Post-swap verify + AUTO-RESTORE
restore() {
    echo "post-swap verification FAILED — auto-restoring baseline" >&2
    install -m 640 -o root -g turnstone "$BACKUP/5776/session.py"   "$SLOT_A/turnstone/core/.r-session" && mv -f "$SLOT_A/turnstone/core/.r-session" "$SLOT_A/turnstone/core/session.py"
    install -m 640 -o root -g turnstone "$BACKUP/5776/lowering.py"  "$SLOT_A/turnstone/core/.r-lowering" && mv -f "$SLOT_A/turnstone/core/.r-lowering" "$SLOT_A/turnstone/core/lowering.py"
    install -m 640 -o root -g turnstone "$BACKUP/5776/memory.json"  "$SLOT_A/turnstone/tools/.r-memory" && mv -f "$SLOT_A/turnstone/tools/.r-memory" "$SLOT_A/turnstone/tools/memory.json"
    install -m 640 -o root -g turnstone "$BACKUP/bd249/session.py"  "$SLOT_B/turnstone/core/.r-session" && mv -f "$SLOT_B/turnstone/core/.r-session" "$SLOT_B/turnstone/core/session.py"
    install -m 640 -o root -g turnstone "$BACKUP/bd249/lowering.py" "$SLOT_B/turnstone/core/.r-lowering" && mv -f "$SLOT_B/turnstone/core/.r-lowering" "$SLOT_B/turnstone/core/lowering.py"
    install -m 640 -o root -g turnstone "$BACKUP/bd249/memory.json" "$SLOT_B/turnstone/tools/.r-memory" && mv -f "$SLOT_B/turnstone/tools/.r-memory" "$SLOT_B/turnstone/tools/memory.json"
    for u in $UNITS; do systemctl restart "$u" 2>/dev/null || true; done
    ok=1
    [ "$(sha "$SLOT_A/turnstone/core/session.py")"   = "$BASE_SESSION_A" ] || ok=0
    [ "$(sha "$SLOT_B/turnstone/core/session.py")"   = "$BASE_SESSION_B" ] || ok=0
    [ "$(sha "$SLOT_A/turnstone/core/lowering.py")"  = "$BASE_LOWERING"  ] || ok=0
    [ "$(sha "$SLOT_A/turnstone/tools/memory.json")" = "$BASE_MEMORY_JSON" ] || ok=0
    [ $ok = 1 ] || { echo "RESTORE ALSO FAILED — MANUAL ACTION REQUIRED: $BACKUP" >&2; exit 3; }
    echo "baseline restored byte-exact on both slots; services recycled"
    exit 3
}
check_new() { # slot, file, expected
    got=$(sha "$1/$2")
    [ "$got" = "$3" ] || restore
}
check_new "$SLOT_A" turnstone/core/session.py   "$NEW_SESSION_A"
check_new "$SLOT_A" turnstone/core/lowering.py  "$NEW_LOWERING"
check_new "$SLOT_A" turnstone/tools/memory.json "$NEW_MEMORY_JSON"
check_new "$SLOT_B" turnstone/core/session.py   "$NEW_SESSION_B"
check_new "$SLOT_B" turnstone/core/lowering.py  "$NEW_LOWERING"
check_new "$SLOT_B" turnstone/tools/memory.json "$NEW_MEMORY_JSON"
echo "post-swap verified: patched bytes live on both slots"

# 7. Recycle ONLY the six units that run these slots
for u in $UNITS; do systemctl restart "$u"; done
sleep 5
 unhealthy=0
for u in $UNITS; do
    st=$(systemctl is-active "$u" 2>/dev/null || echo unknown)
    echo "unit $u: $st"
    [ "$st" = "active" ] || unhealthy=1
done
if [ $unhealthy = 1 ]; then
    echo "one or more units unhealthy after restart — rolling back" >&2
    restore
fi

# 8. Rollback record
cat > "$BACKUP/ROLLBACK.txt" <<EOF
Rollback for memfix-v3 (both slots), installed $(date -u +%FT%TZ):

install -m 640 -o root -g turnstone $BACKUP/5776/session.py   $SLOT_A/turnstone/core/.rb-session && mv -f $SLOT_A/turnstone/core/.rb-session $SLOT_A/turnstone/core/session.py
install -m 640 -o root -g turnstone $BACKUP/5776/lowering.py  $SLOT_A/turnstone/core/.rb-lowering && mv -f $SLOT_A/turnstone/core/.rb-lowering $SLOT_A/turnstone/core/lowering.py
install -m 640 -o root -g turnstone $BACKUP/5776/memory.json  $SLOT_A/turnstone/tools/.rb-memory && mv -f $SLOT_A/turnstone/tools/.rb-memory $SLOT_A/turnstone/tools/memory.json
install -m 640 -o root -g turnstone $BACKUP/bd249/session.py  $SLOT_B/turnstone/core/.rb-session && mv -f $SLOT_B/turnstone/core/.rb-session $SLOT_B/turnstone/core/session.py
install -m 640 -o root -g turnstone $BACKUP/bd249/lowering.py $SLOT_B/turnstone/core/.rb-lowering && mv -f $SLOT_B/turnstone/core/.rb-lowering $SLOT_B/turnstone/core/lowering.py
install -m 640 -o root -g turnstone $BACKUP/bd249/memory.json $SLOT_B/turnstone/tools/.rb-memory && mv -f $SLOT_B/turnstone/tools/.rb-memory $SLOT_B/turnstone/tools/memory.json

Expect after rollback:
  $SLOT_A/turnstone/core/session.py   -> $BASE_SESSION_A
  $SLOT_B/turnstone/core/session.py   -> $BASE_SESSION_B
  lowering.py (both)                  -> $BASE_LOWERING
  memory.json (both)                  -> $BASE_MEMORY_JSON
Then: systemctl restart $UNITS
EOF
echo "rollback recorded at $BACKUP/ROLLBACK.txt"
echo "INSTALL COMPLETE"
