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

echo "== resolver never recommends a controller that fails the archive contract =="
# The resolver used to take the first `find` hit, which measured a feature-branch
# copy whose archive comparators refuse every correctly built archive. Naming
# that path sends an operator into the defect the wrapper exists to route around.
if grep -qF 'CONTROLLER_FIX_MARKER='"'"'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"'"'"'' "$TOOLS/sy-build"; then
  ok "resolver pins the controller's own contract version"
else
  bad "resolver does not pin the controller's contract version"
fi
# The earlier marker was a symbol name the superseded controller already
# carried, so it could not tell a fixed controller from a broken one. Pin the
# property the old bytes cannot have: the versioned contract string.
if grep -qF '"shared-selection-v2"' "$TOOLS/sy-build"; then
  ok "resolver marker is versioned, not a bare symbol name"
else
  bad "resolver marker is not versioned"
fi
if grep -q 'LC_ALL=C sort' "$TOOLS/sy-build"; then
  ok "candidate enumeration is sorted, not directory order"
else
  bad "candidate enumeration is not deterministic"
fi
WORK_UNFIXED="$WORK/unfixed"
mkdir -p "$WORK_UNFIXED"
# A controller without the marker, in a tree the resolver is pointed at.
mkdir -p "$WORK_UNFIXED/gh/repo/ci/tools"
printf '# no marker here\n' > "$WORK_UNFIXED/gh/repo/ci/tools/direct_build_controller.py"
# Exercise the real function body, not the live /var/lib/turnstone/github tree.
python3 - "$TOOLS/sy-build" "$WORK_UNFIXED/gh" <<'PY'
import pathlib, sys, re
src = pathlib.Path(sys.argv[1]).read_text()
root = sys.argv[2]
start = src.index("CONTROLLER_FIX_MARKER=")
end = src.index("centralized_refusal()")
body = src[start:end] + src[end:src.index("\n# --- commands")]
body = body.replace("/var/lib/turnstone/github", root)
pathlib.Path(sys.argv[2], "probe.sh").write_text("log(){ printf '%s\\n' \"$*\"; }\n" + body)
PY
out=$(bash -c "source '$WORK_UNFIXED/gh/probe.sh'; resolve_centralized_controller" 2>&1)
case "$out" in
  UNFIXED:*) ok "marker-less controller reported as UNFIXED, not offered" ;;
  "") bad "marker-less controller resolved to empty instead of UNFIXED" ;;
  *) bad "marker-less controller was offered as a route: $out" ;;
esac
out=$(bash -c "source '$WORK_UNFIXED/gh/probe.sh'; centralized_refusal" 2>&1)
if printf '%s' "$out" | grep -q 'cannot satisfy'; then ok "refusal states the contract it cannot satisfy"; else bad "refusal does not state the unmet contract"; fi

# The defect the versioned marker exists to prevent: a controller that carries
# the OLD symbol but not the fix. It must be skipped in favour of a fixed one,
# and refused if it is the only candidate. Without this case the marker could
# regress to a symbol name and the suite would still pass.
WORK_MIXED="$WORK/mixed"
mkdir -p "$WORK_MIXED/gh/a-old/ci/tools" "$WORK_MIXED/gh/b-new/ci/tools"
# 'a-old' sorts first and is exactly the shape of the superseded controller:
# the old marker symbol, present and prominent, with none of the fix.
printf 'REVIEWED_SYMLINK_EXCLUSIONS = frozenset({".claude/skills"})\n' \
  > "$WORK_MIXED/gh/a-old/ci/tools/direct_build_controller.py"
printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' \
  > "$WORK_MIXED/gh/b-new/ci/tools/direct_build_controller.py"
python3 - "$TOOLS/sy-build" "$WORK_MIXED/gh" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
start = src.index("CONTROLLER_FIX_MARKER=")
end = src.index("centralized_refusal()")
body = src[start:end] + src[end:src.index("\n# --- commands")]
body = body.replace("/var/lib/turnstone/github", sys.argv[2])
out = pathlib.Path(sys.argv[2], "probe.sh")
out.write_text("log(){ printf '%s\\n' \"$*\"; }\n" + body)
PY
out=$(bash -c "source '$WORK_MIXED/gh/probe.sh'; resolve_centralized_controller" 2>&1)
case "$out" in
  *b-new*) ok "resolver skips an old-marker controller and selects the fixed one" ;;
  *a-old*) bad "resolver offered the old-marker controller: $out" ;;
  *) bad "resolver did not select the fixed controller: $out" ;;
esac
# And with only the old-marker controller present, it must not be offered.
rm -rf "$WORK_MIXED/gh/b-new"
out=$(bash -c "source '$WORK_MIXED/gh/probe.sh'; resolve_centralized_controller" 2>&1)
case "$out" in
  UNFIXED:*) ok "old-marker-only controller reported as UNFIXED, not offered" ;;
  "") bad "old-marker-only tree resolved to empty instead of UNFIXED" ;;
  *) bad "old-marker controller was offered as a route: $out" ;;
esac
# The refusal message must name the contract the operator has to satisfy. It is
# read from the refusal path, not from the resolver's output above.
out=$(bash -c "source '$WORK_MIXED/gh/probe.sh'; centralized_refusal" 2>&1)
if printf '%s' "$out" | grep -q 'shared-selection-v2'; then ok "refusal names the contract an operator must look for"; else bad "refusal does not name the contract"; fi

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
