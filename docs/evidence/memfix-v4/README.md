# memfix-v4 — Turnstone memory-contract v2 activation (trusted-bootstrap form)

Owner review gates: turnstone PR #32 comments 7676441936 and 7677237972. NOT INSTALLED. This
package supersedes staged-v3 and answers the v3 disposition: the installer no longer normalizes
staging during execution; a root-owned bootstrap establishes the protected copy and pins every
hash BEFORE any installer runs.

## Package contents (this directory, service-account-owned for review; the bootstrap copies it)

| file | sha256 |
|---|---|
| `bootstrap-memfix.sh` | `73d095b048ba7af7020f216ee4a9c7f312ee7e874eb8db279d24e02659becae3` |
| `apply-memfix-v4.sh` | `4886b5069abc22fb8ad66d7cc7c1d9775790fbe0eb041862e774f22042dfc4da` |
| `MANIFEST.sha256` | `61a0a3d4ab9b861a9fba8cbd65cae2f40630ca86ebf0d1cbd80735a973478187` |
| `payload/turnstone/core/session_5776.py` | `253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb` |
| `payload/turnstone/core/session_bd249.py` | `0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6` |
| `payload/turnstone/core/lowering.py` | `bfd345e7799643f1a916f9201d14c4539245a6bfb28d08718a56a1f2d7ab337e` |
| `payload/turnstone/tools/memory.json` | `f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab` |

Review aids in this directory: `slotA-session.diff` (5776 baseline → patched, 123 lines),
`slotB-session.diff` (bd249 baseline → patched, includes the preserved `_preserve_split_index`
changes), `lowering.diff`, `memory-json.diff`, `slotAB-patched.diff` (the two slots' patches
differ only by the split-index hunks — slot B lineage preserved).

## Trust model (answers 7677237972)

1. `bootstrap-memfix.sh` runs as root. It FIRST verifies the source tree against the pinned
   hashes above (hardcoded in the script, independently re-derivable).
2. It refuses a read-only root fs (prints the exact operator remount command; never remounts).
3. It copies payload + installer into `/srv/turnstone/memfix-v3-<UTC>/` — root:root, dirs 0700,
   files 0640, no symlinks, service account cannot read or write it.
4. It RE-verifies every copied byte against the pins, plus `sha256sum --check --strict` of the
   manifest, inside the protected copy.
5. Only then does it exec `apply-memfix-v4.sh --dest <protected copy>` from there.
6. The installer itself: refuses if the staging tree is not root:root / not service-writable
   (trusted-bootstrap contract enforced at execution time), runs the payload manifest check
   (cd-anchored), baseline CAS on all six live files in both slots, byte-exact hash-verified
   backup outside the slots (`../backup-v3/<UTC>/`, root 0700/0640), atomic same-directory
   rename swaps, post-swap verify of all six files with auto-restore on any mismatch, restarts
   only the six units with health readback (auto-restore if any unit unhealthy), writes
   ROLLBACK.txt. Mount policy: default refuses on ro; `--rw-self` remounts and MANDATORILY
   restores `remount,ro` on every exit path via EXIT trap.

## Exact remaining owner action (after independent review; one privileged operation)

```bash
mount -o remount,rw /
bash /var/lib/turnstone/evidence/2026-12-13-memory-repair/staged-v4/bootstrap-memfix.sh
mount -o remount,ro /      # restore original policy after the bootstrap reports success
```

(the bootstrap verifies pins → builds the root-only copy → re-verifies → runs the installer;
 the installer handles CAS, backup, swap, verify, restart, health, rollback record)

## Rehearsal (byte-exact replica incl. the bootstrap copy step, 2026-12-13)

- full flow: source pins verified → protected copy created → copy re-verified → installer ran
  from the copy → both slots patched (6/6 hashes verified) → INSTALL COMPLETE
- trusted-bootstrap enforcement proven: a staging tree NOT root-owned is REFUSED by the
  installer even after a copy step (the rehearsal uid-102 chown failure triggered exactly this refusal)
- drift refusal: tampered live slot → REFUSED before any write
- tampered payload → REFUSED at source-pin verification
- rollback record written with exact commands and expected hashes
- real slots and real units verified untouched after rehearsal

## Post-activation verification (bounded)

one well-formed agent-generated memory save → exact get readback → retrieval from a fresh
session → safe-refusal shape of a malformed call (containment evidence; #35 origin coordination
continues if the provider still emits fused keys) → both slots hash-readback → six units healthy.
