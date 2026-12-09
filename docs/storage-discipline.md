# Storage discipline — build, test and cleanup contract

This document is the operating contract for anything on this host that compiles
code, runs tests, or writes temporary files. It exists because 57 GiB of
debug build output accumulated in five days across five separate directories,
taking the root filesystem to 85% and blocking work.

## 1. The rule

Every build goes through the existing guarded direct-build controller. Legacy
local campaigns are retired and fail closed. The controller lives in the
`agent-stack-private-development` checkout on this host — resolve it, do not
assume a fixed absolute path:

```bash
CTRL="${TURNSTONE_DIRECT_BUILD_CONTROLLER:-$(
    find /var/lib/turnstone/github -maxdepth 4 \
         -name direct_build_controller.py -path '*/ci/tools/*' 2>/dev/null | head -1)}"
"$CTRL" --repo <owner/repo> --recipe ci/submissions/<name>/run.sh ...
```

`/srv/ci/...` is a Docker-VM path; it does not exist on turnstone-vm.

Archives must be created with `git -c tar.umask=0022 archive` so members carry
Git's canonical 0644/0755, and reviewed declared symlinks (currently
`.claude/skills`) are excluded with `-- ':(exclude).claude/skills'`, keeping
their target tree as ordinary content.

`sy-build status` remains for historical visibility. Nothing is built onto
`/var/lib/turnstone/`, and nothing falls back to the old SSD or root filesystem.

| Item | Path |
|---|---|
| source | `tools/storage/sy-build` |
| installed | `/var/lib/turnstone/bin/sy-build` |
| policy | `tools/storage/storage-policy.sh` |
| monitor (read-only) | `tools/storage/storage-monitor.sh` |
| pruner (gated) | `tools/storage/storage-prune.sh` |
| bypass detection (read-only) | `tools/storage/storage-detect.sh` |
| daily summary (read-only) | `tools/storage/storage-daily.sh` |
| alerting (transition-based) | `tools/storage/storage-alert.sh` |
| 15-minute sampler (read-only) | `tools/storage/storage-sample.sh` |
| tests | `tools/storage/tests/run-storage-tests.sh`, `tools/storage/tests/run-detection-tests.sh`, `tools/storage/tests/run-centralized-seam-tests.sh` |

Not `cargo build`. Not `CARGO_TARGET_DIR=/var/tmp/something cargo build`.

## 2. Why local campaigns were retired

The previous five directories were not created maliciously; each was a
reasonable local decision by a session that did not know a convention existed.
The local campaign wrapper was the first answer, and it is now **retired**:
`sy-build campaign` calls `centralized_refusal` and exits 64 before it
reconciles an orphan, takes the lock, runs a preflight or execs the build. Heavy
compilation does not run on this host at all.

This table previously described the retired wrapper's guarantees as if they were
current. They are not, and the difference matters to anyone reading a test or a
runbook:

| Guarantee | How it holds now |
|---|---|
| No heavy local build | `sy-build campaign` exits 64 unconditionally; `build-env.sh` refuses `--`, `--env` and `-- CMD` with exit 64 |
| No fallback route | the refusal names the supported centralized path and states, in its own words, "no old-SSD fallback, no silent root fallback and no unguarded local execution" |
| Builds run somewhere accountable | the guarded direct-build controller, as an owner-authorized run; the wrapper resolves the controller instead of assuming a fixed path, and refuses by name when the resolved checkout lacks the archive-correspondence contract marker |
| No build output on the root filesystem | nothing is compiled here, so nothing accumulates; the verified artifact is retained and the compile tree is not |
| No incremental bloat | moot locally; `CARGO_INCREMENTAL=0` is still set controller-side so a retried build cannot reintroduce it |
| No orphaned local output | there is no local campaign to orphan; a `target/` tree under `/var/tmp` is an unexpected build root and the monitor exits 10 on it |

The retired build device was detached under R8, and the absence of
`UUID=a1c03198-578e-4e75-b0f3-b90f85f063b5` is **expected**. The fstab record is
kept deliberately so the mountpoint stays owned and inert; it is not evidence of
a fault. `/mnt/turnstone-build-ssd` remains an empty `0000` root-owned
mountpoint directory. It must not be recreated, reattached, remounted, given
different permissions, or used as a fallback. `storage_ssd_mounted` still
answers the only question worth asking about it — is that path a mount — and
correctly answers no.

## 3. What is never removed

The old wrapper removed only `<target>/debug`. Deletion policy in general never
touches:

- source trees, `.git`, worktrees, branches, stashes
- `target/release`, or any release executable
- `/var/lib/turnstone/{backups,artifacts,staging,canary,sensor-runtime,credentials,github}`
- `/opt/turnstone-overlays`, `/etc/turnstone`, `/srv/turnstone`
- PostgreSQL data or WAL

## 4. Monitoring vs deletion are separate

| Tool | Can delete? | Runs unattended? |
|---|---|---|
| `storage-monitor.sh` | **No** | Yes, every 4 hours |
| `storage-prune.sh` | Yes, but needs `--apply --confirm` | **No — not scheduled** |

A monitor that can also delete is a monitor nobody dares put on a timer.

Thresholds: **WARN 70%**, **PRUNE 85%**, **HARD 92%**.

`storage-monitor.sh` exit codes: `0` healthy, `10` warn, `11` prune, `12` hard,
`20` could not measure. It also reports *unexpected* build roots — an ad-hoc
`/var/tmp/sytarget-*` is exactly how the last incident started, so it is
detected and alerted even though it is never deleted automatically.

`20` also covers the two cases that used to look healthy: a configured target
that does not exist (`reason=missing_required_target`) and a host with no target
at all (`reason=no_targets`). The monitor never substitutes `/` for a missing
build root, because that reported a lost target as an ordinary filesystem.

Targets are classified in two lists. `STORAGE_TARGETS` are required: absent
means failure. `STORAGE_OPTIONAL_TARGETS` are measured when present and their
absence is normal. Build output on the SSD is discovered only when that device
is genuinely mounted - an exact mount-point match in `/proc/self/mountinfo`
plus a device id different from `/` - so a plain directory left behind by a
lost mount is reported rather than counted.

## 5. Temporary files

- pytest: use an explicit `--basetemp` under the canonical area, with a trap
  that removes it. Do not let pytest allocate unbounded into `$TMPDIR`.
- Evidence corpora: **reference** `/var/lib/turnstone/artifacts/...` in place.
  Do not copy it into a fresh `mktemp -d` per run; that produced 263 identical
  copies of the same corpus (3.4 GiB).
- Never place a SQLite database (or its `-wal`/`-shm`) in a temporary
  directory. The duplicate evidence copies each carried a 4 MB WAL.
- `/var/tmp` is scratch. Nothing durable may live there.

## 6. Known limitation: detection, not prevention

A session **can** still run `cargo build` directly. That has been tested, not
assumed:

```bash
CARGO_TARGET_DIR=/var/tmp/whatever cargo build    # no admission, no accounting
```

It is *detected* — the monitor reports an unexpected build root and exits 10 —
but not *prevented*. Enforcement would require one of:

1. `sy-build` on the default `PATH` for every account that builds, **and** a
   policy that direct `cargo` is a defect (weak — PATH is advisory).
2. A `cargo` shim earlier on `PATH` that execs the wrapper (bypassed by
   absolute paths and by setting `PATH`).
3. Filesystem permissions that deny write access to any target dir other than
   the canonical one (strong, but prevents legitimate out-of-tree builds and
   needs root).
4. Discretionary access control (AppArmor/SELinux profile) restricting write
   paths for the build account (strongest; needs root and a policy).

Until one of those is in place, treat "no local build" as a **team convention
with monitoring**, and say so plainly rather than claiming enforcement. The
retired `campaign` command strengthens the convention — it fails closed instead
of building — but it cannot stop a caller that bypasses it entirely.

## 7. Detection and alerting

`storage-detect.sh` covers what a disk-usage check cannot see: a `cargo`
process running on this host at all, a `CARGO_TARGET_DIR` that is not the
canonical one, an in-tree `target/` directory, abandoned build output, and
growth since the previous sample. It reads `/proc/PID/environ` only for own-uid
processes.

Because local builds are retired, "a `cargo` process on this host" is now the
finding itself rather than a matter of which parent started it. The detection
rule is unchanged in form — a compiler observed outside the sanctioned path is
reported — but the sanctioned path is off-host, so any local compile is the
exception worth reporting.

`storage-daily.sh` produces the daily summary and runs the detection sweep as
part of its own execution, so one scheduled job covers both.

`storage-alert.sh` alerts on **transitions**, not levels: entering a worse
state, a bounded reminder while still in it, and recovery. A level-triggered
alert on a 4-hourly job fires six times a day for an unchanged condition, which
is how an alert channel stops being read.

No notification channel is configured on this host. Without
`STORAGE_ALERT_CMD`, alerts are appended to `storage-alerts.queue` and are not
sent anywhere. `STORAGE_ALERT_CMD` is invoked with the message on stdin; it must
be a simple command with arguments (it is not shell-evaluated, so redirection
operators are not interpreted). A failing dispatcher falls back to the queue so
an alert is never lost.

### Schedules

| Job | Schedule (local, Asia/Bangkok) | Mode |
|---|---|---|
| `storage-monitor.sh` | `17 */4 * * *` | read-only |
| `storage-prune.sh --explain` | `37 4 * * *` | dry run |
| `storage-daily.sh` | `17 5 * * *` | read-only |
| `storage-sample.sh` | `*/15 * * * *` | read-only |

Destructive pruning is not scheduled and requires `--apply --confirm`.

### The 15-minute sampler

One `df` call per run - no recursive scan, because `du` over multi-GiB trees
every 15 minutes would itself become the load the sampler exists to notice. It
takes no build lock, runs no cargo, and writes only its own sample log and the
shared event log, so it cannot interfere with the four-hour monitor, the daily
summary, or a build campaign.

It records timestamp, capacity, used, available, utilisation, the delta since
the previous sample, and the growth rate. Alerts are transitions with a
cooldown: 70/85/92% escalation fires once, a sustained condition reminds every
6 hours, and recovery fires once. Growth of 5 GiB or more between two samples
fires immediately and then at most once per hour. Measurement failure is
recorded every time but only alerts after two consecutive failures, so a single
transient blip does not page anyone.
