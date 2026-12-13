# memfix-v4-final — v2 memory contract activation package (FINAL)

Resolves the four concrete findings of the independent byte review
(PR#32 comment 7678693007). No new installer architecture; same slot-swap
design, hardened. Supersedes `staged-v4/`.

## Byte table (independently verifiable)

| File | sha256 |
|---|---|
| owner-activate-memfix-v4-final.sh | `d1accd358a9ef95339bf2d893c340559eda73d3bac1eaae47589e469245b3df7` |
| apply-memfix-v4-final.sh | `45f6f16677c0c7a0768c94afa4534908db0ad1a2d030b3f0c4ab5ee16bca4080` |
| payload/turnstone/core/session_5776.py | `253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb` |
| payload/turnstone/core/session_bd249.py | `0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6` |
| payload/turnstone/core/lowering.py | `ccaead676c45714d1957b222806c9ba44a12a138bd834f83e5b482e24b686ffb` |
| payload/turnstone/tools/memory.json | `f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab` |

Full package manifest: `MANIFEST.sha256` (verify with
`sha256sum --check --strict MANIFEST.sha256`).

## Finding resolution

1. **Untrusted root entrypoint** — `owner-activate-memfix-v4-final.sh` enforces
   the trusted flow: refuses to run from a service-writable or group/world-
   writable directory, checks ancestor ownership and symlink-free self-path,
   copies the payload into a fresh root-only `mktemp` staging dir under
   `/srv/turnstone`, re-verifies every byte there against the manifest, and
   only then execs the installer. The installer independently refuses a
   staging tree the service account can write.
2. **Cleanup guarantees** — the installer's `--rw-self` cleanup path returns
   exit 5 when `remount,ro` fails or the readback still shows `rw`; the
   readback is a positive check of `/proc/mounts`. The non-self path tests
   slot writability before proceeding (and only relies on the operator's
   mount window). Backup root is a fresh exclusive `mktemp -d` under
   `/srv/turnstone` (root-controlled, non-predictable), and the writability
   requirement is proven by an actual write into slot A, not only `/srv`.
3. **Relocation claim** — the bootstrap supports exactly one payload source:
   the default evidence path hardcoded in the wrapper. No `SRC` override is
   offered; the install claim is restricted to the default path and says so
   in the header.
4. **Pins reconciled** — all six pins below are freshly measured from this
   package's bytes. The payload lowering (`ccaead67…`) is the slot-baseline
   lowering (`9cd24cef…`) plus the null-gate dead-code removal; behavior was
   proven identical across an 8-case battery (incl. null-field and
   guarded-re-append cases) with `/opt/turnstone-venv-v194/bin/python`.
   It is NOT the repo-branch lowering from `2473df30`.

## Baselines (deployed, CAS-enforced before any swap)

| Live file | sha256 |
|---|---|
| slot A `turnstone/core/session.py` | `94572c1dc108b2426ad9d6ddb9eb69f3dc044e93d204b6c73e6430fb423570b1` |
| slot B `turnstone/core/session.py` | `48ef9307a84141fab64fc4191cd2e21c1e6b500010c5e511ef5cd11fe36afc42` |
| both slots `turnstone/core/lowering.py` | `9cd24cef24882b85b3c9d8411694f4a22c709a8af8145dec186499523934421f` |
| both slots `turnstone/tools/memory.json` | `b0dfeaa7022b35331c4ac43322d8bb2d2f1756f9a993ee13e2749c10130f0062` |

Slots:
- A `/opt/turnstone-overlays/turnstone-v1.9.4-dec12-5776e0453a8cab67` (server, console, node@2, node@4)
- B `/opt/turnstone-overlays/turnstone-v1.9.4-dec12-bd249efb662dca89` (node@3, node@5)

## Owner activation procedure (three steps, two commands)

```bash
# STEP 1 — copy the wrapper OUT of the service-owned evidence dir into a root-only dir
sudo install -m 700 -o root -g root \
  /var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final/owner-activate-memfix-v4-final.sh \
  /root/owner-activate-memfix-v4-final.sh

# STEP 2 — independently verify the copied wrapper before executing it (primary control)
sha256sum /root/owner-activate-memfix-v4-final.sh
# must print: d1accd358a9ef95339bf2d893c340559eda73d3bac1eaae47589e469245b3df7

# STEP 3 — run it (self-remounts rw, verifies baselines, swaps, restarts, self-remounts ro)
sudo /root/owner-activate-memfix-v4-final.sh
```

The installer prints every gate as it passes; on any refusal it exits non-zero
BEFORE touching live files. On a mid-transaction failure it auto-restores the
baseline (all six hashes verified) and recycles units; if restoration itself
fails it exits 3 and points at the pre-written rollback record.

## Rollback

A rollback record with exact commands and expected hashes is written to
`$BACKUP/ROLLBACK.txt` (a fresh `mktemp -d` under `/srv/turnstone`,
path printed by the installer) **before the first swap**. The completion
stamp is appended only after all six units are verified healthy.

## Verification already performed offline

- `bash -n` clean on both scripts.
- Payload manifest self-check passes (`sha256sum --check --strict`).
- lowering behavior battery: 8/8 identical to pre-edit baseline (null gate,
  non-string, re-append, allowed-field matrix), AST parse OK.
- session payloads are the slot-matched patched files already qualified in
  `staged-v4` (hashes unchanged from that qualification).
- NOT yet exercised against the live host: activation is an owner-run step.

---

## REV B - operator-managed activation procedure (supersedes the 3-step procedure above)

Per owner review 7678908953: rev-A's advertised command was BLOCKED (exec forwarded
`--dest` only - the installer would refuse on a read-only root fs instead of opening the
window; and the copy was verified against the mutable copied manifest with no independent
anchor). Rev B adds ONE operator-managed wrapper (`memfix-activate-revB.sh`) and changes
NOTHING else: installer `45f6f166…` and all four payload bytes are byte-identical.

What rev B enforces, in order:

1. Root-only execution; every ancestor of the source package root-owned and symlink-free.
2. The six published bytes verified against INDEPENDENT inline SHA-256 pins (below) on the
   service-owned source - before any copy.
3. Exact file set: exactly 8 entries, every member a regular file, no symlinks, no extras.
4. `/srv/turnstone` writability reconciled BEFORE any mount change.
5. Fresh exclusive root-only staging copy under `/srv/turnstone` (mktemp, 0700), re-pinned,
   file-set re-checked - all BEFORE the mount window.
6. `ROLLBACK-RECOVERY.txt` written into staging: interruption recovery is EXPLICIT MANUAL
   procedure; no auto-rerun claim. The installer's transaction marker makes a re-run REFUSE
   (no double-apply), never silently recover.
7. Actual slot-parent writability proven by real writes into BOTH slots; only then
   `mount -o remount,rw /` (operator-authorized by running the wrapper).
8. Existing installer executed with `--rw-self --dest` BOTH forwarded, default-path contract
   intact.
9. Mandatory cleanup on EXIT/INT/TERM: `remount,ro`, then POSITIVE `/proc/mounts` readback -
   non-zero rc (5) and an explicit operator instruction if restoration fails or still reads rw.

### Rev B pins (verify independently - these match the manifest and the PR#32 table)

| File | sha256 |
|---|---|
| memfix-activate-revB.sh | `311e5f49a2566f112ddb8a647ebd3d881b29212c0167c7f8a8e5a2e1029a5ee0` |
| apply-memfix-v4-final.sh | `45f6f16677c0c7a0768c94afa4534908db0ad1a2d030b3f0c4ab5ee16bca4080` (unchanged) |
| payload lowering.py | `ccaead676c45714d1957b222806c9ba44a12a138bd834f83e5b482e24b686ffb` (unchanged) |
| payload session_5776.py | `253f220db6a5d4d7db2e6b655f387d8a81fb4a37a39c3dabbc58d4ddfa206bcb` (unchanged) |
| payload session_bd249.py | `0cca9786051811b3765b2087448bcea37d22cf8d34c0d725fa7a464cad1ca3a6` (unchanged) |
| payload memory.json | `f5c172747e8855ef4c5e05b21ce3312b43f85cf65d97ac82f41e0dd0f797e0ab` (unchanged) |
| MANIFEST.sha256 | `29cf2917aa3c50f275c35454f1620a81534ee2090fdb26d9f13d30824936c988` (now 7 entries) |

### Operator procedure (two commands)

```bash
# 1. independently verify the wrapper you are about to run
sha256sum /var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final/memfix-activate-revB.sh
#    must print: 311e5f49a2566f112ddb8a647ebd3d881b29212c0167c7f8a8e5a2e1029a5ee0

# 2. run it (operator-managed RW window; never executes a service-owned script -
#    it runs its own root-only staging copy)
sudo /var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final/memfix-activate-revB.sh
```

The wrapper is safe to copy to a root-only dir first (recommended); it refuses to run from a
non-root-owned location. The rev-A three-step procedure is WITHDRAWN.

### Interruption semantics (explicit, no auto-recovery claim)

- Mid-swap kill → transaction marker remains → any re-run REFUSES.
- Recovery = follow `$BACKUP/ROLLBACK.txt` (printed by the installer) or the staged
  `ROLLBACK-RECOVERY.txt`, verify all six baseline hashes, restart the six units, verify
  active. This is a manual operator procedure by design.

### Restart-window coordination

Six units recycle: turnstone-server, turnstone-console, turnstone-node@{2,3,4,5}. All six
were active since 2026-12-13 21:32:17 +07 at package time. Coordinate the window with the
other active Turnstone workstreams before running; the owner executes the wrapper in the
agreed idle window.

Offline rehearsal battery (wrapper gate logic, no mount ops, no installer exec):
intact package pins PASS; tampered payload REFUSED; symlinked member DETECTED; extra file
DETECTED. `bash -n` clean on both scripts.
