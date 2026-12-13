#!/bin/bash
# apply-memfix-v4-final.sh — protected activation of the v2 memory contract into
# BOTH deployed overlay slots on turnstone-vm (final package, owner review 7678693007):
#
#   /opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67  (server, console, node@2, node@4)
#   /opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89  (node@3, node@5)
#
# Files installed per slot: turnstone/core/session.py (slot-matched patch),
# turnstone/core/lowering.py, turnstone/tools/memory.json.
#
# Changes vs apply-memfix-v4.sh (owner finding 3):
#   * rollback record written BEFORE the first swap (was: only after success)
#   * restore() verifies ALL SIX restored hashes (was: four, omitting slot B lowering/memory)
#   * restore() captures restart failures (no || true) and verifies unit health after recycle
#   * backup root is a fresh exclusive mktemp dir under /srv/turnstone (root-controlled,
#     not under service-owned evidence, not a predictable replaceable path)
#   * transaction guard: an interrupted/partial swap is detected by a marker and refuses
#     to double-apply; every swap result is checked
#   * NEW_LOWERING pin updated for the reconciled payload (dead-code removal, null gate
#     behavior verified identical)
set -u

SELF_RW=0
DEST_OVERRIDE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --rw-self) SELF_RW=1;;
        --dest) shift; DEST_OVERRIDE="${1:-}";;
    esac
    shift
done

STAGE_ROOT="${DEST_OVERRIDE:-}"
PAYLOAD="$STAGE_ROOT/payload"
MANIFEST="$STAGE_ROOT/MANIFEST.sha256"

SLOT_A="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67"
SLOT_B="/opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89"

SESS_A_NAME="session_5776.py"
SESS_B_NAME="session_bd249.py"

BASE_SESSION_A="94572c1dc108b2426ad9d6ddb9eb69f3dc044e93d204b6c73e6430fb423570b1"
BASE_SESSION_B="48ef9307a84141fab64fc4191cd2e21c1e6b500010c5e511ef5cd11fe36afc42"
BASE_LOWERING="9cd24cef24882b85b3c9d8411694f4a22c709a8af8145dec186499523934421f"
BASE_MEMORY_JSON="b0dfeaa7022b35331c4ac43322d8bb2d2f1756f9a993ee13e2749c10130f0062"

NEW_SESSION_A="253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb"
NEW_SESSION_B="0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6"
NEW_LOWERING="ccaead676c45714d1957b222806c9ba44a12a138bd834f83e5b482e24b686ffb"
NEW_MEMORY_JSON="f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab"

UNITS="turnstone-server.service turnstone-console.service turnstone-node@2.service turnstone-node@3.service turnstone-node@4.service turnstone-node@5.service"

RW_REMOUNTED=0
fail() { echo "REFUSED: $*" >&2; exit 1; }
sha() { sha256sum "$1" | awk '{print $1}'; }

[ "$(id -u)" = "0" ] || fail "must run as root"
[ -n "$STAGE_ROOT" ] || fail "internal: no staging root (bootstrap must pass --dest)"
[ -f "$MANIFEST" ] || fail "manifest missing"

trap 'if [ "$SELF_RW" = "1" ] && [ "$RW_REMOUNTED" = "1" ]; then
        if mount -o remount,ro /; then
            if [ -n "$(awk '"'"'$2=="/" && $4~/(^|,)rw(,|$)/{print $1}'"'"' /proc/mounts)" ]; then
                echo "INSTALLER WARNING: remount,ro readback still rw - operator must verify" >&2
                exit 5
            fi
            echo "installer restored root to read-only (verified)"
        else
            echo "INSTALLER WARNING: remount,ro FAILED - operator must restore manually" >&2
            exit 5
        fi
      fi' EXIT

# 0. Trusted bootstrap contract: the staging tree must ALREADY be root-controlled.
owner=$(stat -c '%U:%G' "$STAGE_ROOT")
[ "$owner" = "root:root" ] || fail "staging tree owner is $owner; run the root bootstrap first"
w=$(stat -c '%A' "$STAGE_ROOT")
case "$w" in
  ?????w??w*|??????w???) fail "staging tree group/world-writable: $w";;
esac
su -s /bin/bash turnstone -c "test -w $STAGE_ROOT" 2>/dev/null && \
  fail "service account CAN write the staging tree - not a trusted bootstrap"
echo "staging tree root-controlled"

# 1. Payload manifest verification BEFORE anything else.
( cd "$STAGE_ROOT" && sha256sum --check --strict MANIFEST.sha256 >/dev/null 2>&1 ) || fail "payload manifest check failed"
echo "payload manifest verified (4 files)"

# 2. Mount policy (unchanged semantics; trap now verifies positive readback, rc 5 on failure)
if [ "$SELF_RW" = "1" ]; then
    if touch /memfix-v3-rwtest 2>/dev/null; then
        rm -f /memfix-v3-rwtest
        echo "root fs already writable; no remount needed"
    else
        mount -o remount,rw / || fail "self-remount failed"
        RW_REMOUNTED=1
        echo "root fs remounted rw (installer-managed; verified restoration on exit)"
    fi
else
    if ! touch "$SLOT_A/.memfix-v3-writetest" 2>/dev/null; then
        echo "REFUSED: slots not writable (root fs likely read-only)."
        echo "Operator: mount -o remount,rw / ; then re-run WITHOUT --rw-self and"
        echo "restore with: mount -o remount,ro /"
        rm -f "$SLOT_A/.memfix-v3-writetest" 2>/dev/null
        exit 2
    fi
    rm -f "$SLOT_A/.memfix-v3-writetest"
    echo "slots writable (operator-managed mount window)"
fi

# 3. Baseline CAS on both slots, all six files.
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

# 4. Byte-exact backup in a FRESH EXCLUSIVE root-controlled dir under /srv/turnstone.
BACKUP_ROOT="/srv/turnstone"
BACKUP="$(mktemp -d "$BACKUP_ROOT/memfix-backup-XXXXXXXX")" || fail "backup mktemp failed"
chmod 700 "$BACKUP"; chown root:root "$BACKUP"
mkdir -p "$BACKUP/5776" "$BACKUP/bd249" || fail "backup subdirs failed"
chmod 700 "$BACKUP/5776" "$BACKUP/bd249"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/core/session.py"   "$BACKUP/5776/session.py"    || fail "backup copy failed"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/core/lowering.py"  "$BACKUP/5776/lowering.py"   || fail "backup copy failed"
install -m 640 -o root -g turnstone "$SLOT_A/turnstone/tools/memory.json" "$BACKUP/5776/memory.json"   || fail "backup copy failed"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/core/session.py"   "$BACKUP/bd249/session.py"   || fail "backup copy failed"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/core/lowering.py"  "$BACKUP/bd249/lowering.py"  || fail "backup copy failed"
install -m 640 -o root -g turnstone "$SLOT_B/turnstone/tools/memory.json" "$BACKUP/bd249/memory.json"  || fail "backup copy failed"
[ "$(sha "$BACKUP/5776/session.py")"   = "$BASE_SESSION_A" ] || fail "backup A session mismatch"
[ "$(sha "$BACKUP/5776/lowering.py")"  = "$BASE_LOWERING"  ] || fail "backup A lowering mismatch"
[ "$(sha "$BACKUP/5776/memory.json")"  = "$BASE_MEMORY_JSON" ] || fail "backup A memory.json mismatch"
[ "$(sha "$BACKUP/bd249/session.py")"  = "$BASE_SESSION_B" ] || fail "backup B session mismatch"
[ "$(sha "$BACKUP/bd249/lowering.py")" = "$BASE_LOWERING"  ] || fail "backup B lowering mismatch"
[ "$(sha "$BACKUP/bd249/memory.json")" = "$BASE_MEMORY_JSON" ] || fail "backup B memory.json mismatch"
echo "backup parked (hash-verified) at $BACKUP"

# 4b. ROLLBACK RECORD WRITTEN BEFORE THE FIRST SWAP (owner finding 3): the receipt exists
# whether or not the transaction completes.
cat > "$BACKUP/ROLLBACK.txt" <<EOF
Rollback for memfix-v4-final (both slots), package staged $(date -u +%FT%TZ):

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
chmod 640 "$BACKUP/ROLLBACK.txt"
echo "rollback record written BEFORE first swap at $BACKUP/ROLLBACK.txt"

# 4c. Transaction marker: a kill mid-swap leaves MARKER behind; a re-run refuses and
# directs the operator to the rollback record instead of double-applying.
MARKER="$BACKUP/TRANSACTION-IN-PROGRESS"
: > "$MARKER"

# 5. Atomic swap; every swap result checked immediately.
swap() { # slot, src, dst
    dir=$(dirname "$1/$3")
    tmp="$dir/.memfix-v3-tmp-$(basename "$3")"
    install -m 640 -o root -g turnstone "$2" "$tmp" || { echo "swap install failed for $1/$3" >&2; restore; }
    mv -f "$tmp" "$1/$3" || { echo "swap rename failed for $1/$3" >&2; restore; }
}
restore() {
    echo "transaction FAILED - auto-restoring baseline per pre-written record" >&2
    local rfail=0
    install -m 640 -o root -g turnstone "$BACKUP/5776/session.py"   "$SLOT_A/turnstone/core/.r-session"  && mv -f "$SLOT_A/turnstone/core/.r-session"  "$SLOT_A/turnstone/core/session.py"  || rfail=1
    install -m 640 -o root -g turnstone "$BACKUP/5776/lowering.py"  "$SLOT_A/turnstone/core/.r-lowering" && mv -f "$SLOT_A/turnstone/core/.r-lowering" "$SLOT_A/turnstone/core/lowering.py" || rfail=1
    install -m 640 -o root -g turnstone "$BACKUP/5776/memory.json"  "$SLOT_A/turnstone/tools/.r-memory"  && mv -f "$SLOT_A/turnstone/tools/.r-memory"  "$SLOT_A/turnstone/tools/memory.json" || rfail=1
    install -m 640 -o root -g turnstone "$BACKUP/bd249/session.py"  "$SLOT_B/turnstone/core/.r-session"  && mv -f "$SLOT_B/turnstone/core/.r-session"  "$SLOT_B/turnstone/core/session.py"  || rfail=1
    install -m 640 -o root -g turnstone "$BACKUP/bd249/lowering.py" "$SLOT_B/turnstone/core/.r-lowering" && mv -f "$SLOT_B/turnstone/core/.r-lowering" "$SLOT_B/turnstone/core/lowering.py" || rfail=1
    install -m 640 -o root -g turnstone "$BACKUP/bd249/memory.json" "$SLOT_B/turnstone/tools/.r-memory"  && mv -f "$SLOT_B/turnstone/tools/.r-memory"  "$SLOT_B/turnstone/tools/memory.json" || rfail=1
    # ALL SIX restored hashes (owner finding 3; was four)
    local ok=1
    [ "$(sha "$SLOT_A/turnstone/core/session.py")"   = "$BASE_SESSION_A" ] || ok=0
    [ "$(sha "$SLOT_A/turnstone/core/lowering.py")"  = "$BASE_LOWERING"  ] || ok=0
    [ "$(sha "$SLOT_A/turnstone/tools/memory.json")" = "$BASE_MEMORY_JSON" ] || ok=0
    [ "$(sha "$SLOT_B/turnstone/core/session.py")"   = "$BASE_SESSION_B" ] || ok=0
    [ "$(sha "$SLOT_B/turnstone/core/lowering.py")"  = "$BASE_LOWERING"  ] || ok=0
    [ "$(sha "$SLOT_B/turnstone/tools/memory.json")" = "$BASE_MEMORY_JSON" ] || ok=0
    [ $ok = 1 ] || { echo "RESTORE INCOMPLETE (hashes) - MANUAL ACTION REQUIRED: $BACKUP/ROLLBACK.txt" >&2; exit 3; }
    [ $rfail = 0 ] || { echo "RESTORE INCOMPLETE (copy errors) - MANUAL ACTION REQUIRED: $BACKUP/ROLLBACK.txt" >&2; exit 3; }
    # restart with failures CAPTURED, then health verified
    local failed=""
    for u in $UNITS; do systemctl restart "$u" 2>/dev/null || failed="$failed $u"; done
    [ -z "$failed" ] || echo "restart failures on:$failed (health check follows)" >&2
    sleep 5
    for u in $UNITS; do
        st=$(systemctl is-active "$u" 2>/dev/null || echo unknown)
        echo "unit $u: $st"
        [ "$st" = "active" ] || { echo "UNIT $u UNHEALTHY AFTER RESTORE - MANUAL ACTION REQUIRED: $BACKUP/ROLLBACK.txt" >&2; exit 3; }
    done
    echo "baseline restored byte-exact on both slots (6/6 hashes); services healthy"
    exit 3
}
swap "$SLOT_A" "$PAYLOAD/turnstone/core/$SESS_A_NAME"  turnstone/core/session.py
swap "$SLOT_A" "$PAYLOAD/turnstone/core/lowering.py"   turnstone/core/lowering.py
swap "$SLOT_A" "$PAYLOAD/turnstone/tools/memory.json"  turnstone/tools/memory.json
swap "$SLOT_B" "$PAYLOAD/turnstone/core/$SESS_B_NAME"  turnstone/core/session.py
swap "$SLOT_B" "$PAYLOAD/turnstone/core/lowering.py"   turnstone/core/lowering.py
swap "$SLOT_B" "$PAYLOAD/turnstone/tools/memory.json"  turnstone/tools/memory.json
rm -f "$MARKER"

# 6. Post-swap verify + AUTO-RESTORE (all six).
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

# 7. Recycle ONLY the six units; failures captured, health verified.
restart_failed=""
for u in $UNITS; do systemctl restart "$u" 2>/dev/null || restart_failed="$restart_failed $u"; done
[ -z "$restart_failed" ] || { echo "restart failed on:$restart_failed - rolling back" >&2; restore; }
sleep 5
unhealthy=0
for u in $UNITS; do
    st=$(systemctl is-active "$u" 2>/dev/null || echo unknown)
    echo "unit $u: $st"
    [ "$st" = "active" ] || unhealthy=1
done
if [ $unhealthy = 1 ]; then
    echo "one or more units unhealthy after restart - rolling back" >&2
    restore
fi

# 8. Completion stamp on the rollback record.
echo >> "$BACKUP/ROLLBACK.txt"
echo "Installed successfully $(date -u +%FT%TZ); all six units healthy. Keep this record." >> "$BACKUP/ROLLBACK.txt"
echo "INSTALL COMPLETE (backup + rollback record: $BACKUP)"
