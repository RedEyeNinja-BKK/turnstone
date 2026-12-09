#!/usr/bin/env bash
# run-detection-tests.sh — validation for storage-detect.sh and storage-daily.sh.
#
# These tools are read-only, so every test asserts on reported findings and on
# the absence of side effects. No Rust toolchain is used: a stub named `cargo`
# simulates a bypassing build.
#
# Deliberately NOT `set -e`: the suite asserts on non-zero exit statuses.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
DETECT="$TOOLS/storage-detect.sh"
DAILY="$TOOLS/storage-daily.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s (got %s, want %s)\n' "$1" "$2" "$3"; }
ck()  { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/detect-tests-XXXXXX")
cleanup() { [ -d "$WORK" ] && rm -rf -- "$WORK"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

export STORAGE_LOG="$WORK/events.log"
export STORAGE_SAMPLE_FILE="$WORK/sample"
export SY_BUILD_TARGET="$WORK/canonical"
export SY_BUILD_LOCK="$WORK/lock"

# Host-independent targets. The policy defaults name this host's build tree and
# optional recovery tree; on any machine without them `storage_anchor` finds
# nothing and detection exits 20, so the suite passed only where those paths
# happened to exist. A CI runner has none of them: the first assertion failed
# with "clean host exits 0 (got 20, want 0)" while the same suite was green on
# the dev host. Point both lists at a fixture and clear the optional list, so
# no assertion can be satisfied or broken by the host's own filesystem.
#
# The fixture carries a freshly written file: an empty directory measures as
# abandoned output, which is a finding and would make the clean-baseline case
# fail for the wrong reason.
mkdir -p "$WORK/canonical/debug/deps"
printf 'x' > "$WORK/canonical/debug/deps/fixture"
export STORAGE_TARGETS="$WORK/canonical"
export STORAGE_OPTIONAL_TARGETS=""

echo "== detection: clean baseline =="
"$DETECT" >/dev/null 2>&1; ck "clean host exits 0" "$?" 0
# Guard the property above: if a future edit drops the override, this fails
# here instead of passing on a host that happens to have the default tree.
( . "$TOOLS/storage-policy.sh"; printf '%s\n' "${STORAGE_TARGETS[0]}" ) | grep -q "^${WORK}/" \
  && ok "target list is the fixture, not a host path" \
  || bad "target list is the fixture, not a host path" "host path" "$WORK"

echo "== detection: in-tree target is reported =="
ROOT="$WORK/srcrepo"; mkdir -p "$ROOT/target/debug/deps"
printf 'x' > "$ROOT/target/debug/deps/f"
# point the scan at the fixture via a temporary policy override
( export STORAGE_SCAN_ROOTS_OVERRIDE="$ROOT"
  STORAGE_TARGETS="$SY_BUILD_TARGET" "$DETECT" >/dev/null 2>&1 )
out=$(STORAGE_SCAN_ROOTS_OVERRIDE="$ROOT" STORAGE_TARGETS="$SY_BUILD_TARGET" "$DETECT" 2>&1)
case "$out" in *in_tree_target*) ok "in-tree target detected" ;;
                *) bad "in-tree target detected" "absent" "present" ;; esac

echo "== detection: retained release is not called a bypass =="
# The rule is "release/ only, and protected". Both halves are supplied by the
# fixture: the scan root via the documented testability override, and the
# protection via the additive-only protected list. The previous version of this
# assertion simply grepped for a protected path that happened to exist on the
# dev host, so it passed there and failed on a runner where no such path exists.
RELROOT="$WORK/retained"; REL="$RELROOT/repo/target"
mkdir -p "$REL/release"; printf 'x' > "$REL/release/artefact"
out=$(STORAGE_SCAN_ROOTS_OVERRIDE="$RELROOT" STORAGE_PROTECTED_EXTRA="$REL/release" "$DETECT" 2>&1)
case "$out" in *retained_release*) ok "retained release classified separately" ;;
                *) bad "retained release classified separately" "absent" "present" ;; esac
# Negative control: the same shape without the protection is a bypass. Proves
# the classification comes from the protected prefix, not from the shape alone.
out=$(STORAGE_SCAN_ROOTS_OVERRIDE="$RELROOT" "$DETECT" 2>&1)
case "$out" in *retained_release*) bad "an unprotected release dir is a bypass (control)" "retained_release" "in_tree_target" ;;
                *in_tree_target*) ok "an unprotected release dir is a bypass (control)" ;;
                *) bad "an unprotected release dir is a bypass (control)" "absent" "in_tree_target" ;; esac

echo "== detection: cargo with a non-canonical target =="
mkdir -p "$WORK/bin"; cp /bin/sleep "$WORK/bin/cargo" 2>/dev/null || cp "$(command -v sleep)" "$WORK/bin/cargo"
chmod 0755 "$WORK/bin/cargo"
CARGO_TARGET_DIR="$WORK/elsewhere" "$WORK/bin/cargo" 15 &
BYPASS=$!
sleep 1
out=$(STORAGE_TARGETS="$SY_BUILD_TARGET" "$DETECT" 2>&1)
case "$out" in *non_canonical_target*) ok "non-canonical CARGO_TARGET_DIR detected" ;;
                *) bad "non-canonical CARGO_TARGET_DIR detected" "absent" "present" ;; esac
kill "$BYPASS" 2>/dev/null; sleep 1; wait "$BYPASS" 2>/dev/null

echo "== detection: two concurrent cargo processes =="
"$WORK/bin/cargo" 15 & C1=$!
"$WORK/bin/cargo" 15 & C2=$!
sleep 1
STORAGE_TARGETS="$SY_BUILD_TARGET" "$DETECT" >/dev/null 2>&1
ck "concurrent campaigns reported (exit 11)" "$?" 11
kill "$C1" "$C2" 2>/dev/null; sleep 1; wait 2>/dev/null

echo "== detection: growth sample =="
printf '%s %s\n' 1000 "$(date -u +%s)" > "$STORAGE_SAMPLE_FILE"
out=$(STORAGE_TARGETS="$SY_BUILD_TARGET" "$DETECT" 2>&1)
case "$out" in *growth*) ok "growth sample compared" ;;
                *) bad "growth sample compared" "absent" "present" ;; esac
[ -f "$STORAGE_SAMPLE_FILE" ] && ok "sample file rewritten" || bad "sample file rewritten" absent present

echo "== daily summary: schema and read-only behaviour =="
: > "$STORAGE_LOG"
printf '2026-10-23T00:00:00Z level=info event=monitor used_pct=25\n' >> "$STORAGE_LOG"
printf '2026-10-23T00:00:00Z level=info event=would_remove path=/x kind=pytest mib=100\n' >> "$STORAGE_LOG"
out=$(STORAGE_LOG="$STORAGE_LOG" STORAGE_MONITOR_LOG="$STORAGE_LOG" "$DAILY" --json 2>/dev/null)
printf '%s' "$out" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null \
  && ok "daily --json parses" || bad "daily --json parses" invalid valid

n=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["proposed_candidates"])' 2>/dev/null)
ck "daily counts one candidate" "$n" 1
m=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["proposed_mib"])' 2>/dev/null)
ck "daily reports candidate size once" "$m" 100

echo "== daily summary: repeated runs do not inflate the estimate =="
printf '2026-10-23T01:00:00Z level=info event=would_remove path=/x kind=pytest mib=100\n' >> "$STORAGE_LOG"
printf '2026-10-23T02:00:00Z level=info event=would_remove path=/x kind=pytest mib=100\n' >> "$STORAGE_LOG"
m=$(STORAGE_LOG="$STORAGE_LOG" STORAGE_MONITOR_LOG="$STORAGE_LOG" "$DAILY" --json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["proposed_mib"])' 2>/dev/null)
ck "repeated proposals counted once" "$m" 100

echo "== alerts: storm suppression and delivery =="
ALERT="$TOOLS/storage-alert.sh"
export STORAGE_ALERT_STATE="$WORK/alert.state" STORAGE_ALERT_QUEUE="$WORK/alert.queue"
# The alert fixture pins the ANCHOR to a controlled target instead of inheriting
# the host's root filesystem. These cases assert transition logic - silent, once,
# not-again, reminder, recovery - and that logic is only observable if the suite
# owns the utilisation input. Measuring `/` made the result depend on how full
# the real host happened to be: at 70% the "baseline is silent" case fired a WARN
# that no code change could suppress, and eight cascading count assertions failed.
# STORAGE_TARGETS is the scripts' own documented selector for what to measure, so
# this pins the input without touching a production threshold. The production
# defaults (70/85/92) are unchanged and no alert state is manipulated.
#
# The fixture must sit on a filesystem whose utilisation is known and stable. A
# directory under $WORK inherits the anchor's device and therefore measures `/`
# again, so it reproduces the defect instead of removing it. /dev/shm is a
# separate tmpfs at ~1%, writable by the service account, and holds nothing
# durable, which is exactly what a fixture needs.
ALERT_FIXTURE=$(mktemp -d /dev/shm/alert-anchor-XXXXXX)
trap 'rmdir "$ALERT_FIXTURE" 2>/dev/null' EXIT
export STORAGE_TARGETS="$ALERT_FIXTURE" STORAGE_OPTIONAL_TARGETS=

# Self-calibrating thresholds: the fixture measures its OWN utilisation and the
# thresholds are derived from that number, so the assertions mean the same thing
# on a 1%-full tmpfs as on a 70%-full root. A fixed `WARN_PCT=20` was only ever
# valid while the measured filesystem happened to sit below 20; it is not a
# statement about production thresholds, which stay at 70/85/92.
FIX_PCT=$(df -P "$ALERT_FIXTURE" | awk 'NR==2{gsub("%","",$5); print $5+0}')
[ -n "$FIX_PCT" ] || FIX_PCT=1
AT_WARN=$FIX_PCT                 # >= this is WARN
BELOW_WARN=$((FIX_PCT + 1))      # > this is OK (silent, and recovery)

: > "$STORAGE_ALERT_QUEUE"
STORAGE_WARN_PCT=$BELOW_WARN "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "baseline run is silent" "$n" 0

STORAGE_WARN_PCT=$AT_WARN "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "entering WARN alerts once" "$n" 1

STORAGE_WARN_PCT=$AT_WARN "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "repeated WARN does not re-alert" "$n" 1

STORAGE_WARN_PCT=$AT_WARN STORAGE_ALERT_REMIND_HOURS=0 "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "reminder fires when due" "$n" 2

STORAGE_WARN_PCT=$BELOW_WARN "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "recovery alerts once" "$n" 3

: > "$STORAGE_ALERT_QUEUE"; rm -f "$STORAGE_ALERT_STATE"
STORAGE_WARN_PCT=$BELOW_WARN "$ALERT" >/dev/null 2>&1
DELIVERED="$WORK/delivered.txt"; : > "$DELIVERED"
STORAGE_ALERT_CMD="tee -a $DELIVERED" STORAGE_WARN_PCT=$AT_WARN "$ALERT" >/dev/null 2>&1
n=$(grep -c 'turnstone storage' "$DELIVERED" 2>/dev/null || true)
q=$(grep -c 'turnstone storage' "$STORAGE_ALERT_QUEUE" 2>/dev/null || true)
ck "working dispatcher delivers" "$n" 1
ck "delivered alert is not also queued" "$q" 0

echo "== sampler: 15-minute capacity sampling =="
SM="$TOOLS/storage-sample.sh"
export STORAGE_SAMPLE_LOG="$WORK/samples.log" STORAGE_SAMPLE_STATE="$WORK/sample.state"
# Same reason as the alert fixture above: pin the anchor so the sampler's
# transition assertions do not depend on the host's current utilisation.
export STORAGE_SAMPLE_ANCHOR_OVERRIDE="$ALERT_FIXTURE"
: > "$STORAGE_SAMPLE_LOG"; rm -f "$STORAGE_SAMPLE_STATE"

"$SM" >/dev/null 2>&1; ck "sampler exits 0 when healthy" "$?" 0
n=$(grep -c 'used_pct=' "$STORAGE_SAMPLE_LOG" 2>/dev/null || true)
ck "sampler records a sample line" "$n" 1
if grep -q 'total_gib=' "$STORAGE_SAMPLE_LOG" && grep -q 'rate_mib_per_h=' "$STORAGE_SAMPLE_LOG"; then
  ok "sample carries capacity, growth and rate fields"
else
  bad "sample carries capacity, growth and rate fields" "missing field" "all present"
fi

"$SM" >/dev/null 2>&1
n=$(grep -c 'used_pct=' "$STORAGE_SAMPLE_LOG" 2>/dev/null || true)
ck "second sample appended" "$n" 2

: > "$STORAGE_LOG"
"$SM" >/dev/null 2>&1
n=$(grep -c 'alert_level=util_' "$STORAGE_LOG" 2>/dev/null || true)
ck "no alert while healthy" "$n" 0

STORAGE_WARN_PCT=$AT_WARN "$SM" >/dev/null 2>&1
n=$(grep -c 'alert_level=util_warn' "$STORAGE_LOG" 2>/dev/null || true)
ck "warn transition alerts once" "$n" 1
STORAGE_WARN_PCT=$AT_WARN "$SM" >/dev/null 2>&1
STORAGE_WARN_PCT=$AT_WARN "$SM" >/dev/null 2>&1
n=$(grep -c 'alert_level=util_warn' "$STORAGE_LOG" 2>/dev/null || true)
ck "sustained warn does not re-alert" "$n" 1
STORAGE_WARN_PCT=$BELOW_WARN "$SM" >/dev/null 2>&1
n=$(grep -c 'alert_level=util_recovered' "$STORAGE_LOG" 2>/dev/null || true)
ck "recovery alerts once" "$n" 1

"$SM" >/dev/null 2>&1
rc=$(STORAGE_SAMPLE_ANCHOR_OVERRIDE=/nonexistent/path "$SM" >/dev/null 2>&1; echo $?)
ck "measurement failure returns 20" "$rc" 20
n=$(grep -c 'MEASURE-FAILED' "$STORAGE_SAMPLE_LOG" 2>/dev/null || true)
ck "failure recorded in sample log" "$n" 1

echo
echo "RESULT: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
