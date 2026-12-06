#!/usr/bin/env bash
# Move the Philly Masters pool from one Incus host to the other.
#
# The pool is one container at a time: pm-vm-home off-season, pm-vm-cloud while a
# game is on. It carries its own identity (tailnet state, SSH host keys, files), so a
# move copies the whole filesystem, stops the source, catches the copy up, starts it
# on the target and only then deletes the source. Nothing outside the container
# changes: same tailnet address, same host key, same database.
#
# Every Incus command runs on the control host, pm-vm-home by default. Trust is
# configured one way — home has an Incus remote for pm-vm-cloud, the cloud has none
# for home — and both directions work from home, addressing it as `local:` and the
# cloud as `pm-vm-cloud:`. Unix commands reach each host with ssh root@<host>.
# Run this from a machine that can ssh to both hosts and to the container's tailnet
# address (hermes is that machine).
#
# Usage:
#   scripts/phillymasters/move-pool.sh --to cloud --confirm pm-vm-home-to-pm-vm-cloud
#   scripts/phillymasters/move-pool.sh --to home  --confirm pm-vm-cloud-to-pm-vm-home
#   scripts/phillymasters/move-pool.sh --to cloud --confirm … --precopy-only
#   scripts/phillymasters/move-pool.sh --to cloud --confirm … \
#       --health-url https://phillymasters.win/healthz
#   scripts/phillymasters/move-pool.sh --to cloud --confirm … --container moveprobe
#
# --confirm must name the move exactly as <source>-to-<target>. A wrong or missing
# word stops it before anything is copied; there is no default direction, because a
# default that outlives a move copies to the wrong host.
#
# It is safe to re-run. A stopped copy on the target from an earlier --precopy-only
# run is refreshed, not copied again. A *running* copy on the target is refused:
# two copies would run, and two tailnet nodes with one identity fight over the
# address while two Litestreams write one replica.
#
# The source is not deleted until the target has been verified. On any verification
# failure the target is stopped, the source is started again, and the target copy is
# left stopped for inspection. Two copies are never left running.
#
# Exit status: 0 moved and verified; 1 failed (the state is printed); 2 usage.
#
# Test-only: MOVE_POOL_FORCE_VERIFY_FAIL=1 makes verification fail after the target
# has started, so the rollback path can be exercised on a throwaway container.
# Never set it for a real move.
set -euo pipefail

# A scheduler's PATH is not a user's PATH; hermes carries ssh, curl and coreutils in
# the system profile. Put it first rather than trusting the caller.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

HOST_HOME=pm-vm-home
HOST_CLOUD=pm-vm-cloud
# Both hosts declare the same pool, bridge and profiles; only the pool name matters here.
STORAGE_POOL=default
TAILNET_IF=tailscale0
# The container's own systemd is given this long to leave "starting".
SYSTEMD_TIMEOUT=90
# SSH to the moved container is polled this long, every two seconds. Downtime is
# measured until the first successful answer.
VERIFY_TIMEOUT=300
# A rollback is only reported as done when the source answers again.
ROLLBACK_TIMEOUT=180
# --health-url is polled for HTTP 200 for this long.
HEALTH_TIMEOUT=120
# The target must have the container's size plus this much room, so the next copy
# has somewhere to land.
FREE_SPACE_MARGIN=$((1024 * 1024 * 1024))

TO=""
CONFIRM=""
CONTAINER="phillymasters"
HEALTH_URL=""
PRECOPY_ONLY=0
CONTROL="$HOST_HOME"

while [ $# -gt 0 ]; do
  case "$1" in
    --to) TO="$2"; shift 2 ;;
    --confirm) CONFIRM="$2"; shift 2 ;;
    --container) CONTAINER="$2"; shift 2 ;;
    --health-url) HEALTH_URL="$2"; shift 2 ;;
    --precopy-only) PRECOPY_ONLY=1; shift ;;
    --control) CONTROL="$2"; shift 2 ;;
    -h|--help) sed -n '2,42p' "$0"; exit 0 ;;
    *) echo "move-pool: unknown argument $1" >&2; exit 2 ;;
  esac
done

case "$TO" in
  cloud) SRC_HOST="$HOST_HOME"; DST_HOST="$HOST_CLOUD" ;;
  home) SRC_HOST="$HOST_CLOUD"; DST_HOST="$HOST_HOME" ;;
  *) echo "move-pool: --to must be cloud or home (got '${TO}')" >&2; exit 2 ;;
esac

# A container name is interpolated into remote scripts below, so keep it to the
# characters Incus allows.
case "$CONTAINER" in
  ""|*[!A-Za-z0-9_.-]*) echo "move-pool: '$CONTAINER' is not a valid container name" >&2; exit 2 ;;
esac
case "$CONTAINER" in
  [A-Za-z0-9]*) ;;
  *) echo "move-pool: '$CONTAINER' is not a valid container name" >&2; exit 2 ;;
esac

if [ -n "$HEALTH_URL" ]; then
  case "$HEALTH_URL" in
    http://*|https://*) ;;
    *) echo "move-pool: --health-url must start with http:// or https://" >&2; exit 2 ;;
  esac
fi

# The host the control host knows as `local:` is itself; the other is its remote name.
if [ "$SRC_HOST" = "$CONTROL" ]; then SRC_REMOTE=local; else SRC_REMOTE="$SRC_HOST"; fi
if [ "$DST_HOST" = "$CONTROL" ]; then DST_REMOTE=local; else DST_REMOTE="$DST_HOST"; fi

EXPECT_CONFIRM="${SRC_HOST}-to-${DST_HOST}"

# The last moment nothing anywhere has changed.
if [ -n "$CONFIRM" ]; then
  if [ "$CONFIRM" != "$EXPECT_CONFIRM" ]; then
    echo "move-pool: --confirm names '$CONFIRM' but this moves $CONTAINER from $SRC_HOST" >&2
    echo "           to $DST_HOST; the word is '$EXPECT_CONFIRM'. Nothing was changed." >&2
    exit 2
  fi
elif [ -t 0 ]; then
  printf '\nAbout to move %s from %s to %s.\nType %s to go ahead: ' \
    "$CONTAINER" "$SRC_HOST" "$DST_HOST" "$EXPECT_CONFIRM"
  read -r typed || typed=""
  if [ "$typed" != "$EXPECT_CONFIRM" ]; then
    echo "move-pool: that is not '$EXPECT_CONFIRM'; nothing was changed" >&2
    exit 1
  fi
else
  echo "move-pool: nothing to confirm on (no terminal); pass --confirm $EXPECT_CONFIRM" >&2
  exit 2
fi

SSH=${SSH:-ssh}
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

say() { printf '\n== %s\n' "$*"; }
now_ns() { date +%s%N; }

# Remote commands go over stdin and run under bash. Root's login shell on these
# hosts is fish, so `stamp=$(date …)` in a compiled-on-the-fly command would be a
# syntax error; bash -s does not care what the login shell is, and heredocs avoid
# a second layer of quoting.
ctl() { "$SSH" "${SSH_OPTS[@]}" "root@$CONTROL" bash -s; }
on_host() { "$SSH" "${SSH_OPTS[@]}" "root@$1" bash -s; }

# Run an Incus command on the control host. Arguments are bash-quoted, so a name
# from this script cannot turn into extra shell words.
ctl_incus() {
  local quoted
  printf -v quoted '%q ' "$@"
  ctl <<EOS
set -eu
incus $quoted
EOS
}

# Status of a container as one word, or empty when there is none. `incus list`
# filters are glob patterns, not remote-qualified names, so list the remote and
# pick the row out.
container_status() { # $1 remote, $2 container
  local pat="${2//./\\.}"
  ctl <<EOS | grep "^$pat," | cut -d, -f2 || true
incus list -c ns4 -f csv "$1:" 2>/dev/null
EOS
}

container_exists() { # $1 remote, $2 container
  ctl <<EOS >/dev/null 2>&1
incus info "$1:$2"
EOS
}

# The container's tailnet IPv4, taken from the network column of `incus list`.
container_ip() { # $1 remote, $2 container
  local pat="${2//./\\.}"
  ctl <<EOS | grep "^$pat," | sed -n 's/.*"\([0-9][0-9.]*\) ('"$TAILNET_IF"').*/\1/p' | head -n 1
incus list -c ns4 -f csv "$1:" 2>/dev/null
EOS
}

# The ed25519 host key as hermes sees it, as a fingerprint where ssh-keygen exists
# and as the raw key otherwise. Both sides of the comparison use this, so a machine
# without ssh-keygen still compares keys, not fingerprints.
container_hostkey() { # $1 address
  local raw
  raw=$(ssh-keyscan -T 5 -t ed25519 "$1" 2>/dev/null | grep -v '^#' | head -n 1 || true)
  [ -n "$raw" ] || return 1
  if command -v ssh-keygen >/dev/null 2>&1; then
    printf '%s\n' "$raw" | ssh-keygen -lf - 2>/dev/null | cut -d' ' -f2
  else
    printf '%s\n' "$raw" | cut -d' ' -f2
  fi
}

container_ssh_ok() { # $1 address
  "$SSH" -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 \
    "root@$1" true >/dev/null 2>&1
}

# Per-step times, printed as each step ends and again in the summary.
TIMINGS=()
note_time() {
  local line
  line=$(printf '%-22s %6d ms' "$1" "$2")
  TIMINGS+=("$line")
  printf '%s\n' "$line"
}

ms_since() { echo $((($(now_ns) - $1) / 1000000)); }

# A failure before anything has been stopped only has to say where the pool still
# is. Nothing is rolled back, because nothing moved.
fail_untouched() {
  local why="$1" src dst
  src=$(container_status "$SRC_REMOTE" "$CONTAINER")
  dst=$(container_status "$DST_REMOTE" "$CONTAINER")
  echo "move-pool: $why" >&2
  echo "  $CONTAINER on $SRC_HOST: ${src:-absent}" >&2
  echo "  $CONTAINER on $DST_HOST: ${dst:-absent}" >&2
  echo "  nothing was started or stopped; the pool did not move." >&2
  exit 1
}

# Called from the cut-over onwards. The target is stopped first so two copies can
# never run, then the source is started again and has to answer SSH before the
# rollback counts as finished.
rollback() {
  local why="$1" st back deadline
  say "Verification failed — rolling back"
  echo "reason: $why"

  st=$(container_status "$DST_REMOTE" "$CONTAINER")
  case "$st" in
    RUNNING|STARTING|FREEZING|FROZEN)
      echo "stopping $CONTAINER on $DST_HOST"
      ctl_incus stop "$DST_REMOTE:$CONTAINER" >/dev/null 2>&1 ||
        ctl_incus stop --force "$DST_REMOTE:$CONTAINER" >/dev/null 2>&1 || true
      ;;
    *)
      echo "$CONTAINER on $DST_HOST is ${st:-absent}; nothing to stop there"
      ;;
  esac

  st=$(container_status "$SRC_REMOTE" "$CONTAINER")
  if [ "$st" != RUNNING ]; then
    echo "starting $CONTAINER on $SRC_HOST again"
    ctl_incus start "$SRC_REMOTE:$CONTAINER" >/dev/null 2>&1 || true
  fi

  back=0
  deadline=$((SECONDS + ROLLBACK_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if container_ssh_ok "$ip"; then back=1; break; fi
    sleep 2
  done

  if [ "$back" = 1 ]; then
    echo "move-pool: rolled back; $CONTAINER is RUNNING on $SRC_HOST and answers SSH at $ip." >&2
    echo "move-pool: the target copy on $DST_HOST is left STOPPED for inspection." >&2
    exit 1
  fi
  echo "move-pool: rolled back, but $CONTAINER did not answer SSH at $ip within ${ROLLBACK_TIMEOUT}s." >&2
  echo "move-pool: the target copy on $DST_HOST is left STOPPED for inspection; check the source by hand." >&2
  exit 1
}

## 1. Preflight — read-only, so a refusal here changes nothing. ##
say "Preflight"
SCRIPT_START_NS=$(now_ns)
phase_ns=$SCRIPT_START_NS

if ! ctl <<'EOS' >/dev/null 2>&1
true
EOS
then
  echo "move-pool: cannot ssh to the control host $CONTROL; nothing was changed." >&2
  exit 1
fi

remotes=$(ctl <<'EOS'
incus remote list -f csv | cut -d, -f1
EOS
) || fail_untouched "could not list the Incus remotes on $CONTROL"
for remote in "$SRC_REMOTE" "$DST_REMOTE"; do
  [ "$remote" = local ] && continue
  if ! printf '%s\n' "$remotes" | grep -qx "$remote"; then
    echo "move-pool: $CONTROL has no Incus remote named '$remote'; nothing was changed." >&2
    echo "           Trust is one way (pm-vm-home -> pm-vm-cloud). Run with --control pm-vm-home." >&2
    exit 1
  fi
done

if ! ctl_incus info "$SRC_REMOTE:" >/dev/null 2>&1; then
  fail_untouched "the source Incus server ($SRC_HOST) does not answer from $CONTROL"
fi
if ! ctl_incus info "$DST_REMOTE:" >/dev/null 2>&1; then
  fail_untouched "the target Incus server ($DST_HOST) does not answer from $CONTROL"
fi

if ! container_exists "$SRC_REMOTE" "$CONTAINER"; then
  fail_untouched "there is no container '$CONTAINER' on the source host $SRC_HOST"
fi
src_status=$(container_status "$SRC_REMOTE" "$CONTAINER")
if [ "$src_status" != RUNNING ]; then
  fail_untouched "the source container is ${src_status:-in an unreadable state}, not RUNNING"
fi

dst_status=$(container_status "$DST_REMOTE" "$CONTAINER")
dst_exists=0
if container_exists "$DST_REMOTE" "$CONTAINER"; then
  dst_exists=1
  if [ -z "$dst_status" ]; then
    fail_untouched "the copy on $DST_HOST exists but its status could not be read"
  fi
  if [ "$dst_status" != STOPPED ]; then
    echo "move-pool: REFUSING — '$CONTAINER' is $dst_status on $DST_HOST." >&2
    echo "           Two copies would run: two tailnet nodes with one identity fight" >&2
    echo "           over the address, and two Litestreams write one replica." >&2
    echo "           Stop or delete that copy first. Nothing was changed." >&2
    exit 1
  fi
  echo "target already has a STOPPED copy from an earlier pre-copy; it will be refreshed"
fi

ip=$(container_ip "$SRC_REMOTE" "$CONTAINER")
case "$ip" in
  ""|-) fail_untouched "the container has no $TAILNET_IF address yet" ;;
esac

if ! key=$(container_hostkey "$ip"); then
  fail_untouched "could not read the container's SSH host key at $ip from this machine"
fi

# The container's size on disk, on the host that owns it, and the target's free
# space. A copy needs the whole thing again before the old one can be removed.
src_path="/var/lib/incus/storage-pools/$STORAGE_POOL/containers/$CONTAINER"
src_size=$(on_host "$SRC_HOST" <<EOS
set -eu
du -sx -B1 "$src_path" | cut -f1
EOS
) || fail_untouched "could not measure $src_path on $SRC_HOST"
case "$src_size" in
  ""|*[!0-9]*) fail_untouched "could not measure $src_path on $SRC_HOST" ;;
esac
dst_avail=$(on_host "$DST_HOST" <<EOS
set -eu
df -B1 --output=avail /var/lib/incus | tail -n 1 | tr -d '[:space:]'
EOS
) || fail_untouched "could not read free space on $DST_HOST"
need=$((src_size + FREE_SPACE_MARGIN))
if [ "$dst_avail" -lt "$need" ]; then
  fail_untouched "$DST_HOST has $dst_avail bytes free; $CONTAINER needs $need (size plus 1 GiB)"
fi

printf 'container:  %s\n' "$CONTAINER"
printf 'from:       %s (%s:)\n' "$SRC_HOST" "$SRC_REMOTE"
printf 'to:         %s (%s:)\n' "$DST_HOST" "$DST_REMOTE"
printf 'tailnet:    %s\n' "$ip"
printf 'ssh key:    %s\n' "$key"
printf 'size:       %s bytes (~%s.%s GiB); target free %s bytes\n' \
  "$src_size" "$((src_size / 1073741824))" \
  "$(((src_size % 1073741824) * 10 / 1073741824))" "$dst_avail"

note_time "preflight" "$(ms_since "$phase_ns")"

## 2. Pre-copy while the pool runs. ##
say "Pre-copy while the pool runs"
phase_ns=$(now_ns)

# --stateless is not optional: a plain copy of a running container asks CRIU to
# dump its state and fails ("Can't dump nested uts namespace"). This is a filesystem
# copy, taken while the container keeps serving; it will be stale, which is what the
# final refresh after the stop is for.
if [ "$dst_exists" = 1 ]; then
  echo "refreshing the existing stopped copy on $DST_HOST"
else
  echo "first copy of $CONTAINER to $DST_HOST"
  t_ns=$(now_ns)
  if ! ctl_incus copy --stateless "$SRC_REMOTE:$CONTAINER" "$DST_REMOTE:$CONTAINER"; then
    fail_untouched "the first copy failed"
  fi
  note_time "first copy" "$(ms_since "$t_ns")"
fi

echo "refreshing the copy on $DST_HOST"
t_ns=$(now_ns)
if ! ctl_incus copy --refresh --stateless "$SRC_REMOTE:$CONTAINER" "$DST_REMOTE:$CONTAINER"; then
  fail_untouched "the refresh failed after the pre-copy"
fi
note_time "pre-copy refresh" "$(ms_since "$t_ns")"

if [ "$PRECOPY_ONLY" = 1 ]; then
  echo
  echo "$CONTAINER is RUNNING on $SRC_HOST and still serving."
  echo "A STOPPED copy is on $DST_HOST; it is not running and will be refreshed by the next run."
  exit 0
fi

## 3. Cut over. Downtime starts here. ##
say "Cut-over (downtime starts now)"
t_stop_ns=$(now_ns)

if ! ctl_incus stop "$SRC_REMOTE:$CONTAINER"; then
  echo "move-pool: could not stop $CONTAINER on $SRC_HOST; it is probably still RUNNING." >&2
  echo "           The target copy is STOPPED; nothing is serving from it. Nothing moved." >&2
  exit 1
fi
note_time "stop source" "$(ms_since "$t_stop_ns")"

# The order matters: the source is stopped and kept as the fallback, the final
# refresh brings the copy up to date, and only then does the target start. The
# source is not deleted until the target has answered.
echo "final refresh from the stopped source"
t_ns=$(now_ns)
if ! ctl_incus copy --refresh --stateless "$SRC_REMOTE:$CONTAINER" "$DST_REMOTE:$CONTAINER"; then
  rollback "the final refresh failed after the source was stopped"
fi
note_time "final refresh" "$(ms_since "$t_ns")"

echo "starting $CONTAINER on $DST_HOST"
t_ns=$(now_ns)
if ! ctl_incus start "$DST_REMOTE:$CONTAINER"; then
  rollback "the target would not start"
fi
note_time "start target" "$(ms_since "$t_ns")"

## 4. Verify on the target. ##
say "Verify"
phase_ns=$(now_ns)

dst_status=$(container_status "$DST_REMOTE" "$CONTAINER")
if [ "$dst_status" != RUNNING ]; then
  rollback "the target is ${dst_status:-in an unreadable state}, not RUNNING"
fi
src_status=$(container_status "$SRC_REMOTE" "$CONTAINER")
if [ "$src_status" != STOPPED ]; then
  rollback "the source is ${src_status:-in an unreadable state}, not STOPPED; two copies would run"
fi

# Test-only: fail here, after the target has started, so rollback can be proven
# without waiting for a real fault.
if [ "${MOVE_POOL_FORCE_VERIFY_FAIL:-0}" = 1 ]; then
  rollback "MOVE_POOL_FORCE_VERIFY_FAIL is set; treating verification as failed"
fi

echo "waiting for SSH at $ip (up to ${VERIFY_TIMEOUT}s)"
verified=0
deadline=$((SECONDS + VERIFY_TIMEOUT))
while [ "$SECONDS" -lt "$deadline" ]; do
  ip_now=$(container_ip "$DST_REMOTE" "$CONTAINER")
  if [ "$ip_now" = "$ip" ] && container_ssh_ok "$ip"; then
    verified=1
    break
  fi
  sleep 2
done
if [ "$verified" != 1 ]; then
  rollback "SSH to $ip did not answer within ${VERIFY_TIMEOUT}s"
fi
t_ssh_ns=$(now_ns)
downtime_ms=$(((t_ssh_ns - t_stop_ns) / 1000000))
note_time "verify to SSH" "$(ms_since "$phase_ns")"

# The address and the key have to be the ones recorded before the move: the
# container carries them, and the clients around it (bifrost, deploy.sh, known_hosts
# on hermes) are not being updated.
if [ "$ip_now" != "$ip" ]; then
  rollback "the target's tailnet address is '$ip_now', not '$ip'"
fi
if ! key_now=$(container_hostkey "$ip"); then
  rollback "could not read the SSH host key at $ip after the move"
fi
if [ "$key_now" != "$key" ]; then
  rollback "the SSH host key at $ip changed (was $key, now $key_now)"
fi
echo "address and SSH host key are unchanged"

echo "waiting for the container's systemd"
state=""
tries=0
while [ "$tries" -lt $((SYSTEMD_TIMEOUT / 2)) ]; do
  state=$(ctl_incus exec "$DST_REMOTE:$CONTAINER" --disable-stdin -- systemctl is-system-running 2>/dev/null) || true
  case "$state" in
    starting|initializing|"") sleep 2; tries=$((tries + 1)) ;;
    *) break ;;
  esac
done
if [ "$state" != running ]; then
  failed_units=$(ctl_incus exec "$DST_REMOTE:$CONTAINER" --disable-stdin -- \
    systemctl --failed --no-legend --no-pager 2>/dev/null) || true
  echo "systemd state is '${state:-unreadable}', not 'running'" >&2
  if [ -n "$failed_units" ]; then
    echo "failed units:" >&2
    printf '%s\n' "$failed_units" >&2
  fi
  rollback "the container's systemd is not running"
fi
echo "systemd: running"

if [ -n "$HEALTH_URL" ]; then
  echo "waiting for $HEALTH_URL to return 200"
  healthy=0
  deadline=$((SECONDS + HEALTH_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    code=$(curl -fsS -o /dev/null -w '%{http_code}' --max-time 10 "$HEALTH_URL" 2>/dev/null) || true
    if [ "$code" = 200 ]; then healthy=1; break; fi
    sleep 2
  done
  if [ "$healthy" != 1 ]; then
    rollback "$HEALTH_URL did not return HTTP 200 within ${HEALTH_TIMEOUT}s"
  fi
  echo "health: 200"
fi

note_time "verify total" "$(ms_since "$phase_ns")"

## 5. Remove the source — only now that the target has been verified. ##
say "Removing the stopped source copy"
src_status=$(container_status "$SRC_REMOTE" "$CONTAINER")
if [ "$src_status" != STOPPED ]; then
  echo "move-pool: the source is ${src_status:-in an unreadable state}, not STOPPED; not deleting it." >&2
  echo "           The target is RUNNING and verified; check both by hand." >&2
  exit 1
fi
if ! ctl_incus delete "$SRC_REMOTE:$CONTAINER"; then
  echo "move-pool: the move succeeded and $CONTAINER is serving from $DST_HOST," >&2
  echo "           but the stopped source copy could not be deleted; remove it by hand." >&2
  exit 1
fi

## Summary. ##
say "Done"
printf '%s\n' "$CONTAINER moved from $SRC_HOST to $DST_HOST and verified."
printf 'the only copy now running is on %s, at %s.\n\n' "$DST_HOST" "$ip"
printf '%s\n' "${TIMINGS[@]}"
printf '%-22s %6d ms  (stop -> SSH answered on the target)\n' "downtime" "$downtime_ms"
printf '\ntotal %d ms\n' "$(ms_since "$SCRIPT_START_NS")"
