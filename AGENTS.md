# Agent instructions

Operational contract for any agent session working in this repository or on
this host. Normative, not advisory.

## Builds

- Heavy local Cargo builds are retired. Use the existing guarded direct-build
  controller with an owner-authorized run:
  `/var/lib/turnstone/ci/controller-agent-stack/ci/tools/direct_build_controller.py`.
  The controller is coordinator-side — it runs on this host and reaches
  Docker-VM over the Dockhand seam. `/srv/ci` is Docker-VM storage (inbox,
  sources, reports) and holds no controller.
  Do not create a new local build environment or a new orchestration layer.
- The controller is admitted by **both** `CONTROLLER_REVISION` and
  `CONTROLLER_SHA256` in `tools/storage/sy-build`. The revision says which tree
  the bytes belong to; the digest says which bytes run. The operational
  checkout is expected to be dirty (the adapter appends to
  `ci/usage/direct_attempts.jsonl`), so the digest is what makes that safe.
  Bump both together.
- The installed `/var/lib/turnstone/bin/sy-build` now refuses `campaign`
  invocations with exit 64. `/var/lib/turnstone/build-disk/build-env.sh` refuses
  `--`, `--env`, and `-- CMD` with exit 64. These failures are intentional and
  name the supported centralized path.
- `sy-build status` and `build-env.sh --check` are read-only visibility tools.
  They must not be treated as authorization to start a heavy local campaign.
- **Never** set `CARGO_TARGET_DIR` to an ad-hoc path. A per-session directory
  under `/var/tmp` is the mechanism that produced 43 GiB of duplicate debug
  output in five days. Local test overrides are not a production build path.
- Do not run `cargo` directly for heavy engineering work. It bypasses the shared
  admission and resource controls and will be flagged as an unexpected build
  root.

## Cross-workstream coordination

- Turnstone may communicate with other existing Turnstone workstreams to
  coordinate shared infrastructure, operational dependencies, resource
  contention, policy changes and safe transitions. Use existing supported
  coordination mechanisms only.
- Coordination permits authorized operational metadata reads, narrowly scoped
  infrastructure notifications, updated runbooks and invocation paths,
  acknowledgement requests, negotiation of safe transition points, and shared
  resource coordination. It does not permit reading unrelated private
  conversation content, controlling another workstream's pending actions or
  objective, interrupting live probes, or expanding security, credential,
  deployment or spending authority.
- Record sent, delivered, acknowledged and adopted as distinct states. Never
  claim acknowledgement or adoption without evidence from the other workstream.

## Temporary files

- Put build and test scratch under `/var/lib/turnstone/`, never `/var/tmp`,
  unless the wrapper owns the cleanup.
- `/var/tmp` is scratch: nothing durable may be written there, and anything
  found there may be reclaimed.
- Do not copy the S6 evidence corpus. Reference
  `/var/lib/turnstone/artifacts/shadow-sensor-recovery-20261017/` in place.
- Never place a SQLite database or its `-wal`/`-shm` in a temp directory.

## Cleanup

- Clean your own campaign's dev output when the campaign ends.
- Do not delete another session's output, and do not run filesystem cleanup
  unless the task explicitly authorises it.
- `storage-prune.sh` needs `--apply --confirm`. Never pass `--confirm` to
  "tidy up".

## Storage checks before expensive work

```bash
/var/lib/turnstone/bin/sy-build status
```

Reports target size, filesystem usage, free space, whether a build is running,
and whether the lock is held. If it says a campaign would be refused, it would
be refused.

## Secrets

Never write credentials, tokens, private keys, database contents, or live
operator conversation identifiers into the repository, a commit message, a PR
body, or a log file that is published. Use placeholders with the same shape.
