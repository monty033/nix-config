#!/usr/bin/env bash
# Retire the pm-vm-cloud Incus host: take away the trust it was given, log it out of the
# tailnet, and say when the Linode is safe to delete.
#
# pm-vm-cloud is an ephemeral node (hosts/phillymasters/README.md): its tailnet identity is
# meant to die with the machine. Two things outside the machine keep it alive instead. The
# control host has an Incus remote named pm-vm-cloud, and the tailnet has a record with that
# name. A record that is not logged out before the Linode goes outlives it, keeps the name,
# and makes the next install join as pm-vm-cloud-1 — which breaks the trust, because the
# remote is added by name. This script does the two clean-up steps in the order that matters,
# then checks that the name is actually free again.
#
# Usage:
#   scripts/phillymasters/retire-cloud-host.sh \
#     --target root@pm-vm-cloud --confirm pm-vm-cloud \
#     [--control pm-vm-home] [--preflight-only]
#
#   --target root@<host>   the machine being retired, reached as root over ssh: its tailnet
#                          name, or an address if the name no longer resolves. It must call
#                          itself pm-vm-cloud; logging out the wrong machine would take the
#                          pool's host off the tailnet
#   --confirm pm-vm-cloud  the word that agrees to retire it. Nothing is changed unless it
#                          matches exactly
#   --control pm-vm-home   the host that holds the pool's Incus remote, the same host
#                          move-pool.sh calls --control. Its pm-vm-cloud remote is removed
#   --preflight-only       run the read-only checks and stop. Changes nothing anywhere
#
# What it does, in order:
#   1. preflight — read-only: the target answers ssh and is called pm-vm-cloud, Incus there
#      has no instance on it (the pool or anything else has to be moved off first, with
#      move-pool.sh), and the control host answers ssh. Whether there is a remote to remove
#      and a tailnet session to end is reported and not treated as a failure: both may
#      already be gone.
#   2. trust     — remove the pm-vm-cloud Incus remote on the control host
#   3. logout    — `tailscale logout` on the target
#   4. wait      — poll hermes's tailnet until no pm-vm-cloud* record is left, up to 2 minutes
#
# The order is the README's: move the pool home, retire the cloud host, delete the Linode.
# Deleting the Linode first is what leaves the record behind.
#
# What it does not do: delete the Linode, or remove a record from the Tailscale admin console.
# Tailscale drops a logged-out ephemeral node at once (measured: under a second). A record
# that is still there after two minutes was not logged out before its machine went, or is not
# ephemeral, and has to be removed by hand at https://login.tailscale.com/admin/machines.
#
# Exit status: 0 retired and no pm-vm-cloud record left; 1 failed, or the record still
# lingers (the rest is done); 2 usage.
set -euo pipefail

# A scheduler's PATH is not a user's PATH; hermes carries ssh and coreutils in the system
# profile. Put it first rather than trusting the caller.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

# Overridable only so a test can stand in for ssh and for the tailnet.
SSH=${SSH:-ssh}
TAILSCALE=${TAILSCALE:-tailscale}

# The name that may be retired, and the longest the tailnet gets to drop the record.
# The wait is overridable only so a test can shorten it.
EXPECT_CONFIRM=pm-vm-cloud
WAIT_TIMEOUT=${WAIT_TIMEOUT:-120}

TARGET=""
CONFIRM=""
CONTROL="pm-vm-home"
PREFLIGHT_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --target) [ $# -ge 2 ] || { echo "retire-cloud-host: --target needs a value" >&2; exit 2; }; TARGET="$2"; shift 2 ;;
    --confirm) [ $# -ge 2 ] || { echo "retire-cloud-host: --confirm needs a value" >&2; exit 2; }; CONFIRM="$2"; shift 2 ;;
    --control) [ $# -ge 2 ] || { echo "retire-cloud-host: --control needs a value" >&2; exit 2; }; CONTROL="$2"; shift 2 ;;
    --preflight-only) PREFLIGHT_ONLY=1; shift ;;
    -h|--help) sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "retire-cloud-host: unknown argument $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
# die says what state the machine is in, because a half-retired host is a state the next
# person has to know about.
die() { printf '\nretire-cloud-host: %s\n' "$*" >&2; printf '   phase stopped after %ss\n' "$((SECONDS - PHASE_T0))" >&2; exit 1; }

PHASE_T0=0
now_ns() { date +%s%N; }
ms_since() { echo $((($(now_ns) - $1) / 1000000)); }

# Per-step times, printed as each step ends and again in the summary.
TIMINGS=()
note_time() {
  local line
  line=$(printf '%-22s %6d ms' "$1" "$2")
  TIMINGS+=("$line")
  printf '%s\n' "$line"
}

[ -n "$TARGET" ] || { echo "retire-cloud-host: --target is required, e.g. --target root@pm-vm-cloud" >&2; exit 2; }
case "$TARGET" in
  root@*) ;;
  *) echo "retire-cloud-host: --target must be root@<address>; this script connects as root" >&2; exit 2 ;;
esac
DEST_ADDR=${TARGET#root@}

# The control host is interpolated into remote scripts, so keep it to a host name.
case "$CONTROL" in
  ""|*[!A-Za-z0-9.-]*) echo "retire-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac
case "$CONTROL" in
  [A-Za-z0-9]*) ;;
  *) echo "retire-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac

# The confirmation is the last moment nothing has happened. A wrong or missing word stops it
# before any machine is touched.
if [ -z "$CONFIRM" ]; then
  echo "retire-cloud-host: --confirm $EXPECT_CONFIRM is required: it is the only thing that says this machine may be retired" >&2
  exit 2
fi
if [ "$CONFIRM" != "$EXPECT_CONFIRM" ]; then
  echo "retire-cloud-host: --confirm names '$CONFIRM', not '$EXPECT_CONFIRM'; refusing, nothing was changed" >&2
  exit 2
fi

# Retiring the control host itself would remove the very remote the pool is run through, and
# the machine that keeps the pool off-season is not this script's to take off the tailnet.
if [ "$DEST_ADDR" = "$CONTROL" ]; then
  echo "retire-cloud-host: --target is the control host $CONTROL; that is the machine that keeps the pool, not the one retired. Nothing was changed." >&2
  exit 1
fi

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

# Remote commands go over stdin and run under bash: root's login shell on the pool hosts is
# fish, and these are scripts, not single commands.
remote() { "$SSH" "${SSH_OPTS[@]}" "$TARGET" bash -s; }
on_control() { "$SSH" "${SSH_OPTS[@]}" "root@$CONTROL" bash -s; }

# ---------------------------------------------------------------------------------------
# Phase 1: preflight. Read-only: nothing on the target, the control host or the tailnet is
# changed by any step here. --preflight-only stops at the end of this phase.
# ---------------------------------------------------------------------------------------

phase_begin() { say "$*"; PHASE_T0=$SECONDS; }
phase_end() { printf '   took %ss\n' "$((SECONDS - PHASE_T0))"; }

phase_begin "Preflight"
echo "   read-only: no step in this phase changes anything on any machine"
SCRIPT_START_NS=$(now_ns)

if ! remote <<'R' >/dev/null 2>&1
true
R
then
  die "cannot ssh to $TARGET; nothing was changed"
fi
ok "ssh to $TARGET works"

remote_hostname=$(remote <<'R' || true
hostname
R
)
if [ "$remote_hostname" != "$EXPECT_CONFIRM" ]; then
  die "$TARGET calls itself '${remote_hostname:-nothing}', not '$EXPECT_CONFIRM'; logging out the wrong machine would take the pool's host off the tailnet. Nothing was changed"
fi
ok "$TARGET calls itself $EXPECT_CONFIRM"

if ! remote <<'R' >/dev/null 2>&1
incus info >/dev/null 2>&1
R
then
  die "Incus does not answer on $TARGET, so its instances cannot be checked; refusing rather than assume it is empty. Nothing was changed"
fi
instances=$(remote <<'R'
incus list --format csv | cut -d, -f1
R
) || die "could not list the Incus instances on $TARGET; nothing was changed"
if [ -n "$instances" ]; then
  echo "retire-cloud-host: REFUSING — $TARGET still has Incus instance(s):" >&2
  printf '%s\n' "$instances" | sed 's/^/  /' >&2
  echo "  Move them off first with move-pool.sh; they would be deleted with the machine." >&2
  echo "  Nothing was changed." >&2
  phase_end >&2
  exit 1
fi
ok "no Incus instances on $TARGET"

if ! on_control <<'R' >/dev/null 2>&1
true
R
then
  die "cannot ssh to the control host $CONTROL; nothing was changed"
fi
ok "ssh to the control host $CONTROL works"

remotes=$(on_control <<'R'
incus remote list --format csv | cut -d, -f1
R
) || die "could not list the Incus remotes on $CONTROL; nothing was changed"
HAS_REMOTE=0
if printf '%s\n' "$remotes" | grep -qx "$EXPECT_CONFIRM"; then
  HAS_REMOTE=1
  ok "$CONTROL has an Incus remote named $EXPECT_CONFIRM, which will be removed"
else
  warn "$CONTROL has no Incus remote named $EXPECT_CONFIRM; there is nothing to remove"
fi

# A tailnet address means the node is still logged in. Without one the logout step below is a
# no-op, which is reported rather than treated as a failure.
target_ip=$(remote <<'R' || true
tailscale ip -4 2>/dev/null | head -n 1
R
)
target_ip=$(printf '%s' "$target_ip" | tr -d '[:space:]')
if [ -n "$target_ip" ]; then
  ok "$TARGET is logged in to the tailnet at $target_ip"
else
  warn "$TARGET has no tailnet address; it is already logged out and the logout step will do nothing"
fi

phase_end

if [ "$PREFLIGHT_ONLY" = 1 ]; then
  echo
  echo "preflight OK; nothing was changed, and --preflight-only stops here"
  exit 0
fi

# ---------------------------------------------------------------------------------------
# Phase 2: trust. The control host's remote for this machine goes first, while the machine
# is still reachable: a remote left behind points at an address that is about to disappear,
# and the pool's commands would hang on it.
# ---------------------------------------------------------------------------------------

phase_begin "Removing the Incus remote on $CONTROL"
t_ns=$(now_ns)
if [ "$HAS_REMOTE" = 1 ]; then
  if ! on_control <<'R'
set -eu
incus remote remove pm-vm-cloud
R
  then
    die "could not remove the pm-vm-cloud remote on $CONTROL; $TARGET is untouched and still on the tailnet. Remove it by hand: incus remote remove pm-vm-cloud"
  fi
  ok "$CONTROL no longer has a remote for this machine"
else
  ok "nothing to remove"
fi
note_time "remove remote" "$(ms_since "$t_ns")"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 3: logout. This is the step that makes the record go at once; skipping it is what
# leaves the name taken after the Linode is deleted.
# ---------------------------------------------------------------------------------------

phase_begin "Logging $TARGET out of the tailnet"
t_ns=$(now_ns)
if ! remote <<'R'
tailscale logout
R
then
  die "$TARGET did not accept 'tailscale logout'. Its remote is gone from $CONTROL, but the machine is still on the tailnet: run 'tailscale logout' on it, and if that fails remove the machine in the admin console"
fi
ok "$TARGET is logged out"
note_time "logout" "$(ms_since "$t_ns")"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 4: the tailnet record. A logged-out ephemeral node goes at once, so this normally
# returns on the first poll; the wait is only for a record that is not ephemeral or a logout
# that did not reach the coordination server.
# ---------------------------------------------------------------------------------------

phase_begin "Waiting for the tailnet record to go"
if ! ts_status=$("$TAILSCALE" status 2>/dev/null); then
  die "$TARGET is logged out and $CONTROL has no remote for it, but tailscale status cannot be read on hermes, so the name could not be checked. Look for it in the admin console"
fi

deadline=$((SECONDS + WAIT_TIMEOUT))
t_ns=$(now_ns)
left=""
while :; do
  left=$(printf '%s\n' "$ts_status" | grep -E "^[^[:space:]]+[[:space:]]+pm-vm-cloud(-[0-9]+)?[[:space:]]" || true)
  if [ -z "$left" ]; then break; fi
  if [ "$SECONDS" -ge "$deadline" ]; then break; fi
  sleep 2
  ts_status=$("$TAILSCALE" status 2>/dev/null) || true
done
note_time "wait for record" "$(ms_since "$t_ns")"
phase_end

say "Done"
if [ -z "$left" ]; then
  printf 'pm-vm-cloud is retired: %s has no Incus remote for it, and the tailnet has no record of it.\n' "$CONTROL"
  printf 'safe to delete the Linode now (%s).\n\n' "$DEST_ADDR"
  printf '%s\n' "${TIMINGS[@]}"
  printf '%-22s %6d ms\n' "total" "$(ms_since "$SCRIPT_START_NS")"
  exit 0
fi

echo "retire-cloud-host: the machine is logged out and $CONTROL has no remote for it," >&2
echo "                  but the tailnet still lists:" >&2
printf '%s\n' "$left" | sed 's/^/  /' >&2
echo "                  A logged-out ephemeral node goes at once. A record that lingers was" >&2
echo "                  not logged out before its machine went, or is not ephemeral." >&2
echo "                  The Linode is safe to delete; the record is what would stop the next" >&2
echo "                  install from taking the name, so remove it in the Tailscale admin" >&2
echo "                  console (Machines): https://login.tailscale.com/admin/machines" >&2
printf '\n' >&2
printf '%s\n' "${TIMINGS[@]}" >&2
printf '%-22s %6d ms\n' "total" "$(ms_since "$SCRIPT_START_NS")" >&2
exit 1
