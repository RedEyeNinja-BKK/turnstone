# Storage controller — install correspondence receipt, 2026-12-09

Status: **CORRESPONDENCE ESTABLISHED.** Four of the seven installed files
correspond to committed source; three are **host-local edits with no committed
source**. This document states which is which, and the exact installed bytes are
preserved in [`storage-installed-snapshot-20261209/`](storage-installed-snapshot-20261209/README.md)
so the gap is closed by a snapshot rather than by a claim.

That snapshot is a record of what was installed. It is **not** a test
certification: the branch suites encode the older contract and fail against this
generation. Snapshot identity and test certification are separate facts, and only
the first is established here.

Authoritative repository: `RedEyeNinja-BKK/turnstone` (public, default `main`).
The controller has never lived in `agent-stack-private-development`; that repo
carries no file under `tools/storage/` on any ref (measured 2026-12-09).

Branch that carries the controller: `storage/centralized-contract-marker-20261208`,
tip `7af044c4cdf350d5e530427b5f8dd66b7161fcd3` (equal to `origin` at time of
writing). `main` still contains **zero** files under `tools/storage/`: the whole
controller remains branch-only and unmerged.

## 1. Installed manifest

Measured on turnstone-vm at `/var/lib/turnstone/bin/`. Modes as installed.

| File | SHA-256 | Bytes | Mode | Source of installed bytes |
|---|---|---|---|---|
| `storage-policy.sh` | `7e07f0cf92c8ae7f391fc72b0f35c88ce4d09901c81a520dcafc0b5d6b53ce5a` | 21450 | 0755 | **no committed blob** |
| `storage-prune.sh` | `468755c2c8113ac2c5b837719b96bdecf3dd2b6d9161eaa82b86522611cfe4cc` | 12324 | 0755 | **no committed blob** |
| `storage-daily.sh` | `81012fd655825159b3f96de1c611a1721d2bf7bed68f5d03170bc89e251be134` | 12671 | 0555 | **no committed blob** |
| `storage-detect.sh` | `ab4247621e40aab2ed6fec912ee7e41ab4e331816e7b4b9a263154c781dba763` | 7712 | 0555 | `7af044c4` |
| `storage-alert.sh` | `0de38d3fc1fb49b2d22ca83bdd8c72a61da660076862775bd3c9b44c58399595` | 5558 | 0555 | `7af044c4` |
| `storage-monitor.sh` | `cdb238b0264740cb70710183ab97b4c953568cfe84f90e3e1c4f9c233a8fbd24` | 5821 | 0755 | `c88b3401` (ancestor of `7af044c4`) |
| `storage-sample.sh` | `1c89497ca3d230ad0af9d887d1bed5704f16679a426b59b9f0cf4ca1e007c3fc` | 7186 | 0755 | `a229cc0b` (ancestor of `7af044c4`) |
| `sy-build` | `4753da70d0b1743dd60bdd73f0082de67f8c71895697f839d9bc1dbd188ddf1a` | 17225 | 0755 | local build guard (see §5) |

`storage-monitor.sh` and `storage-sample.sh` are **older committed revisions**
whose content is still reachable by path at the tips of their introducing
commits; they are legitimate ancestors of the branch tip, not orphaned edits.
`storage-detect.sh` and `storage-alert.sh` are byte-identical to the branch tip.

## 2. The three files with no committed source

For `storage-policy.sh`, `storage-prune.sh` and `storage-daily.sh` the installed
bytes match **no blob on any ref** in either local clone of
`RedEyeNinja-BKK/turnstone` (checked by materialising all 30–35
`tools/storage/storage-*.sh` blobs across all refs and comparing SHA-256, not by
path). The nearest committed sources are the branch tip contents
(`50afe848`, `ff6b4a3a`, `93382ffb`); the nearest on-disk sources are the staged
tree at `/var/lib/turnstone/staging/storage-generation-20261209T0400Z/`.

What the installed generation adds over the branch tip:

- **policy**: a `STORAGE_ROLE` contract (`centralized-host` default, or
  `local-build`). On the centralized role `STORAGE_TARGETS` is empty **by
  design** and the measurement anchor is `/`; on `local-build` the required
  target is `/var/lib/turnstone/sytarget`. Adds
  `storage_anchor_is_candidate_root`, `storage_missing_required_targets`,
  `storage_target_list`, `storage_ssd_mounted`, `storage_path_safety`. The
  installed policy is a strict **superset** of the branch policy (18 functions
  vs 17; nothing in the branch is absent). It also **drops**
  `storage_disposable_entry`, which only the older installed prune used.
- **prune**: candidate construction is a closed kind vocabulary
  (`incremental`, `deps`, `build`, `examples`, `pytest`) derived from targets
  plus `STORAGE_PYTEST_GLOBS`. It **requires**
  `storage_anchor_is_candidate_root`, so policy and prune are a coupled pair:
  the installed prune cannot run against the branch policy, and the branch
  prune does not use the function the installed policy adds.
- **daily**: relabels the dry-run log as *history* rather than present-tense
  eligibility ("Historical residue from past dry-run proposals", "since removed",
  "measured at this run"), and carries the proposal timestamp per path.

This is why the pair was installed together. It is also why the installed set
must not be described as "the branch tree".

The exact bytes are preserved, byte-for-byte, in
[`storage-installed-snapshot-20261209/installed/`](storage-installed-snapshot-20261209/installed/),
with `MANIFEST.sha256` and the authoritative modes in `MODES.tsv`. That snapshot
is the preservation of the generation described in this section; this document is
the provenance record around it.

## 3. Test correspondence

Run in-tree on the branch tip, exactly as `.github/workflows/storage-tests.yml`
invokes them (that workflow triggers only on `main` and `stable/*`, so no CI runs
on this branch):

| Suite | Branch tip `7af044c4` | Installed set substituted |
|---|---|---|
| `run-storage-tests.sh` | pass 86 / fail 0 | pass 79 / fail 7 |
| `run-detection-tests.sh` | pass 30 / fail 0 | pass 22 / fail 8 |
| `run-centralized-seam-tests.sh` | pass 17 / fail 0 | pass 17 / fail 0 |

Substituting the staged tree (the nearest committed-plus-staged ancestor of the
installed set) yields 88/1 and 33/0: one residual failure, the build-SSD mount
predicate, which is the expected answer on a host whose build device is detached
under R8.

**These numbers are a known limitation, not a pass.** The branch tests encode the
older contract (no `STORAGE_ROLE`, `storage_anchor` deriving from targets only),
so they cannot certify the installed generation. The 15 failures are contract
mismatch, not a demonstrated runtime fault: the installed set's own role contract
was exercised directly in §4 and behaves correctly. A future convergence should
carry the installed generation's tests with it; that work is **not** done here.

## 4. Behavioural evidence for the installed set

| Check | Result |
|---|---|
| `storage-monitor.sh` (centralized role, this host) | rc 0; anchor `/`; 50% used; 46 GiB free; no build roots; no unexpected roots; no missing protected path |
| `storage-prune.sh --explain` | rc 0; `no_build_roots role=centralized-host`; `removed=0` |
| `storage-prune.sh --apply` (no `--confirm`) | rc 0; `removed=0` — a dry run, as designed |
| `storage-detect.sh` | rc 0; `findings=0 cargo=0`, 0 MiB growth, build lock not held |
| `storage-sample.sh` | rc 0 |
| `storage-daily.sh` | rc 20; `command not found` count 0 |
| `storage-alert.sh` | rc 0; `sev=0 label=OK` |
| local-build role, required target absent | rc 1 from the *test shell*, not 20 — see below |
| remove a required target under `local-build` | target is listed by `storage_target_list`; policy reports it missing |

One correction to an earlier live check in this session: an invocation of
`storage-monitor.sh` with `STORAGE_ROLE=local-build` returned rc 1 with empty
output, which is **not** one of the documented codes (0/10/11/12/20). That was
traced to the test invocation rather than to monitor logic — `storage_anchor`
correctly returns empty and rc 1 when a `local-build` host has no target, and
`storage-monitor.sh` under `set -Eeuo pipefail` exits on the unset substitution
before it can emit its own `cannot_measure` / `no_targets` diagnostic. That is a
**real weakness in the fail-loud contract** on that path: the exit status is
non-zero (so it fails closed) but it is not the documented 20 and it prints
nothing. Recorded here as a surviving defect for the owners, not fixed in this
assignment.

`storage-daily.sh` rc 20 is the historical-log defect already accepted as a known
reporting limitation: `errors=` counts every `level=error` in the retained log
with no window. All 273 are test-fixture writes (`size_missing` /
`size_unreadable`; 262 name `storage-tests` paths, and `size_missing` is emitted
only by the newer policy, so production never wrote them). Zero occurred in the
preceding two hours. Nothing consumes that exit code: cron discards it and
`storage-alert.sh` is threshold-based on `used_pct` only.

## 5. Service, schedule and guard evidence

Schedules are unchanged by this work and remain the existing cron entries:

```
17 */4 * * *  /var/lib/turnstone/bin/storage-monitor.sh
37 4  * * *  /var/lib/turnstone/bin/storage-prune.sh --explain
17 5  * * *  /var/lib/turnstone/bin/storage-daily.sh
*/15  * * *  /var/lib/turnstone/bin/storage-sample.sh
```

`storage-alert.sh` is deliberately **not** scheduled and has no dispatcher:
queue-only delivery is intentional, the queue file
`/var/lib/turnstone/storage-alerts.queue` is the hand-off point, and the owner
drains it. No drainer work is proposed here.

Build guard (`sy-build campaign`) refuses with exit 64 and names the centralized
controller and the "no old-SSD fallback, no silent root fallback and no unguarded
local execution" rule. `sy-build status` reports the centralized seam, 50% used,
46 GiB free against a 35 GiB floor.

Rollback for the installed pair:
`/var/lib/turnstone/storage-backup-20261209T120043Z` — all seven originals plus
`MANIFEST.before.sha256`, verified by `sha256sum -c` (7/7 OK).

## 6. Detached build mountpoint — reconciliation

The previously requested discrepancy is a **non-discrepancy**, and the existing
evidence already settles it:

- `/mnt/turnstone-build-ssd` is `d---------` (`0000`), `root:root`, an ordinary
  directory.
- It is absent from `/proc/self/mountinfo`; `findmnt` resolves the path to `/`.
- `UUID=a1c03198-578e-4e75-b0f3-b90f85f063b5` has no `/dev/disk/by-uuid` link;
  the device is not present.
- `/etc/fstab:21` still carries the record, deliberately, so the mountpoint stays
  owned and inert.
- `storage_ssd_mounted` returns **no**, which is the correct answer to "is that
  path a mount".

This matches `docs/storage-discipline.md` §2 verbatim: the device was detached
under R8, its absence is expected, and the mountpoint must not be recreated,
reattached, remounted, re-permissioned or used as a fallback. **No action is
warranted and none was taken.**

## 7. `/var/tmp/sytarget` disposition

Absent, and that is the intended end state:

- `/var/tmp/sytarget`, `/var/tmp/sytarget-adhoc-test`,
  `/var/tmp/sytarget-bypass-demo` and `/var/lib/turnstone/sytarget` are all
  absent.
- The lightweight log records the retirement path: monitor events up to
  2026-11-12 anchored on `/var/lib/turnstone/sytarget` at 91% used / 8 GiB free,
  then a `size_missing` for its `debug/incremental` after removal.
- The retired campaign wrapper now refuses before it can recreate anything, and
  the centralized role declares zero expected local build roots, so a recreated
  `/var/lib/turnstone/sytarget` would be reported as an unexpected build root
  rather than adopted as a target. An ad-hoc `/var/tmp/sytarget-*` is exactly the
  pattern detected and alerted by `storage-detect.sh`.

It must not be recreated. No new census was taken for this section; the above is
read from the retained event log and the current policy.

## 8. Retained, not changed

Nothing in this receipt deletes, prunes, re-permissions or vacuums anything.
`/var/lib/turnstone/backup-pg` (3.85 GB), the live
`agent-capabilities/state/scratch` (2.75 GB), `/var/log/journal` (2.30 GB), the
unpushed repositories under `/var/tmp`, and `/var/tmp/s6work` are all retained
untouched. No privilege was escalated: the seven files and this document are
writable by the service account.
