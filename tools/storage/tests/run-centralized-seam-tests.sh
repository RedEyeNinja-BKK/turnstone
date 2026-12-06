#!/usr/bin/env bash
# Verify that legacy local heavy-build defaults fail closed and point at the
# existing guarded centralized controller. No Rust toolchain and no real build.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
PASS=0
FAIL=0
ok()   { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; }
check_rc() { local name=$1 got=$2 want=$3; [ "$got" = "$want" ] && ok "$name" || bad "$name (got $rc, want $want)"; }

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/centralized-seam-XXXXXX")
cleanup() { [ -d "$WORK" ] && find "$WORK" -depth -delete 2>/dev/null || true; }
trap cleanup EXIT

mkdir -p "$WORK/bin" "$WORK/target"
cat > "$WORK/bin/cargo" <<'MOCK'
#!/bin/sh
touch "$WORK/cargo-was-called"
exit 0
MOCK
chmod 0755 "$WORK/bin/cargo"
cat > "$WORK/bin/build-env-ok.sh" <<'MOCK'
#!/bin/sh
[ "${1:-}" = "--check" ] || exit 2
exit 0
MOCK
chmod 0755 "$WORK/bin/build-env-ok.sh"

export PATH="$WORK/bin:$PATH"
export SY_BUILD_TARGET="$WORK/target"
export SY_BUILD_MIN_FREE_GIB=0
export SY_BUILD_LOCK="$WORK/.lock"
export SY_BUILD_STATE="$WORK/state"
export SY_BUILD_LOG="$WORK/log"
export TURNSTONE_BUILD_ENV="$WORK/bin/build-env-ok.sh"

echo "== sy-build legacy campaign refusal =="
"$TOOLS/sy-build" campaign "centralized-seam-test" -- cargo build > "$WORK/campaign.out" 2>&1
rc=$?
check_rc "campaign refuses with exit 64" "$rc" 64
if [ ! -e "$WORK/cargo-was-called" ]; then ok "refused campaign did not invoke cargo"; else bad "refused campaign invoked cargo"; fi
if grep -q 'direct_build_controller.py' "$WORK/campaign.out"; then ok "refusal names the existing controller seam"; else bad "refusal does not name the controller seam"; fi
if grep -q '/mnt/turnstone-build-ssd' "$WORK/campaign.out"; then bad "refusal still recommends the old SSD"; else ok "refusal does not recommend the old SSD"; fi

echo "== sy-build non-heavy verbs =="
SY_BUILD_TARGET="$WORK/target" "$TOOLS/sy-build" status > "$WORK/status.out" 2>&1
check_rc "status still works" "$?" 0
if grep -qi 'retired\|centralized' "$WORK/status.out"; then ok "status states centralized posture"; else bad "status does not state centralized posture"; fi
if grep -q 'a new campaign may start' "$WORK/status.out"; then bad "status still invites a local campaign"; else ok "status does not invite a local campaign"; fi

echo "== build-env execution refusal (installed artifact) =="
BUILD_ENV=${TURNSTONE_BUILD_ENV_INSTALLED:-/var/lib/turnstone/build-disk/build-env.sh}
if [ -f "$BUILD_ENV" ]; then
  "$BUILD_ENV" -- /bin/true > "$WORK/build-env.out" 2>&1
  rc=$?
  check_rc "build-env execution refuses with exit 64" "$rc" 64
  if grep -q 'direct_build_controller.py' "$WORK/build-env.out"; then ok "build-env refusal names the controller seam"; else bad "build-env refusal does not name the controller seam"; fi
else
  bad "installed build-env.sh fixture is present at $BUILD_ENV"
fi

printf 'RESULT pass=%d fail=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
