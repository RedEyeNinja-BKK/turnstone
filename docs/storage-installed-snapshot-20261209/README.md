# Installed storage controller — exact snapshot, 2026-12-09

Source-preservation snapshot. `installed/` holds the **exact bytes** that were
running at `/var/lib/turnstone/bin/` on turnstone-vm on 2026-12-09, together with
the authoritative hash and permission manifest. Nothing here is a rewrite, a
reconstruction or a redaction.

This exists because three of the seven installed scripts have no committed source
anywhere in this repository, and the earlier receipt
([`../storage-install-receipt-20261209.md`](../storage-install-receipt-20261209.md))
documents that gap without preserving the bytes. Documentation of a missing
source is not preservation of it; this directory is.

## Contents

| File | Purpose |
|---|---|
| `installed/*.sh` | The seven scripts, byte-for-byte as installed |
| `MANIFEST.sha256` | Strict `sha256sum -c` manifest over `installed/` |
| `MODES.tsv` | Authoritative mode and byte size per file |
| `README.md` | This file |

## Why there are two manifests

Git records only the executable bit. It cannot distinguish `0555` from `0755`, so
the tree alone cannot reproduce the installed permissions. `MANIFEST.sha256`
covers content and is directly consumable by `sha256sum -c`; `MODES.tsv` carries
the permission that git drops.

## Verify

From this directory:

```sh
sha256sum -c MANIFEST.sha256
```

Every line must report `OK`. Then compare the mode column against the live host:

```sh
awk '!/^#/{print $1, $3}' MODES.tsv | while read -r mode file; do
  printf '%s  %s\n' "$mode" "$file"
done
```

## Restore

`installed/` is a source snapshot, not an installer. It writes nothing and is not
wired into any deployment path.

```sh
dest=/var/lib/turnstone/bin
for f in installed/*.sh; do
  name=$(basename "$f")
  mode=$(awk -v n="$name" '$3 == n {print $1}' MODES.tsv)
  cp -- "$f" "$dest/$name"
  chmod "$mode" "$dest/$name"
done
```

Reapply the mode, not just the bytes: three of the seven are `0555` and four are
`0755` as installed. A restore that leaves them all `0755` has not reproduced the
installed generation.

## Provenance of each file

Four of the seven correspond to committed source; three do not.

| File | SHA-256 | Mode | Provenance |
|---|---|---|---|
| `storage-policy.sh` | `7e07f0cf…b53ce5a` | 0755 | **no committed source** — host-local |
| `storage-prune.sh` | `468755c2…cfe4cc` | 0755 | **no committed source** — host-local |
| `storage-daily.sh` | `81012fd6…51be134` | 0555 | **no committed source** — host-local |
| `storage-detect.sh` | `ab424762…dba763` | 0555 | identical to `7af044c4` |
| `storage-alert.sh` | `0de38d3f…8399595` | 0555 | identical to `7af044c4` |
| `storage-monitor.sh` | `cdb238b0…a8fbd24` | 0755 | `c88b3401`, ancestor of `7af044c4` |
| `storage-sample.sh` | `1c89497c…07c3fc` | 0755 | `a229cc0b`, ancestor of `7af044c4` |

"Host-local" was established by materialising every `tools/storage/storage-*.sh`
blob on every ref in two independent clones (30 and 35 blobs) and comparing
SHA-256 — not by path lookup. The nearest committed sources are the tip contents
`50afe848` / `ff6b4a3a` / `93382ffb`; the nearest on-disk sources are the staged
tree `storage-generation-20261209T0400Z`.

## What this snapshot is not

- **It is not a test certification.** The branch test suites encode the older
  contract and fail against this generation (15 failures: 7 + 8). See the
  correspondence receipt. Those failures remain; this snapshot does not resolve
  them and is not evidence that they pass.
- **It is not the branch tree.** It is the installed generation, which differs.
- **It is not deployed or wired.** Nothing references this directory. The live
  files were not modified in producing it.
- **It carries no secrets.** Reviewed before publication: no tokens, keys,
  credentials, embedded-credential URLs, email addresses, IP addresses or FQDNs.
  The only host-specific values are `/var/lib/turnstone/...` paths already
  published throughout `tools/storage/` and `docs/storage-discipline.md`.

## Known limitations of this generation

Recorded as deferred, not fixed here:

- A `local-build` host with no target exits `rc=1` rather than the documented
  `20`, and prints nothing, because `storage_anchor` returning 1 aborts
  `storage-monitor.sh` under `set -Eeuo pipefail` before its own
  `cannot_measure` / `no_targets` diagnostic.
- `storage-daily.sh` counts `level=error` across the whole retained log with no
  window, so it reports `health=ERROR` permanently while nothing consumes the
  exit code. All observed errors are test-fixture writes.
- Alert delivery is queue-only by design, with no dispatcher. This is intentional.
