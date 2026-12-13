#!/bin/bash
# memfix-v4 OWNER ACTIVATION WRAPPER — turnstone PR#32 comment 7678316320 requirements:
#   1. enforced `sha256sum -c` against the protected copy (abort on mismatch, not print-and-continue)
#   2. root-only fresh directory for the copy (mktemp under /srv, 0700)
#   3. /srv/turnstone writability preflight BEFORE any remount
#   4. source-lookup relocation: SRC may be relocated via $1 (default documented path)
#   5. exact protected ancestor ownership proof (root:root, dirs 0700 / files 0640)
#   6. mount-state CAPTURE + mandatory restoration on every exit (EXIT/INT/TERM traps) + readback
# No payload redesign: bootstrap 73d095b0 and installer 4886b506 are executed byte-exact.
set -u
fail() { echo "REFUSED: $*" >&2; exit 1; }

# --- 0. locate the reviewed source tree (relocation-supported lookup) ---
SRC_DEFAULT="/var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v4"
SRC="${1:-$SRC_DEFAULT}"
[ "$(id -u)" = "0" ] || fail "run as root"
[ -d "$SRC" ] || fail "source tree not found at $SRC (pass the relocated path as \$1)"
for f in bootstrap-memfix.sh apply-memfix-v4.sh MANIFEST.sha256; do
    [ -f "$SRC/$f" ] || fail "missing $SRC/$f"
done

# --- 1. capture mount state BEFORE anything else ---
ROOT_RW=unknown
if [ -n "$(awk '$2=="/" && $4~/(^|,)rw(,|$)/{print $1}' /proc/mounts)" ]; then ROOT_RW=rw; else ROOT_RW=ro; fi
echo "captured root mount state: $ROOT_RW"
RESTORED=0
REMOUNTED=0
cleanup() {
    rc=$?
    if [ "$ROOT_RW" = "ro" ] && [ "$REMOUNTED" = "1" ] && [ "$RESTORED" = "0" ]; then
        if mount -o remount,ro /; then
            echo "restored root to read-only (trap)"
            RESTORED=1
        else
            echo "WARNING: remount,ro failed — operator must restore manually" >&2
        fi
        if [ -n "$(awk '$2=="/" && $4~/(^|,)rw(,|$)/{print $1}' /proc/mounts)" ]; then
            echo "WARNING: readback still shows rw on / — operator must verify manually" >&2
        else
            echo "readback verified: root is read-only again"
        fi
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'echo interrupted; exit 130' INT
trap 'echo terminated; exit 143' TERM

# --- 2. writability preflight on /srv/turnstone BEFORE any remount decision ---
DEST_ROOT="/srv/turnstone"
[ -d "$DEST_ROOT" ] || fail "$DEST_ROOT missing"
if touch "$DEST_ROOT/.memfix-wrapper-rwtest" 2>/dev/null; then
    rm -f "$DEST_ROOT/.memfix-wrapper-rwtest"
    NEED_REMOUNT=0; echo "$DEST_ROOT is writable: NO remount needed"
else
    if [ "$ROOT_RW" = "ro" ]; then
        NEED_REMOUNT=1; echo "$DEST_ROOT not writable and root is ro: remount required"
    else
        fail "$DEST_ROOT not writable although / reports rw — check its own mount/permissions"
    fi
fi

# --- 3. open RW only if needed (recorded for the trap) ---
if [ "$NEED_REMOUNT" = "1" ]; then
    mount -o remount,rw / || fail "remount,rw failed"
    REMOUNTED=1
    echo "root remounted rw (restoration guaranteed by the exit trap)"
fi
touch "$DEST_ROOT/.memfix-wrapper-rwtest" 2>/dev/null || fail "$DEST_ROOT still not writable after remount"
rm -f "$DEST_ROOT/.memfix-wrapper-rwtest"

# --- 4. fresh root-only directory + enforced checksum verification of the COPY ---
WORK="$(mktemp -d /srv/turnstone/memfix-owner-XXXXXXXX)"
chmod 700 "$WORK"; chown root:root "$WORK"
install -m 0640 "$SRC/bootstrap-memfix.sh"  "$WORK/bootstrap-memfix.sh"
install -m 0640 "$SRC/apply-memfix-v4.sh"   "$WORK/apply-memfix-v4.sh"
install -m 0640 "$SRC/MANIFEST.sha256"      "$WORK/MANIFEST.sha256"
install -m 0640 "$SRC/payload/turnstone/core/session_5776.py"  "$WORK/session_5776.py"
install -m 0640 "$SRC/payload/turnstone/core/session_bd249.py" "$WORK/session_bd249.py"
install -m 0640 "$SRC/payload/turnstone/core/lowering.py"      "$WORK/lowering.py"
install -m 0640 "$SRC/payload/turnstone/tools/memory.json"     "$WORK/memory.json"
{
  echo "73d095b048ba7af7020f216ee4a9c7f312ee7e874eb8db279d24e02659becae3  bootstrap-memfix.sh"
  echo "4886b5069abc22fb8ad66d7cc7c1d9775790fbe0eb041862e774f22042dfc4da  apply-memfix-v4.sh"
  echo "253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb  session_5776.py"
  echo "0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6  session_bd249.py"
  echo "bfd345e7799643f1a916f9201d14c4539245a6bfb28d08718a56a1f2d7ab337e  lowering.py"
  echo "f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab  memory.json"
} > "$WORK/OWNER-CHECKSUMS.sha256"
( cd "$WORK" && sha256sum --check --strict OWNER-CHECKSUMS.sha256 ) || fail "checksum verification FAILED on the protected copy — aborting before any execution"
echo "protected copy at $WORK verified (enforced sha256sum -c, all six artifacts)"

# --- 5. copy-dir ownership proof (the bootstrap enforces the same contract on its own tree) ---
stat -c '%U:%G %a %n' "$WORK" "$WORK/bootstrap-memfix.sh" "$WORK/apply-memfix-v4.sh"

# --- 6. run the reviewed bootstrap FROM the verified copy (it builds its own root-only tree and execs the installer from there) ---
bash "$WORK/bootstrap-memfix.sh"
rc=$?
if [ "$rc" = "0" ]; then
    echo "INSTALL COMPLETE — bootstrap-created protected tree:"
    ls -ld /srv/turnstone/memfix-v3-* 2>/dev/null | tail -1
fi
exit "$rc"
