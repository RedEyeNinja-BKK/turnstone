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

echo "== resolver body, exercised against synthetic trees =="
# The resolver reads a search root that defaults to the host's own checkouts.
# Point it at a fixture root so this test cannot pass because of host state,
# and so it exercises the real function body rather than grepping for it.
RES="$WORK/roots"
mkdir -p "$RES/a/ci/tools" "$RES/b/ci/tools" "$RES/c/ci/tools"

# The wrapper dispatches on its arguments at top level, so the resolver is
# extracted into its own shell rather than sourced from the wrapper itself.
python3 - "$TOOLS/sy-build" "$WORK" <<'PYX'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
start = src.index("CONTROLLER_FIX_MARKER=")
end = src.index("\n# --- commands")
pathlib.Path(sys.argv[2], "resolver.sh").write_text(
    "log(){ printf '%s\\n' \"$*\"; }\n" + src[start:end])
PYX

run_resolver() {  # run_resolver <root> -> prints resolver output
  TURNSTONE_CONTROLLER_ROOTS="$1" bash -c \
    "source '$WORK/resolver.sh'; resolve_centralized_controller" 2>&1
}

out=$(run_resolver "$RES/a")
if [ -z "$out" ]; then ok "empty root resolves to nothing (caller prints not-present guidance)"; else bad "empty root resolved to '$out'"; fi

# B: the superseded controller — carries REVIEWED_SYMLINK_EXCLUSIONS, not the
# contract version. The old marker would have selected it; the versioned one
# must not.
printf 'REVIEWED_SYMLINK_EXCLUSIONS = frozenset({".claude/skills"})\n' \
  > "$RES/b/ci/tools/direct_build_controller.py"
out=$(run_resolver "$RES/b")
case "$out" in
  UNFIXED:*b*) ok "superseded controller reported UNFIXED, not offered as a route" ;;
  *) bad "superseded controller was offered: $out" ;;
esac

# C: the declared contract version is present -> selected.
printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' \
  > "$RES/c/ci/tools/direct_build_controller.py"
out=$(run_resolver "$RES/c")
case "$out" in
  "$RES/c/ci/tools/direct_build_controller.py") ok "controller declaring the contract version is selected" ;;
  *) bad "contract-version controller not selected: $out" ;;
esac

# The refusal, for the failure shapes, must name the contract marker and must
# not offer the unfixed path as usable.
refusal_for() { TURNSTONE_CONTROLLER_ROOTS="$1" bash -c \
  "source '$WORK/resolver.sh'; centralized_refusal" 2>&1; }
out=$(refusal_for "$RES/b" || true)
if printf '%s' "$out" | grep -q 'cannot satisfy'; then ok "refusal explains the controller cannot satisfy the contract"; else bad "refusal does not explain the contract failure"; fi
if printf '%s' "$out" | grep -q 'shared-selection-v2'; then ok "refusal names the required contract version"; else bad "refusal does not name the required contract version"; fi
if printf '%s' "$out" | grep -qE 'use /.*direct_build_controller\.py with an owner-authorized run'; then
  bad "refusal offers the unfixed controller as a usable route"
else
  ok "refusal does not offer the unfixed controller as a route"
fi

# Selection must not depend on directory creation order. `find` emits entries in
# creation order, so a fixture created in descending order can only resolve to
# the sorted-first candidate if the sort is present.
D="$RES/order"
mkdir -p "$D/z/ci/tools"
printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' > "$D/z/ci/tools/direct_build_controller.py"
mkdir -p "$D/a/ci/tools"
printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' > "$D/a/ci/tools/direct_build_controller.py"
out=$(run_resolver "$D")
case "$out" in
  "$D/a/ci/tools/direct_build_controller.py") ok "selection is sorted, not directory creation order" ;;
  *) bad "selection followed creation order instead of sorting: $out" ;;
esac

echo "== R7: no old-SSD default in the build path =="
if grep -q '^BUILD_MNT=\${TURNSTONE_BUILD_MNT:-/mnt/turnstone-build-ssd}' "$TOOLS/sy-build"; then
  bad "BUILD_MNT still defaults to the old build SSD"
else
  ok "BUILD_MNT does not default to the old build SSD"
fi
if grep -q '^BUILD_MNT=\${TURNSTONE_BUILD_MNT:-}' "$TOOLS/sy-build"; then
  ok "BUILD_MNT default is empty, so an unset mount cannot silently target the old disk"
else
  bad "BUILD_MNT default is not the empty form"
fi

# An empty default must not merely move the guess: with no mount, the derived
# target directory has to stay empty rather than become a root-level path that
# cleanup_dev would act under. Assert the derived value, not the source text.
nosd=$(mktemp -d "${TMPDIR:-/var/tmp}/nosd-XXXXXX")
env -u SY_BUILD_TARGET -u TURNSTONE_BUILD_MNT \
    SY_BUILD_MIN_FREE_GIB=0 SY_BUILD_LOCK="$nosd/l" SY_BUILD_STATE="$nosd/s" \
    SY_BUILD_LOG="$nosd/log" TURNSTONE_BUILD_ENV="$WORK/bin/build-env-ok.sh" \
    "$TOOLS/sy-build" status > "$nosd/out" 2>&1
derived=$(sed -n 's/^  target dir      : \(.*\) (visibility only)$/\1/p' "$nosd/out")
case "$derived" in
  /targets/*|/*targets*)
    bad "unset BUILD_MNT derived a root-level target dir: $derived" ;;
  "")
    ok "unset BUILD_MNT derives no target dir" ;;
  *)
    ok "unset BUILD_MNT does not derive a root-level target dir ($derived)" ;;
esac
rm -rf -- "$nosd"

# The real hazard is cleanup_dev, not the reported path. With an empty
# TARGET_DIR, "$TARGET_DIR/debug" is `/debug`; a guard that only checks whether
# that directory exists would leave the delete armed for the day it appears.
# Exercise the function itself and require an explicit refusal.
python3 - "$TOOLS/sy-build" "$WORK" <<'PYX'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
start = src.index("cleanup_dev()")
end = src.index("\ncmd_campaign()")
body = "log(){ printf '%s\\n' \"$*\"; }\nLOCK_OWNED=1\n" + src[start:end]
pathlib.Path(sys.argv[2], "cleanup.sh").write_text(body)
PYX
for td in "" "relative/path"; do
  out=$(TARGET_DIR="$td" bash -c "source '$WORK/cleanup.sh'; cleanup_dev test" 2>&1)
  if printf '%s' "$out" | grep -q 'cleanup REFUSED'; then
    ok "cleanup refuses an unsafe target dir (${td:-<empty>})"
  else
    bad "cleanup did not refuse target dir '${td}': $out"
  fi
done
out=$(TARGET_DIR="$WORK/abs-target" bash -c \
  "source '$WORK/cleanup.sh'; cleanup_dev test" 2>&1)
if printf '%s' "$out" | grep -q 'cleanup REFUSED'; then
  bad "cleanup refused a safe absolute target dir"
else
  ok "cleanup proceeds for a safe absolute target dir"
fi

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
