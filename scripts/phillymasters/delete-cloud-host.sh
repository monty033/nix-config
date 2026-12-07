#!/usr/bin/env bash
# Delete the pm-vm-cloud Linode through the Linode API.
#
# pm-vm-cloud is the cloud half of the Philly Masters pool: a rented machine that runs the
# pool's container during a game, then is deleted again (hosts/phillymasters/README.md). This
# script is the last step of the game week, in place of the provider's panel. By the time it
# runs, the pool has been moved home and the machine has been retired -- retire-cloud-host.sh
# removes the Incus remote that would otherwise point at the address this script takes away --
# and this checks that both really happened before anything is deleted.
#
# Usage:
#   scripts/phillymasters/delete-cloud-host.sh \
#     --confirm delete-pm-vm-cloud \
#     [--token-file /run/secrets/linode-api-token] \
#     [--control pm-vm-home] [--preflight-only]
#
#   --confirm delete-pm-vm-cloud  the word that agrees to delete the machine. Nothing is
#                                 deleted unless it matches exactly: the pool's data goes with
#                                 it, and nothing can be brought back from the provider
#   --token-file <path>           the Linode Personal Access Token, scoped to Linodes
#                                 Read/Write. It lives in sops and is decrypted to
#                                 /run/secrets/linode-api-token on hermes
#   --control pm-vm-home          the host that holds the pool's Incus remote, the same host
#                                 move-pool.sh calls --control. Its pm-vm-cloud remote must be
#                                 gone, or the pool's commands would keep addressing a machine
#                                 that no longer exists
#   --preflight-only              run the read-only checks and stop. Deletes nothing
#
# What it does, in order:
#   1. preflight — the token, exactly one Linode labelled pm-vm-cloud, no Incus instance left
#      on it, and no pm-vm-cloud Incus remote on the control host. Then stop if
#      --preflight-only
#   2. delete    — DELETE the instance, then poll until the API answers 404 for it
#   3. forget    — remove hermes's known_hosts entries for its address and its name, and say
#      what the tailnet will do with the record
#
# If the machine cannot be reached at all, that is a warning and not a refusal: the reason to
# delete it is often that it is broken. What cannot be checked then is whether the pool is
# still on it, and the warning says so.
#
# What it does not do: move the pool, or remove the control host's Incus remote. Those are
# move-pool.sh's and retire-cloud-host.sh's, in that order.
#
# Exit status: 0 deleted; 1 failed; 2 usage.
set -euo pipefail

# A scheduler's PATH is not a user's PATH; hermes carries curl, jq, ssh and coreutils in the
# system profile. Put it first rather than trusting the caller.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

HERE=$(cd "$(dirname "$0")" && pwd -P)

# Overridable only so a test can stand in for them.
SSH=${SSH:-ssh}
TAILSCALE=${TAILSCALE:-tailscale}

LABEL=pm-vm-cloud
# The tag create-cloud-host.sh puts on the machine it rents. A label can be set by anyone with
# access to the account and a server's label filter is only a request; the tag is the second
# half of "this is the pool's machine", and together they keep bifrost -- or anything else on
# the account -- out of reach of this script.
TAG=philly-masters
EXPECT_CONFIRM=delete-pm-vm-cloud

TOKEN_FILE=/run/secrets/linode-api-token
CONTROL=pm-vm-home
PREFLIGHT_ONLY=0
CONFIRM=""

# The delete is not finished when the API returns: the instance is listed until the provider
# has taken it away. This is how long that is waited for. Overridable only so a test can reach
# the deadline without waiting.
DELETE_TIMEOUT=${DELETE_TIMEOUT:-120}
POLL_INTERVAL=${POLL_INTERVAL:-5}

while [ $# -gt 0 ]; do
  case "$1" in
    --confirm) [ $# -ge 2 ] || { echo "delete-cloud-host: --confirm needs a value" >&2; exit 2; }; CONFIRM="$2"; shift 2 ;;
    --token-file) [ $# -ge 2 ] || { echo "delete-cloud-host: --token-file needs a value" >&2; exit 2; }; TOKEN_FILE="$2"; shift 2 ;;
    --control) [ $# -ge 2 ] || { echo "delete-cloud-host: --control needs a value" >&2; exit 2; }; CONTROL="$2"; shift 2 ;;
    --preflight-only) PREFLIGHT_ONLY=1; shift ;;
    -h|--help) sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "delete-cloud-host: unknown argument $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
bad() { printf '   FAIL %s\n' "$*" >&2; PROBLEMS=$((PROBLEMS + 1)); }
# die says what state the machine is in: a refused preflight leaves it running, and a failed
# delete leaves it billing.
die() { printf '\ndelete-cloud-host: %s\n' "$*" >&2; printf '   phase stopped after %ss\n' "$((SECONDS - PHASE_T0))" >&2; exit 1; }

PROBLEMS=0
PHASE_T0=0
phase_begin() { say "$*"; PHASE_T0=$SECONDS; }
phase_end() { printf '   took %ss\n' "$((SECONDS - PHASE_T0))"; }

# ---------------------------------------------------------------------------------------
# Arguments.
# ---------------------------------------------------------------------------------------

if [ -z "$CONFIRM" ]; then
  echo "delete-cloud-host: --confirm $EXPECT_CONFIRM is required: it is the only thing that says this machine may be deleted" >&2
  exit 2
fi
if [ "$CONFIRM" != "$EXPECT_CONFIRM" ]; then
  echo "delete-cloud-host: --confirm names '$CONFIRM', not '$EXPECT_CONFIRM'; refusing, nothing was deleted" >&2
  exit 2
fi

# The control host is interpolated into a remote script, so keep it to a host name.
case "$CONTROL" in
  ""|*[!A-Za-z0-9.-]*) echo "delete-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac
case "$CONTROL" in
  [A-Za-z0-9]*) ;;
  *) echo "delete-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac

# Every ssh is bounded twice: ConnectTimeout for a connect that never answers, and
# ServerAliveInterval/CountMax for a session that is up but has gone silent over the tailnet,
# where ssh has sat in poll() until TCP keepalive before. The machine being deleted may be
# broken, so a probe that hangs would be exactly the wrong behaviour.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

# Remote commands go over stdin and run under bash: root's login shell on the pool hosts is
# fish, and these are scripts, not single commands.
on_control() { "$SSH" "${SSH_OPTS[@]}" "root@$CONTROL" bash -s; }

# forget_host_key removes the entries this machine leaves behind. It is install-cloud-host.sh's
# function, in one shared file, because that script forgets an address it is about to replace
# and this one forgets an address it just took away.
# shellcheck source=known-hosts.sh disable=SC1091
. "$HERE/known-hosts.sh"

# ---------------------------------------------------------------------------------------
# Phase 1: preflight. Read-only: every API call is a GET, every ssh is a probe or a list.
# --preflight-only stops at the end of it.
# ---------------------------------------------------------------------------------------

phase_begin "Preflight"
echo "   read-only: no step in this phase deletes or changes anything"

# The token handling, and the request itself, are linode-api.sh's: one place that keeps the
# token out of command lines, out of children's environments and out of files.
# shellcheck source=linode-api.sh disable=SC1091
. "$HERE/linode-api.sh"

if ! read_token; then
  bad "cannot read a Linode API token from $TOKEN_FILE. Patrick has to create a Linode Personal Access Token scoped to Linodes: Read/Write only, with an expiry, put it in sops as 'linode-api-token', and switch hermes so sops writes this file. Nothing was deleted"
else
  ok "read the API token from $TOKEN_FILE (never printed)"
fi

command -v "$JQ" >/dev/null 2>&1 || bad "jq is not on PATH; it reads the API's answers, so nothing can be checked"
command -v "$CURL" >/dev/null 2>&1 || bad "curl is not on PATH; nothing can be deleted"

API_OK=0
if [ -z "$TOKEN" ]; then
  warn "skipping the API checks: there is no token to send"
elif ! api GET /v4/profile; then
  bad "could not reach the Linode API at $API_BASE; nothing was deleted"
elif [ "$API_STATUS" != 200 ]; then
  # The body is not printed: an error from the API is about the token.
  bad "the Linode API refused GET /v4/profile with HTTP $API_STATUS. The token is expired, revoked, or not a Linode token; create a new one (Linodes: Read/Write, with an expiry) and put it in sops. Nothing was deleted"
else
  API_OK=1
  ok "the API accepts the token (GET /v4/profile 200)"
fi
if [ "$API_OK" = 0 ] && [ -n "$TOKEN" ]; then
  warn "skipping the instance check: it would fail the same way"
fi

# Exactly one machine, found by label. None means either it is already gone or the label is
# not what this script thinks, and both are worth stopping on: deleting "the only one there
# is" is how the wrong machine goes. More than one is the state where picking is a guess.
INSTANCE_ID=""
INSTANCE_IPV4=""
INSTANCE_STATUS=""
INSTANCE_JSON=""
if [ "$API_OK" = 1 ]; then
  if ! api GET "/v4/linode/instances?page_size=500" "" '{"label":"pm-vm-cloud"}'; then
    bad "could not list Linodes at $API_BASE; nothing was deleted"
  elif [ "$API_STATUS" != 200 ]; then
    bad "GET /v4/linode/instances answered HTTP $API_STATUS; nothing was deleted"
  else
    # The server was asked for one label, and its answer is not taken on trust. A row with
    # another label means the filter was not applied (or never sent), so this list is the whole
    # account: on the first real read-only test that was exactly the failure, and this script
    # read bifrost, the production Caddy front, as the machine to delete. A mismatched row
    # therefore stops everything before any name, address or id is kept.
    foreign=$(label_mismatches "$LABEL")
    found=$(json '.data | length' 2>/dev/null) || found=""
    if [ -n "$foreign" ]; then
      bad "the API returned Linode(s) that do not carry the label $LABEL ($(printf '%s' "$foreign" | tr '\n' ' ')), so its label filter was not applied. Refusing: at least one of those is somebody else's machine. Nothing was deleted"
    else
      case "$found" in
        0)
          bad "there is no Linode labelled $LABEL, so there is nothing to delete. If it was already removed in the Linode panel, this is the answer to expect"
          ;;
        ''|*[!0-9]*)
          bad "the instance list came back in a shape this script cannot read; nothing was deleted"
          ;;
        1)
          INSTANCE_ID=$(json '.data[0].id' 2>/dev/null) || INSTANCE_ID=""
          INSTANCE_IPV4=$(json '.data[0].ipv4[0] // empty' 2>/dev/null) || INSTANCE_IPV4=""
          INSTANCE_STATUS=$(json '.data[0].status' 2>/dev/null) || INSTANCE_STATUS=""
          INSTANCE_JSON=$(printf '%s' "$API_BODY" | "$JQ" -c '.data[0]' 2>/dev/null) || INSTANCE_JSON=""
          case "$INSTANCE_ID" in
            ''|*[!0-9]*)
              bad "the one Linode labelled $LABEL has no readable id; nothing was deleted"
              ;;
            *)
              if json_has_tag "$INSTANCE_JSON" "$TAG"; then
                ok "found one Linode labelled $LABEL with the $TAG tag: id $INSTANCE_ID, ${INSTANCE_STATUS:-unknown status}${INSTANCE_IPV4:+, $INSTANCE_IPV4}"
              else
                # Other machines in this account carry no such tag, and their label is not this
                # script's to trust: without the tag there is no proof this is the rented one.
                bad "the one Linode labelled $LABEL does not carry the $TAG tag that create-cloud-host.sh sets, so it is not the machine this script rented. Nothing was deleted"
                INSTANCE_ID=""
              fi
              ;;
          esac
          ;;
        *)
          bad "$found Linodes are labelled $LABEL (ids $(json '[.data[].id] | join(", ")' 2>/dev/null)); refusing to guess which one is the pool's. Delete the extras in the Linode panel, then run this again. Nothing was deleted"
          ;;
      esac
    fi
  fi
fi

# Refuse unless retired. The pool's data would go with the machine, and the control host's
# remote would keep addressing an address that no longer answers.
if [ "$INSTANCE_ID" != "" ]; then
  # The machine may already be broken: that is a reason to delete it, so a host that cannot be
  # reached at all is a warning and not a failure. What that costs is the one proof this script
  # wanted, and the warning says so. A host key hermes refuses is not that case: ssh reached a
  # key, so the machine is up, and a refusal there would be deleting a machine nobody looked at.
  probe=""
  if probe=$("$SSH" "${SSH_OPTS[@]}" root@"$LABEL" true 2>&1); then
    if ! cloud_instances=$("$SSH" "${SSH_OPTS[@]}" "root@$LABEL" bash -s <<'R'
incus list --format csv | cut -d, -f1
R
    ); then
      bad "$LABEL answers ssh but incus list failed on it; refusing to delete a machine that might still hold the pool. Nothing was deleted"
    elif [ -n "$cloud_instances" ]; then
      bad "$LABEL still has Incus instance(s): $(printf '%s' "$cloud_instances" | tr '\n' ' '). Move the pool home first with move-pool.sh --to home; they would be deleted with the machine. Nothing was deleted"
    else
      ok "no Incus instances on $LABEL"
    fi
  else
    case "$probe" in
      *"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
        bad "hermes refuses $LABEL's host key, so the machine is up but cannot be shown to be empty; a stale known_hosts entry is the usual cause. Remove it (ssh-keygen -R $LABEL) and run this again. Nothing was deleted"
        ;;
      *)
        warn "$LABEL does not answer ssh, so it cannot be shown to be empty. Allowing the delete because the machine may already be broken -- but if the pool might still be on it, stop and move it home first: scripts/phillymasters/move-pool.sh --to home --confirm pm-vm-cloud-to-pm-vm-home"
        ;;
    esac
  fi

  if ! remotes=$(on_control <<'R'
incus remote list --format csv | cut -d, -f1
R
  ); then
    bad "cannot reach the control host $CONTROL as root, so it cannot be shown to have no Incus remote for $LABEL. Retire the machine first (retire-cloud-host.sh). Nothing was deleted"
  elif printf '%s\n' "$remotes" | grep -qx "$LABEL"; then
    bad "$CONTROL still has an Incus remote named $LABEL; the pool's commands would keep addressing a machine that no longer exists. Retire it first: scripts/phillymasters/retire-cloud-host.sh --target root@$LABEL --confirm $LABEL. Nothing was deleted"
  else
    ok "$CONTROL has no $LABEL Incus remote"
  fi
fi

if [ "$PROBLEMS" -ne 0 ]; then
  echo
  echo "preflight FAILED with $PROBLEMS problem(s); nothing was deleted, and the machine is as it was." >&2
  printf '   took %ss\n' "$((SECONDS - PHASE_T0))" >&2
  exit 1
fi
phase_end

if [ "$PREFLIGHT_ONLY" = 1 ]; then
  echo
  echo "preflight OK; nothing was deleted, and --preflight-only stops here"
  exit 0
fi

# ---------------------------------------------------------------------------------------
# Phase 2: delete. From here the machine is going and nothing can be brought back from the
# provider.
# ---------------------------------------------------------------------------------------

phase_begin "Deleting Linode $INSTANCE_ID"

# One more read of the same id, immediately before the delete, with the label and the tag
# checked again. The preflight's list is a snapshot taken minutes ago and the filter is still
# only the server's word; this is the last moment a machine that changed under this script can
# be spared. The id read here is also the id deleted below.
SKIP_DELETE=0
if ! api GET "/v4/linode/instances/$INSTANCE_ID"; then
  die "could not re-read the instance before deleting it; the Linode may still exist and bill hourly. Check https://cloud.linode.com"
fi
case "$API_STATUS" in
  404)
    ok "the instance is already gone (404); there is nothing left to delete"
    SKIP_DELETE=1
    ;;
  200)
    now_label=$(json '.label' 2>/dev/null) || now_label=""
    INSTANCE_IPV4=$(json '.ipv4[0] // empty' 2>/dev/null) || INSTANCE_IPV4=""
    if [ "$now_label" != "$LABEL" ]; then
      die "instance id $INSTANCE_ID is labelled '$now_label' now, not $LABEL; refusing to delete a machine that changed under this script. Nothing was deleted"
    fi
    if ! json_has_tag "$API_BODY" "$TAG"; then
      die "instance id $INSTANCE_ID no longer carries the $TAG tag; refusing to delete a machine this script cannot identify as the pool's. Nothing was deleted"
    fi
    ok "still id $INSTANCE_ID, labelled $LABEL with the $TAG tag"
    ;;
  *)
    die "re-reading the instance answered HTTP $API_STATUS; nothing was deleted"
    ;;
esac

if [ "$SKIP_DELETE" = 0 ]; then
  if ! api DELETE "/v4/linode/instances/$INSTANCE_ID"; then
    die "the delete request did not complete; the Linode may still exist and bill hourly. Check https://cloud.linode.com, and run this again if it is there"
  fi
  case "$API_STATUS" in
    200|204) ok "the API accepted the delete" ;;
    404) warn "the API answered 404: the Linode was already gone" ;;
    *) die "the API answered HTTP $API_STATUS to the delete; the Linode may still exist and bill hourly. Check https://cloud.linode.com before running this again" ;;
  esac
fi

# The API's answer to the delete is not the end: the instance is listed until the provider has
# taken it away. 404 is the only answer that means it is gone, and it is what is polled for.
deadline=$((SECONDS + DELETE_TIMEOUT))
while :; do
  if ! api GET "/v4/linode/instances/$INSTANCE_ID"; then
    die "the Linode was deleted but the API could not be asked again; confirm it is gone at https://cloud.linode.com"
  fi
  if [ "$API_STATUS" = 404 ]; then
    break
  fi
  if [ "$API_STATUS" != 200 ]; then
    die "the API answered HTTP $API_STATUS while confirming the delete; the Linode may still be there. Check https://cloud.linode.com"
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    die "the Linode is still listed after ${DELETE_TIMEOUT}s. The provider is taking longer than expected; check https://cloud.linode.com"
  fi
  sleep "$POLL_INTERVAL"
done
ok "GET /v4/linode/instances/$INSTANCE_ID now answers 404; the Linode is gone and has stopped billing"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 3: forget. The address and the name are entries hermes would refuse to talk to again
# on the next machine, and the tailnet's record outlives the Linode by up to an hour.
# ---------------------------------------------------------------------------------------

phase_begin "Forgetting this machine here"

if [ -n "$INSTANCE_IPV4" ]; then
  if forget_host_key "$INSTANCE_IPV4"; then
    ok "forgot the known_hosts entry for $INSTANCE_IPV4"
  else
    warn "could not remove the known_hosts entry for $INSTANCE_IPV4 from $KNOWN_HOSTS; remove it by hand (ssh-keygen -R $INSTANCE_IPV4)"
  fi
fi
# The name and its MagicDNS FQDN. The next machine to answer to pm-vm-cloud has a new key, and
# accept-new would refuse it as a changed one.
if forget_host_key "$LABEL" "$LABEL"; then
  ok "forgot the known_hosts entries for $LABEL"
else
  warn "could not remove the known_hosts entries for $LABEL from $KNOWN_HOSTS; remove them by hand if the next install is refused"
fi

# Reported, not waited for: the record is on the tailnet, not on the Linode, and Tailscale
# removes an ephemeral one by itself. What matters is that it is still there now, so the next
# install's refusal is not a surprise.
ts_line=$("$TAILSCALE" status 2>/dev/null \
  | grep -E "^[^[:space:]]+[[:space:]]+$LABEL(-[0-9]+)?[[:space:]]" | head -n 1 || true)
if [ -n "$ts_line" ]; then
  ok "the tailnet still lists a $LABEL node, as expected right after the machine went"
else
  ok "no $LABEL record is listed on the tailnet"
fi
phase_end

say "Done"
printf 'Linode %s (%s) is deleted.\n\n' "$INSTANCE_ID" "${INSTANCE_IPV4:-no address on record}"
printf 'The tailnet record is not gone with it: pm-vm-cloud is an ephemeral node, so\n'
printf 'Tailscale drops the record by itself, observed 18-79 minutes after the machine\n'
printf 'goes. Until it does the name is taken, and the next install would refuse. Wait for\n'
printf 'it, or remove the machine in the Tailscale admin console:\n'
printf '  https://login.tailscale.com/admin/machines\n\n'
printf 'Nothing else is left: the pool is home, the Incus remote is gone, the known_hosts\n'
printf 'entries are removed, and the machine no longer bills.\n'

