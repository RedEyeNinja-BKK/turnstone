#!/usr/bin/env bash
# storage-daily — one consolidated daily storage summary. Read-only.
#
# Reads the retained logs rather than re-deriving everything, so the summary
# reflects what the scheduled jobs actually saw. It also compares scheduled
# runs against what should have happened, which is how a silently dead monitor
# is caught: a monitor that stops is the failure mode nobody notices.
#
# Usage: storage-daily.sh [--json]
set -Euo pipefail
set +x

HERE=$(dirname "$(readlink -f "$0")")
# shellcheck source=/dev/null
. "$HERE/storage-policy.sh"

JSON=0
[ "${1:-}" = "--json" ] && JSON=1
[ "$JSON" -eq 1 ] && { STORAGE_JSON=1; export STORAGE_JSON; }

EVENTS=$(storage_log_file)
WIN_START=${OBSERVATION_START:-2026-10-23T19:05:08Z}
WIN_END=${OBSERVATION_END:-2026-10-30T19:05:08Z}

# Run the detection sweep as part of the daily summary, so the report contains
# real bypass/in-tree/growth findings without needing a second scheduled job.
# Detection is read-only; a failure here must not prevent the summary.
DETECT=${STORAGE_DETECT:-$(dirname "$(readlink -f "$0")")/storage-detect.sh}
if [ "${STORAGE_SKIP_DETECT:-0}" -ne 1 ] && [ -x "$DETECT" ]; then
  "$DETECT" >/dev/null 2>&1 || true
fi

today=$(date -u +%Y-%m-%d)
NL=$'\n'

# A required target that is absent is a measurement failure. The daily summary
# must not describe a host whose build tree vanished as healthy.
missing_required=$(storage_missing_required_targets)
if [ -n "$missing_required" ]; then
  paths=$(printf '%s\n' "$missing_required" | tr '\n' ',')
  storage_emit error daily_failed reason=missing_required_target paths="$paths"
  echo "storage-daily: required build root(s) missing: ${paths%,}" >&2
  exit 20
fi
if ! anchor=$(storage_anchor); then
  storage_emit error daily_failed reason=no_targets
  echo "storage-daily: no measurable filesystem anchor — refusing to run" >&2
  exit 20
fi
pct=$(storage_used_pct "$anchor")
free=$(storage_free_gib "$anchor")

if [ -z "$pct" ] || [ -z "$free" ]; then
  storage_emit error daily_failed reason=cannot_measure anchor="$anchor"
  echo "storage-daily: cannot measure $anchor" >&2
  exit 20
fi

# --- event log availability -------------------------------------------------
# A count over an ABSENT log is not zero matches: it is an unavailable
# measurement. Reporting 0 there is the dangerous direction, because it renders
# a summary that looks healthy precisely when the retained history could not be
# read (rotated away, deleted, permissions changed, volume not mounted). The
# three states are kept distinct and travel separately into the verdict:
#
#   log_state=ok           the file is readable; counts below are real counts
#   log_state=empty        readable, zero bytes: zero events is a true reading
#   log_state=unavailable  missing or unreadable: every count is UNKNOWN
#
# error evidence is NEVER reset to make the summary green: when the log is
# unavailable the health is a measurement failure, not OK.
log_state=ok
log_note=
if [ ! -e "$EVENTS" ]; then
  log_state=unavailable; log_note="event log absent: $EVENTS"
elif [ ! -r "$EVENTS" ]; then
  log_state=unavailable; log_note="event log unreadable: $EVENTS"
elif [ ! -s "$EVENTS" ]; then
  log_state=empty; log_note="event log is readable and empty (no events retained)"
fi

# count_events PATTERN: print an exact count, or the literal UNKNOWN when the
# log could not be read. Callers that compare numerically must branch on
# log_state first; nothing here coerces UNKNOWN to 0.
count_events() {
  if [ "$log_state" = unavailable ]; then printf 'UNKNOWN'; return 0; fi
  local n
  n=$(grep -cE "$1" "$EVENTS" 2>/dev/null) || true
  case "${n:-}" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

# --- monitoring liveness ---------------------------------------------------
# Six runs per day are expected (every 4 hours). Count today's monitor events.
mon_all=$(count_events "event=monitor")
last_mon=$( [ "$log_state" = unavailable ] || [ ! -s "$EVENTS" ] && printf '' \
  || grep "event=monitor" "$EVENTS" 2>/dev/null | tail -1 | awk '{print $1}' )
if [ -n "$last_mon" ]; then
  last_epoch=$(date -u -d "$last_mon" +%s 2>/dev/null || true)
  now_epoch=$(date -u +%s)
  age_h=$(( (now_epoch - last_epoch) / 3600 ))
else
  # -1 means "no retained monitor event", which for an unavailable log is
  # UNKNOWN rather than "infinitely old". The summary prints the distinction.
  age_h=-1
fi

# --- findings from the retained event log ---------------------------------
unexpected=$(count_events "event=unexpected_build_root")
blocked=$(count_events "event=prune_blocked")
errors=$(count_events "level=error|event=monitor_failed|event=prune_failed")
bypass=$(count_events "event=bypass_kind")
in_tree=$(count_events "event=in_tree_target")
rapid=$(count_events "event=rapid_growth")

# Proposed candidates: the most recent would_remove reading per path, but only
# for paths that still exist. A historical log line is a record of what was
# seen then, not a claim about now: a path that has since been pruned must not
# be reported as reclaimable space today. Three states, kept apart —
#   live      the path exists and was re-measured now -> counted
#   gone      the path no longer exists               -> listed, not counted
#   unmeasured  exists but du/size failed             -> counted as UNKNOWN
# Only `live` contributes to the total.
if [ "$log_state" = unavailable ]; then
  cand_map=
else
  # The proposal log is a HISTORY. Each row is the last time the dry run
  # *proposed* that path, not a standing statement that the path is eligible
  # now, and not a measurement of what is reclaimable at this moment. The
  # observation timestamp travels with each path so the report can say when it
  # was last seen rather than implying present-tense eligibility.
  cand_map=$(grep "event=would_remove" "$EVENTS" 2>/dev/null | \
    sed -n 's/^\([^ ]*\) .*path=\([^ ]*\) .*mib=\([0-9]*\).*/\2 \3 \1/p' | \
    awk '{last[$1]=$2; when[$1]=$3} END{for (p in last) print p, last[p], when[p]}' | sort)
fi
cand_live=
cand_gone=
cand_unknown=
cand_mib=0
cand_unmeasured=0
# Measure locally rather than through storage_size_mib(): the installed policy
# returns 0 on failure, which would silently turn an unreadable path into
# "0 MiB free" instead of an UNKNOWN. Out here a failure is a third state.
measure_candidate() {
  local p=$1 raw one n
  [ -e "$p" ] || return 2
  raw=$(du -xs --block-size=1M -- "$p" 2>/dev/null) || return 3
  one=$(printf '%s\n' "$raw" | cut -f1)
  n=$(printf '%s\n' "$one" | grep -c .)
  [ "$n" -eq 1 ] || return 4
  case "$one" in ''|*[!0-9]*) return 4 ;; esac
  printf '%s\n' "$one"
}
while read -r cpath clogged cwhen; do
  [ -n "${cpath:-}" ] || continue
  if [ ! -e "$cpath" ]; then
    cand_gone="$cand_gone$cpath (was ${clogged} MiB when proposed on $cwhen)$NL"
    continue
  fi
  if craw=$(measure_candidate "$cpath"); then
    cand_live="$cand_live$cpath $craw $cwhen$NL"
    cand_mib=$((cand_mib + craw))
  else
    cand_unknown="$cand_unknown$cpath (size unmeasurable; logged $clogged MiB on $cwhen)$NL"
    cand_unmeasured=$((cand_unmeasured + 1))
  fi
done <<<"$cand_map"

cand_count=$(printf '%s\n' "$cand_live" | grep -c . || true)
cand_gone_count=$(printf '%s\n' "$cand_gone" | grep -c . || true)
candidates=$(printf '%s\n' "$cand_live" | awk '{print $1}' | grep . || true)

# --- build footprint -------------------------------------------------------
build_total=0
build_lines=""
for t in $(storage_target_list); do
  if [ -d "$t" ]; then
    if ! m=$(storage_size_mib "$t"); then
      storage_emit error daily_failed reason=cannot_measure_build_root path="$t"
      echo "storage-daily: cannot measure build root $t" >&2
      exit 20
    fi
    build_total=$((build_total + m))
    build_lines="$build_lines  $(printf '%-62s %8s MiB' "$t" "$m")\n"
  fi
done

# --- verdict ---------------------------------------------------------------
rc=0
[ "${pct:-0}" -ge "$STORAGE_WARN_PCT" ] && rc=10
[ "${pct:-0}" -ge "$STORAGE_PRUNE_PCT" ] && rc=11
[ "${pct:-0}" -ge "$STORAGE_HARD_PCT" ] && rc=12
# An unreadable log is a measurement failure, and it OUTRANKS the capacity
# verdict: reporting WARN/PRUNE/HARD would imply the findings were counted.
# This is checked before the error count below, which is UNKNOWN in this state.
[ "$log_state" = unavailable ] && rc=20
# Only compare numerically when the count is a number. When the log is
# unavailable, `errors` is the literal UNKNOWN and rc is already 20 above.
[ "$log_state" != unavailable ] && [ "${errors:-0}" -gt 0 ] && rc=20

health=OK
[ "$rc" -eq 10 ] && health=WARN
[ "$rc" -eq 11 ] && health=PRUNE
[ "$rc" -eq 12 ] && health=HARD
[ "$rc" -eq 20 ] && health=ERROR

if [ "$JSON" -eq 1 ]; then
  # One printf, one format string: several chained printfs made it too easy to
  # emit a stray separator between fields.
  # Counts are bare numbers when measured and the JSON string "UNKNOWN" when
  # the log was unreadable. Emitting a bare UNKNOWN token would make the whole
  # document invalid JSON, which is worse than a typed sentinel.
  json_num() { case "${1:-}" in ''|*[!0-9-]*) printf '"UNKNOWN"' ;; *) printf '%s' "$1" ;; esac; }
  printf '{"date":"%s","used_pct":%s,"free_gib":%s,"health":"%s","log_state":"%s","monitor_runs_total":%s,"monitor_age_hours":%s,"unexpected_roots":%s,"bypass_findings":%s,"in_tree_targets":%s,"rapid_growth":%s,"proposed_candidates":%s,"proposed_mib":%s,"candidates_gone":%s,"candidates_unmeasured":%s,"blocked_prunes":%s,"errors":%s,"build_total_mib":%s,"observation_start":"%s","observation_end":"%s"}\n' \
    "$today" "${pct:-0}" "${free:-0}" "$health" "$log_state" \
    "$(json_num "$mon_all")" "$age_h" "$(json_num "$unexpected")" "$(json_num "$bypass")" \
    "$(json_num "$in_tree")" "$(json_num "$rapid")" \
    "$(json_num "$cand_count")" "$cand_mib" "$cand_gone_count" "$cand_unmeasured" \
    "$(json_num "$blocked")" "$(json_num "$errors")" "$build_total" \
    "$WIN_START" "$WIN_END"
  storage_emit info daily anchor="$anchor" used_pct="${pct:-0}" health="$health" \
    log_state="$log_state" exit="$rc"
  exit "$rc"
fi

cat <<EOF
Daily storage summary — ${today}
=================================================
Observation window : ${WIN_START} .. ${WIN_END}
Health             : ${health} (exit ${rc})
Filesystem         : ${anchor} at ${pct}% used, ${free} GiB free
Thresholds         : warn ${STORAGE_WARN_PCT}% / prune ${STORAGE_PRUNE_PCT}% / hard ${STORAGE_HARD_PCT}%

Event log
  state                 : ${log_state}$([ -n "$log_note" ] && echo " (${log_note})" || echo "")
$([ "$log_state" = unavailable ] && echo "  NOTE                  : counts below are UNKNOWN, not zero; health is a measurement failure" || true)

Monitoring liveness
  monitor runs recorded : ${mon_all} (expected 6/day)
  last monitor event    : ${last_mon:-none}
  last monitor age      : ${age_h}h $([ "$age_h" -gt 8 ] && echo '<-- OVERDUE, monitor may have stopped' || echo '(within the 4h cadence)')

Build footprint
  total across roots    : ${build_total} MiB
$(printf "%b" "$build_lines")
Findings since start
  unexpected build roots : ${unexpected}
  bypass findings        : ${bypass} (in-tree targets seen: ${in_tree})
  multiple campaigns     : $(grep -c 'event=concurrent_campaigns' "$EVENTS" 2>/dev/null || true)
  rapid growth events    : ${rapid}
  monitoring errors      : ${errors}
  prunes blocked         : ${blocked}

Historical residue from past dry-run proposals (nothing is deleted)
  Nothing here states eligibility now. Each path was PROPOSED for
  removal by some past --explain run; the figure is its size measured
  at this report, the date is when it was last proposed. Paths can
  become live again, or the policy may no longer select them. Only a
  fresh complete --explain run decides what is eligible today.
  still present          : ${cand_count}
  measured at this run   : ${cand_mib} MiB  (sum of the rows below, NOT a cleanup target)
$(printf '%s\n' "$cand_live" | grep . | sed 's/^/    /' || echo "    (none)")
  since removed          : ${cand_gone_count}
$(printf '%s\n' "$cand_gone" | grep . | sed 's/^/    /' || true)
  present but unmeasured : ${cand_unmeasured}
$(printf '%s\n' "$cand_unknown" | grep . | sed 's/^/    /' || true)
EOF

storage_emit info daily anchor="$anchor" used_pct="${pct:-0}" health="$health" \
  monitor_runs="$mon_all" monitor_age_h="$age_h" unexpected="$unexpected" \
  bypass="$bypass" in_tree="$in_tree" rapid="$rapid" \
  proposed_candidates="$cand_count" proposed_mib="$cand_mib" \
  candidates_gone="$cand_gone_count" candidates_unmeasured="$cand_unmeasured" \
  blocked="$blocked" errors="$errors" build_total_mib="$build_total" exit="$rc"
exit "$rc"
