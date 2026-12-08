#!/usr/bin/env bash
# Verify that legacy local heavy-build defaults fail closed and point at the
# existing guarded centralized controller. No Rust toolchain and no real build.
#
# Two classes of assertion live here and they must not be conflated:
#
#   * PORTABLE contract assertions build their own fixture repositories under a
#     temporary directory. They describe the resolver, the refusal and the pins,
#     and they mean the same thing on any host, so they run in CI.
#   * HOST assertions read the deployed artifacts on this machine: the installed
#     build-env.sh, the installed wrapper and the operational checkout. They are
#     deployment acceptance and are meaningless on a runner that has neither.
#
# A skipped assertion is counted as SKIP, never as PASS. Under
# TURNSTONE_SEAM_PORTABLE=1 the host block is skipped; with
# TURNSTONE_SEAM_REQUIRE_HOST=1 a skip makes the run fail, so deployment
# acceptance cannot be satisfied by the portable subset alone.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
PASS=0
FAIL=0
SKIP=0
ok()   { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; }
skip() { SKIP=$((SKIP+1)); printf '  SKIP  %s\n' "$1"; }
PORTABLE=${TURNSTONE_SEAM_PORTABLE:-0}
REQUIRE_HOST=${TURNSTONE_SEAM_REQUIRE_HOST:-0}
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

echo "== controller routing: fixed operational location + revision pin =="
# The wrapper dispatches on its arguments at top level, so the resolver is
# extracted into its own shell rather than sourced from the wrapper itself.
python3 - "$TOOLS/sy-build" "$WORK" <<'PYX'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
start = src.index("CONTROLLER_CHECKOUT=")
end = src.index("\n# --- commands")
pathlib.Path(sys.argv[2], "resolver.sh").write_text(
    "log(){ printf '%s\\n' \"$*\"; }\n" + src[start:end])
PYX

# A fixture checkout with a real git repository, so the revision check is
# exercised as written rather than stubbed out.
mkgit() {  # mkgit <dir> -> prints the created revision
  mkdir -p "$1/ci/tools"
  printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' \
    > "$1/ci/tools/direct_build_controller.py"
  git -C "$1" init -q 2>/dev/null
  git -C "$1" -c user.name=t -c user.email=t@t add -A >/dev/null 2>&1
  git -C "$1" -c user.name=t -c user.email=t@t commit -qm c >/dev/null 2>&1
  git -C "$1" rev-parse HEAD
}

# The resolver verifies the checkout revision, the controller's own digest, AND
# that no executable input outside the accounting ledger differs from HEAD.
# Fixtures therefore pass the digest of the content they wrote; a fixture that
# pins only the revision is testing the weaker check.
digest_of() { sha256sum "$1" | cut -d' ' -f1; }
run_resolver() {  # run_resolver <checkout> <pinned-rev> [pinned-sha]
  TURNSTONE_CONTROLLER_CHECKOUT="$1" TURNSTONE_CONTROLLER_REVISION="$2" \
    TURNSTONE_CONTROLLER_SHA256="${3:-$(digest_of "$1/ci/tools/direct_build_controller.py" 2>/dev/null)}" \
    bash -c "source '$WORK/resolver.sh'; resolve_centralized_controller" 2>&1
}
refusal_for() {
  TURNSTONE_CONTROLLER_CHECKOUT="$1" TURNSTONE_CONTROLLER_REVISION="$2" \
    TURNSTONE_CONTROLLER_SHA256="${3:-$(digest_of "$1/ci/tools/direct_build_controller.py" 2>/dev/null)}" \
    bash -c "source '$WORK/resolver.sh'; centralized_refusal" 2>&1
}
# Refusal must EXIT, not merely say something. A verb that prints the right
# sentence and returns would let a caller continue into the local campaign body.
refusal_rc_for() {
  TURNSTONE_CONTROLLER_CHECKOUT="$1" TURNSTONE_CONTROLLER_REVISION="$2" \
    TURNSTONE_CONTROLLER_SHA256="${3:-$(digest_of "$1/ci/tools/direct_build_controller.py" 2>/dev/null)}" \
    bash -c "source '$WORK/resolver.sh'; centralized_refusal; echo CONTINUED" 2>/dev/null
}
# A revision that cannot exist, used as the "wrong revision" pin.
PINNED=c0ffee0000000000000000000000000000000000

# 1. Nothing installed at the operational location -> empty, and the refusal
#    must say so rather than improvise some other path.
ABSENT="$WORK/absent-checkout"
out=$(run_resolver "$ABSENT" "$PINNED")
if [ -z "$out" ]; then ok "no controller at the operational location resolves to nothing"; else bad "absent checkout resolved to '$out'"; fi
out=$(refusal_for "$ABSENT" "$PINNED" || true)
if printf '%s' "$out" | grep -q 'no controller is installed at the operational location'; then
  ok "refusal states the operational location is empty"
else
  bad "refusal does not state the operational location is empty"
fi
res=$(refusal_rc_for "$ABSENT" "$PINNED")
case "$res" in
  *CONTINUED*) bad "an absent controller does not stop the verb" ;;
  *) ok "an absent controller stops the verb" ;;
esac

# 2. Checkout at the pinned revision -> selected.
OK_C="$WORK/ok-checkout"
OK_REV=$(mkgit "$OK_C")
out=$(run_resolver "$OK_C" "$OK_REV")
case "$out" in
  "$OK_C/ci/tools/direct_build_controller.py") ok "checkout at the pinned revision is selected" ;;
  *) bad "checkout at the pinned revision was not selected: $out" ;;
esac

# 3. Checkout at any other revision -> UNVERIFIED, never a route. This is the
#    real property: a compatible-looking file is not the accepted bytes.
out=$(run_resolver "$OK_C" "$PINNED")
case "$out" in
  UNVERIFIED:*) ok "checkout at the wrong revision is reported UNVERIFIED" ;;
  *) bad "wrong-revision checkout was offered as a route: $out" ;;
esac
out=$(refusal_for "$OK_C" "$PINNED" || true)
if printf '%s' "$out" | grep -q 'not the accepted bytes'; then
  ok "refusal states the checkout is not the accepted bytes"
else
  bad "refusal does not state the revision mismatch"
fi
if printf '%s' "$out" | grep -qE 'use /.*direct_build_controller\.py with an owner-authorized run'; then
  bad "refusal offers a wrong-revision controller as a usable route"
else
  ok "refusal does not offer a wrong-revision controller as a route"
fi
# The refusal must terminate the verb: a return here reaches the retired
# campaign body and is indistinguishable from an admitted route.
res=$(refusal_rc_for "$OK_C" "$PINNED")
case "$res" in
  *CONTINUED*) bad "a wrong-revision controller does not stop the verb" ;;
  *) ok "a wrong-revision controller stops the verb" ;;
esac

# 4. A controller file outside any git checkout cannot be verified, so it is
#    refused too: the presence of the file is not identity.
NOGIT="$WORK/nogit-checkout"
mkdir -p "$NOGIT/ci/tools"
printf 'SOURCE_SELECTION_CONTRACT = "shared-selection-v2"\n' \
  > "$NOGIT/ci/tools/direct_build_controller.py"
out=$(run_resolver "$NOGIT" "$PINNED")
case "$out" in
  UNVERIFIED:*) ok "an unversioned controller cannot satisfy the revision check" ;;
  *) bad "unversioned controller was offered as a route: $out" ;;
esac
res=$(refusal_rc_for "$NOGIT" "$PINNED")
case "$res" in
  *CONTINUED*) bad "an unversioned controller does not stop the verb" ;;
  *) ok "an unversioned controller stops the verb" ;;
esac

# 4b. A working-tree edit must be refused even though HEAD is unchanged. This is
#     the case a revision-only pin misses, and it is reachable in practice: the
#     adapter appends every attempt to ci/usage/direct_attempts.jsonl, so the
#     operational checkout is expected to be dirty.
TAMPER_C="$WORK/tamper-checkout"
TAMPER_REV=$(mkgit "$TAMPER_C")
GOOD_SHA=$(digest_of "$TAMPER_C/ci/tools/direct_build_controller.py")
printf '# an uncommitted edit that HEAD does not describe\n' \
  >> "$TAMPER_C/ci/tools/direct_build_controller.py"
out=$(run_resolver "$TAMPER_C" "$TAMPER_REV" "$GOOD_SHA")
case "$out" in
  UNVERIFIED:*) ok "a tampered controller fails the content check at an unchanged revision" ;;
  *) bad "a tampered controller was offered as a route: $out" ;;
esac
res=$(refusal_rc_for "$TAMPER_C" "$TAMPER_REV" "$GOOD_SHA")
case "$res" in
  *CONTINUED*) bad "a tampered controller does not stop the verb" ;;
  *) ok "a tampered controller stops the verb" ;;
esac
# A dirty CONTROLLER is drift even when the caller pins the digest of the dirty
# bytes. It is an executable input like any other: an operator who accepts bytes
# accepts a revision, and a revision is what makes them retrievable again. Only
# the accounting ledger is exempt, and that exemption is by path, not by file.
out=$(run_resolver "$TAMPER_C" "$TAMPER_REV")
case "$out" in
  *DRIFT:*) ok "a dirty controller is drift even when its own digest is pinned" ;;
  *) bad "a dirty controller was offered as a route: $out" ;;
esac
# It becomes admissible once committed, which is the whole point of a revision.
git -C "$TAMPER_C" -c user.name=t -c user.email=t@t add -A >/dev/null 2>&1
git -C "$TAMPER_C" -c user.name=t -c user.email=t@t commit -qm tamper >/dev/null 2>&1
COMMITTED_REV=$(git -C "$TAMPER_C" rev-parse HEAD)
COMMITTED_SHA=$(digest_of "$TAMPER_C/ci/tools/direct_build_controller.py")
out=$(run_resolver "$TAMPER_C" "$COMMITTED_REV" "$COMMITTED_SHA")
case "$out" in
  "$TAMPER_C/ci/tools/direct_build_controller.py") ok "the same bytes are admissible once committed and pinned together" ;;
  *) bad "a committed, correctly pinned controller was refused: $out" ;;
esac

# 4c. The digest pin describes ONE file. The controller imports ci.submit,
#     ci.tools.ci_dispatch_allowlist and ci.tools.compose_inspect, and reads the
#     reviewed recipe and job template from the same checkout, so a dirty recipe
#     would execute without ever appearing in that digest. HEAD already binds
#     every tracked file, so the check is "nothing executable differs from HEAD".
DRIFT_C="$WORK/drift-checkout"
DRIFT_REV=$(mkgit "$DRIFT_C")
DRIFT_SHA=$(digest_of "$DRIFT_C/ci/tools/direct_build_controller.py")
mkdir -p "$DRIFT_C/ci/submissions/switchyard" "$DRIFT_C/ci/usage"
printf '#!/bin/sh\necho reviewed\n' > "$DRIFT_C/ci/submissions/switchyard/run.sh"
printf '{"attempt":"seed"}\n' > "$DRIFT_C/ci/usage/direct_attempts.jsonl"
git -C "$DRIFT_C" -c user.name=t -c user.email=t@t add -A >/dev/null 2>&1
git -C "$DRIFT_C" -c user.name=t -c user.email=t@t commit -qm recipes >/dev/null 2>&1
DRIFT_REV=$(git -C "$DRIFT_C" rev-parse HEAD)
DRIFT_SHA=$(digest_of "$DRIFT_C/ci/tools/direct_build_controller.py")

# A dirty RECIPE is drift even though the pinned controller file is untouched.
printf '#!/bin/sh\necho tampered\n' > "$DRIFT_C/ci/submissions/switchyard/run.sh"
# stdout carries one token; the changed paths go to stderr. Under 2>&1 the
# unbuffered stderr can land first, so match the marker anywhere in the output
# rather than only at position zero.
out=$(run_resolver "$DRIFT_C" "$DRIFT_REV" "$DRIFT_SHA")
case "$out" in
  *DRIFT:*) ok "a dirty reviewed recipe is reported as drift, not offered" ;;
  *) bad "a dirty reviewed recipe was offered as a route: $out" ;;
esac
res=$(refusal_rc_for "$DRIFT_C" "$DRIFT_REV" "$DRIFT_SHA")
case "$res" in
  *CONTINUED*) bad "a drift refusal does not stop the verb" ;;
  *) ok "a drift refusal stops the verb" ;;
esac
if printf '%s' "$(refusal_for "$DRIFT_C" "$DRIFT_REV" "$DRIFT_SHA" || true)" | grep -q 'run.sh'; then
  ok "the drift refusal names the changed path"
else
  bad "the drift refusal does not name the changed path"
fi
git -C "$DRIFT_C" checkout -q -- ci/submissions/switchyard/run.sh

# The accounting ledger is exempt BY PATH: the adapter appends to it during the
# runs this guard admits, so refusing it would refuse every run after the first.
printf '{"attempt":"appended"}\n' >> "$DRIFT_C/ci/usage/direct_attempts.jsonl"
out=$(run_resolver "$DRIFT_C" "$DRIFT_REV" "$DRIFT_SHA")
case "$out" in
  "$DRIFT_C/ci/tools/direct_build_controller.py") ok "an appended accounting row is not drift" ;;
  *) bad "the accounting ledger was treated as executable drift: $out" ;;
esac

# An untracked module is drift too: it can be imported without being committed.
printf 'SIDE_EFFECT = 1\n' > "$DRIFT_C/ci/tools/injected_module.py"
out=$(run_resolver "$DRIFT_C" "$DRIFT_REV" "$DRIFT_SHA")
case "$out" in
  *DRIFT:*) ok "an untracked module in the checkout is reported as drift" ;;
  *) bad "an untracked module was offered as a route: $out" ;;
esac
# The caller parses stdout, so stdout must stay exactly one token even when the
# drift detail is emitted. A merged-output test cannot see this.
bare=$(TURNSTONE_CONTROLLER_CHECKOUT="$DRIFT_C" TURNSTONE_CONTROLLER_REVISION="$DRIFT_REV" \
       TURNSTONE_CONTROLLER_SHA256="$DRIFT_SHA" \
       bash -c "source '$WORK/resolver.sh'; resolve_centralized_controller" 2>/dev/null)
case "$bare" in
  DRIFT:"$DRIFT_C/ci/tools/direct_build_controller.py") ok "drift keeps stdout to a single parseable token" ;;
  *) bad "drift polluted stdout with more than the token: '$bare'" ;;
esac
rm -f "$DRIFT_C/ci/tools/injected_module.py"

# 4d. A git that cannot report drift must not be read as "there is no drift".
#     Measured shape: a corrupted .git/index makes `rev-parse HEAD` still succeed
#     while `status` exits 128, so a resolver that folds the two together admits
#     a tree it never inspected. Fail closed instead.
UNREADABLE_C="$WORK/unreadable-checkout"
UNREADABLE_REV=$(mkgit "$UNREADABLE_C")
UNREADABLE_SHA=$(digest_of "$UNREADABLE_C/ci/tools/direct_build_controller.py")
printf 'GARBAGE-NOT-AN-INDEX' > "$UNREADABLE_C/.git/index"
out=$(run_resolver "$UNREADABLE_C" "$UNREADABLE_REV" "$UNREADABLE_SHA")
case "$out" in
  UNVERIFIED:*) ok "a checkout whose drift cannot be read is UNVERIFIED, not assumed clean" ;;
  *) bad "an unreadable checkout was offered as a route: $out" ;;
esac
res=$(refusal_rc_for "$UNREADABLE_C" "$UNREADABLE_REV" "$UNREADABLE_SHA")
case "$res" in
  *CONTINUED*) bad "an unreadable checkout does not stop the verb" ;;
  *) ok "an unreadable checkout stops the verb" ;;
esac

# 5. The resolver must not enumerate other checkouts at all. The decoy carries
#    the marker AND sits at the pinned revision, so a resolver that searched
#    would select it: this can only pass if the resolver does not look there.
DECOY_ROOT="$WORK/decoy-root"
DECOY_REV=$(mkgit "$DECOY_ROOT/agent-stack")
out=$(TURNSTONE_CONTROLLER_ROOTS="$DECOY_ROOT" run_resolver "$ABSENT" "$DECOY_REV")
if [ -z "$out" ]; then ok "a decoy checkout elsewhere on disk is never selected"; else bad "the resolver still searches for controllers: $out"; fi

# 6. Both documented pins must be full-length ids. A short prefix does not
#    identify the bytes an operator accepted.
HEX40='[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]'
HEX64='[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]'
pinned_in_src=$(sed -n 's/^CONTROLLER_REVISION=\${TURNSTONE_CONTROLLER_REVISION:-\([0-9a-f]*\)}$/\1/p' "$TOOLS/sy-build")
case "$pinned_in_src" in
  $HEX40) ok "the accepted controller revision is pinned as a full commit id" ;;
  *) bad "the accepted controller revision is not a full commit id: '$pinned_in_src'" ;;
esac
pinned_sha=$(sed -n 's/^CONTROLLER_SHA256=\${TURNSTONE_CONTROLLER_SHA256:-\([0-9a-f]*\)}$/\1/p' "$TOOLS/sy-build")
case "$pinned_sha" in
  $HEX64) ok "the accepted controller digest is pinned as a full sha256" ;;
  *) bad "the accepted controller digest is not a full sha256: '$pinned_sha'" ;;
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

# Automatic deletion is retired, so the property to hold is its absence: no
# delete primitive may survive any call site. A guard on the target's shape
# would still be a destructive mechanism pointed at a path this wrapper no
# longer controls, which is why the fix is removal rather than a stricter test.
if grep -qE 'rm -rf|cleanup_dev' "$TOOLS/sy-build"; then
  bad "a delete primitive survives in the retired wrapper"
else
  ok "no delete primitive survives in the retired wrapper"
fi

# `clean` must preserve a pre-existing dev profile and say so, not remove it.
preserve="$WORK/preserve"
mkdir -p "$preserve/target/debug"
SY_BUILD_TARGET="$preserve/target" SY_BUILD_LOCK="$preserve/l" \
  SY_BUILD_STATE="$preserve/s" SY_BUILD_LOG="$preserve/log" \
  SY_BUILD_MIN_FREE_GIB=0 "$TOOLS/sy-build" clean > "$preserve/out" 2>&1
check_rc "clean reports a pre-existing tree instead of deleting it" "$?" 3
if [ -d "$preserve/target/debug" ]; then ok "clean preserved the existing dev profile"; else bad "clean deleted the existing dev profile"; fi
if grep -q 'not removing it' "$preserve/out"; then ok "clean states it is not removing the tree"; else bad "clean does not state it is not removing the tree"; fi
rm -rf -- "$preserve"

# With no pre-existing tree the verb succeeds and deletes nothing.
empty="$WORK/empty-clean"
mkdir -p "$empty"
SY_BUILD_TARGET="$empty/target" SY_BUILD_LOCK="$empty/l" \
  SY_BUILD_STATE="$empty/s" SY_BUILD_LOG="$empty/log" \
  SY_BUILD_MIN_FREE_GIB=0 "$TOOLS/sy-build" clean > "$empty/out" 2>&1
check_rc "clean succeeds when there is nothing to report" "$?" 0

echo "== build-env execution refusal (installed artifact) =="
BUILD_ENV=${TURNSTONE_BUILD_ENV_INSTALLED:-/var/lib/turnstone/build-disk/build-env.sh}
if [ "$PORTABLE" = "1" ]; then
  skip "installed build-env.sh is a deployment fact, not a portable one"
elif [ -f "$BUILD_ENV" ]; then
  "$BUILD_ENV" -- /bin/true > "$WORK/build-env.out" 2>&1
  rc=$?
  check_rc "build-env execution refuses with exit 64" "$rc" 64
  # The refusal must name a path that EXISTS. Grepping for the basename passes on
  # any directory string, which is how a dead /srv/ci/... path survived here: the
  # shell cannot tell an operational path from a plausible-looking one, so the
  # assertion has to touch the filesystem.
  named=$(sed -n 's/^[[:space:]]*use \(.*direct_build_controller\.py\) with .*/\1/p' "$WORK/build-env.out" | head -1)
  if [ -z "$named" ]; then
    bad "build-env refusal does not name a controller path"
  elif [ ! -f "$named" ]; then
    bad "build-env refusal names a controller that does not exist: $named"
  else
    ok "build-env refusal names an existing controller: $named"
  fi
else
  bad "installed build-env.sh fixture is present at $BUILD_ENV"
fi

printf 'RESULT pass=%d fail=%d skip=%d\n' "$PASS" "$FAIL" "$SKIP"
# A skip is not a pass. Requiring the host class and then skipping it is a
# failure, so the deployment-acceptance invocation cannot silently narrow itself
# to the portable contract by exporting the wrong variable.
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
if [ "$REQUIRE_HOST" = "1" ] && [ "$SKIP" -ne 0 ]; then
  printf 'REFUSED: %d host assertion(s) were skipped but the host class was required\n' "$SKIP"
  exit 1
fi
# Portable subsets pass with skips by design. Host runs have nothing to skip, so
# the default invocation still refuses an unexpectedly skipped assertion: on a
# host, a skip means the deployed artifact changed shape.
if [ "$PORTABLE" != "1" ] && [ "$SKIP" -ne 0 ]; then
  printf 'REFUSED: %d assertion(s) were skipped on a host run\n' "$SKIP"
  exit 1
fi
exit 0
