#!/usr/bin/env bash
# Retire the pm-vm-cloud Incus host: take away the trust it was given, and say when the
# Linode is safe to delete.
#
# pm-vm-cloud is an ephemeral node (hosts/phillymasters/README.md): its tailnet identity dies
# with the machine, and Tailscale removes the record on its own. What does not die with it is
# the Incus remote named pm-vm-cloud on the control host: it points at an address that is
# about to disappear, and the pool's commands would hang on it. This script takes that away,
# in the order that matters, and then says the machine can go.
#
# Usage:
#   scripts/phillymasters/retire-cloud-host.sh \
#     --target root@pm-vm-cloud --confirm pm-vm-cloud \
#     [--control pm-vm-home] [--preflight-only]
#
#   --target root@<host>   the machine being retired, reached as root over ssh: its tailnet
#                          name, or an address if the name no longer resolves. It must call
#                          itself pm-vm-cloud; the trust removed is that name's, so retiring
#                          anything else would leave the pool without its remote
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
#      is reported and not treated as a failure: it may already be gone.
#   2. trust     — remove the pm-vm-cloud Incus remote on the control host
#
# Then it says the Linode can be deleted. There is no logout step, and it is not an
# omission. pm-vm-cloud is ephemeral, so Tailscale drops its record by itself once the
# machine is gone, typically within about half an hour. Logging it out from here was tried
# and dropped: the only session that reaches the machine crosses the tailnet, and
# `tailscale logout` tears down tailscale0 underneath it, so no FIN ever arrives and ssh
# waits for TCP keepalive -- about two hours; in the first real run the operator killed it
# after 384 s, and whether the logout had reached the control server could not be told.
#
# What it does not do: delete the Linode, or remove a record from the Tailscale admin console.
# Until Tailscale drops the record, install-cloud-host.sh refuses to install: its preflight
# will not take a tailnet name that is still taken. A reinstall inside that window waits for
# the record to go, or removes it by hand at https://login.tailscale.com/admin/machines.
#
# Exit status: 0 retired; 1 failed; 2 usage.
set -euo pipefail

# A scheduler's PATH is not a user's PATH; hermes carries ssh and coreutils in the system
# profile. Put it first rather than trusting the caller.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

# Overridable only so a test can stand in for ssh.
SSH=${SSH:-ssh}

# The name that may be retired.
EXPECT_CONFIRM=pm-vm-cloud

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

# Every ssh to the target is bounded twice: ConnectTimeout bounds a connect that never
# answers, and ServerAliveInterval/CountMax bound a session that is already up but can no
# longer hear the far end. The target is reached over the tailnet, where a session has gone
# silent before; without the keepalives ssh sits in poll() until TCP keepalive, about two
# hours. The control host is on the home LAN and gets the same options; they cost nothing.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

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

# A tailnet address is reported, not checked: the machine is retired whether or not it is
# still logged in, and Tailscale drops the record on its own once it is gone.
target_ip=$(remote <<'R' || true
tailscale ip -4 2>/dev/null | head -n 1
R
)
target_ip=$(printf '%s' "$target_ip" | tr -d '[:space:]')
if [ -n "$target_ip" ]; then
  ok "$TARGET is logged in to the tailnet at $target_ip; Tailscale will drop the record after the machine goes"
else
  warn "$TARGET has no tailnet address; it is not logged in, and there is no record to wait for"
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
# Done. There is no logout step: pm-vm-cloud is ephemeral, so Tailscale removes its record by
# itself once the machine is gone, typically within about half an hour.
# ---------------------------------------------------------------------------------------

say "Done"
printf 'pm-vm-cloud is retired: %s no longer has an Incus remote for it.\n' "$CONTROL"
printf 'safe to delete the Linode now (%s).\n\n' "$DEST_ADDR"
printf 'Tailscale removes the ephemeral pm-vm-cloud record on its own, typically within\n'
printf 'about half an hour of the machine going. Until it does, install-cloud-host.sh\n'
printf 'refuses to install, because its preflight will not take a tailnet name that is\n'
printf 'still taken: wait for the record to go, or remove it in the Tailscale admin\n'
printf 'console (Machines): https://login.tailscale.com/admin/machines\n\n'
printf '%s\n' "${TIMINGS[@]}"
printf '%-22s %6d ms\n' "total" "$(ms_since "$SCRIPT_START_NS")"
exit 0
