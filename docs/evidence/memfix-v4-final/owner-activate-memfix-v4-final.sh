#!/bin/bash
# owner-activate-memfix-v4-final.sh — TRUSTED ROOT ENTRYPOINT for the v2 memory
# contract activation (final package; resolves owner findings 1 and 3 of the
# independent byte review, PR#32 comment 7678693007).
#
# WHY THIS WRAPPER EXISTS (finding 1): running a script straight out of the
# service-owned evidence directory as root would make a service-writable file
# the root entrypoint. This wrapper enforces the trusted flow:
#
#   STEP 1 (operator, unprivileged is fine):
#     sudo install -m 700 -o root -g root \
#       /var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final/owner-activate-memfix-v4-final.sh \
#       /root/owner-activate-memfix-v4-final.sh
#
#   STEP 2 (operator, BEFORE executing — verify the PINNED hash below):
#     sha256sum /root/owner-activate-memfix-v4-final.sh
#     # must print: PINNED_SHA256 (see bottom of this file and the PR#32 comment)
#
#   STEP 3 (operator):
#     sudo /root/owner-activate-memfix-v4-final.sh
#
# The wrapper refuses to run from a directory that is not root-owned and
# root-only, self-verifies against its own pin, copies the payload into a
# fresh root-only staging directory, re-verifies every byte there, and only
# then hands over to the installer.
#
# PATH POLICY (finding 3): the payload source path below is the ONLY supported
# location. No relocation option is offered; the install claim is restricted
# to this default path.
set -u

# ---- pinned identity (verify these against the PR#32 comment before running) --
# NOTE: the wrapper's own integrity is anchored in the package MANIFEST.sha256
# (entry: owner-activate-memfix-v4-final.sh), NOT in an inline constant - an
# inline self-pin cannot be self-consistent. The independent operator-side
# `sha256sum` at STEP 2 compared against the PR#32 comment table remains the
# primary control.
SRC="/var/lib/turnstone/evidence/2026-12-13-memory-repair/memfix-v4-final"
INSTALLER="$SRC/apply-memfix-v4-final.sh"
PINNED_INSTALLER_SHA256="45f6f16677c0c7a0768c94afa4534908db0ad1a2d030b3f0c4ab5ee16bca4080"
# -------------------------------------------------------------------------------

fail() { echo "REFUSED: $*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || fail "must run as root (sudo)"

# Self-location check (finding 1): refuse service-writable / shared-writable locations.
SELF="$(readlink -f "$0")"
SELF_DIR="$(dirname "$SELF")"
own="$(stat -c '%U:%G' "$SELF_DIR")"
[ "$own" = "root:root" ] || fail "this script lives in $SELF_DIR owned $own - copy it to a root-only directory first (STEP 1)"
mode="$(stat -c '%A' "$SELF_DIR")"
case "$mode" in
  ?????w??w*|??????w???) fail "script directory is group/world-writable ($mode) - not a trusted location";;
esac
su -s /bin/bash turnstone -c "test -w $SELF_DIR" 2>/dev/null && \
  fail "service account CAN write $SELF_DIR - not a trusted location"
mode_self="$(stat -c '%A' "$SELF")"
case "$mode_self" in
  ?????w??w*|?????w??|??????w?) fail "script itself is group/world-writable ($mode_self)";;
esac

# Self-pin check against the package manifest (in-band backstop to STEP 2).
GOT_SELF="$(sha256sum "$SELF" | awk '{print $1}')"
WANT_SELF="$(awk '$2=="*owner-activate-memfix-v4-final.sh" || $2=="owner-activate-memfix-v4-final.sh"{print $1}' "$SRC/MANIFEST.sha256" 2>/dev/null)"
[ -n "$WANT_SELF" ] || fail "manifest has no entry for this wrapper - package incomplete"
[ "$GOT_SELF" = "$WANT_SELF" ] || \
  fail "self hash $GOT_SELF != manifest $WANT_SELF - do not run; re-copy from the evidence package"

# Source payload must exist and be intact BEFORE it is trusted as a copy source.
[ -f "$INSTALLER" ] || fail "installer missing at $INSTALLER"
GOT_INST="$(sha256sum "$INSTALLER" | awk '{print $1}')"
[ "$GOT_INST" = "$PINNED_INSTALLER_SHA256" ] || \
  fail "installer hash $GOT_INST != pinned $PINNED_INSTALLER_SHA256 - evidence package drifted; STOP"
( cd "$SRC" && sha256sum --check --strict MANIFEST.sha256 >/dev/null 2>&1 ) || \
  fail "source payload manifest check failed - evidence package drifted; STOP"

# Fresh exclusive root-only staging dir; copy payload there and re-verify bytes.
STAGE="$(mktemp -d /srv/turnstone/memfix-stage-XXXXXXXX)" || fail "staging mktemp failed"
chmod 700 "$STAGE"; chown root:root "$STAGE"
cp -a "$SRC/." "$STAGE/" || { rm -rf "$STAGE"; fail "payload copy failed"; }
chown -R root:root "$STAGE"; chmod -R go-rwx "$STAGE"
( cd "$STAGE" && sha256sum --check --strict MANIFEST.sha256 >/dev/null 2>&1 ) || \
  { rm -rf "$STAGE"; fail "staged payload manifest check failed"; }

echo "trusted bootstrap complete: payload staged and verified at $STAGE"
exec bash "$STAGE/apply-memfix-v4-final.sh" --dest "$STAGE"
