#!/usr/bin/env bash
# Create the pm-vm-cloud Linode through the Linode API.
#
# pm-vm-cloud is the cloud half of the Philly Masters pool: a rented machine that runs the
# pool's container during a game, then is deleted again (hosts/phillymasters/README.md). This
# script is the create half of that cycle, in place of the provider's panel: a Linode 2 GB
# (g6-standard-1) in Newark (us-east) from Debian 12, with hermes's SSH key on it, booted, and
# no Cloud Firewall. install-cloud-host.sh then turns that image into the declared NixOS host,
# and delete-cloud-host.sh removes it at the end of the game.
#
# Usage:
#   scripts/phillymasters/create-cloud-host.sh \
#     --confirm create-pm-vm-cloud \
#     [--region us-east] [--type g6-standard-1] \
#     [--token-file /run/secrets/linode-api-token] \
#     [--preflight-only] [--then-install --age-key-from root@<host>]
#
#   --confirm create-pm-vm-cloud  the word that agrees to rent a machine. Nothing is created
#                                 unless it matches exactly: a Linode bills hourly from the
#                                 moment it exists
#   --region us-east              the provider region. The pool's clients are on the east
#                                 coast, and Newark is the one measured so far
#   --type g6-standard-1          Linode 2 GB: 1 vCPU, 2 GiB, 50 GiB. The pool and Incus need
#                                 at least 1.5 GiB (install-cloud-host.sh checks the result)
#   --token-file <path>           the Linode Personal Access Token, scoped to Linodes
#                                 Read/Write. It lives in sops and is decrypted to
#                                 /run/secrets/linode-api-token on hermes
#   --preflight-only              run the read-only checks and stop. Creates nothing
#   --then-install                run install-cloud-host.sh against the new machine once it
#                                 answers ssh. Needs --age-key-from
#   --age-key-from root@<host>    passed to install-cloud-host.sh: a host that already holds
#                                 the sops age key, which is copied from there to the new
#                                 machine and never through hermes
#
# What it does, in order:
#   1. preflight — every read-only check, then stop if --preflight-only
#   2. create    — POST the instance, with a throwaway root password (see below)
#   3. wait      — poll until the instance is running, then until ssh answers on port 22
#   4. done      — print the id, the address and the exact install command, and run the
#                  install too when --then-install was given
#
# What it does not do: install NixOS unless --then-install, create or move the pool container,
# or delete the machine. delete-cloud-host.sh deletes it, once retire-cloud-host.sh has taken
# the Incus remote away.
#
# It does not care which checkout it runs from: what it creates is the provider's Debian
# image, not anything built here. install-cloud-host.sh refuses to write anything unless it
# runs from a clean origin/master, so that check is not repeated.
#
# Exit status: 0 created (and installed, with --then-install); 1 failed; 2 usage.
set -euo pipefail

# A scheduler's PATH is not a user's PATH; hermes carries curl, jq, nc and coreutils in the
# system profile. Put it first rather than trusting the caller.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

HERE=$(cd "$(dirname "$0")" && pwd -P)

# Overridable only so a test can stand in for them: nothing here is meant to be pointed
# somewhere else in normal use.
NC=${NC:-nc}
TAILSCALE=${TAILSCALE:-tailscale}
# The install script this hands over to with --then-install.
INSTALL_SCRIPT=${INSTALL_SCRIPT:-"$HERE/install-cloud-host.sh"}
# Which public key goes into the new machine's root authorized_keys.
PUBKEY=${PUBKEY:-"$HOME/.ssh/id_ed25519.pub"}

# The two waits. Both are generous: a Linode usually provisions in a minute and answers ssh
# shortly after it boots, and a slow one is worth waiting for while it bills. Overridable only
# so a test can reach the deadline without waiting.
RUNNING_TIMEOUT=${RUNNING_TIMEOUT:-600}
SSH_PORT_TIMEOUT=${SSH_PORT_TIMEOUT:-300}
POLL_INTERVAL=${POLL_INTERVAL:-5}

LABEL=pm-vm-cloud
IMAGE=linode/debian12
TAG=philly-masters
EXPECT_CONFIRM=create-pm-vm-cloud

REGION=us-east
TYPE=g6-standard-1
TOKEN_FILE=/run/secrets/linode-api-token
PREFLIGHT_ONLY=0
THEN_INSTALL=0
CONFIRM=""
AGE_SRC=""

while [ $# -gt 0 ]; do
  case "$1" in
    --confirm) [ $# -ge 2 ] || { echo "create-cloud-host: --confirm needs a value" >&2; exit 2; }; CONFIRM="$2"; shift 2 ;;
    --region) [ $# -ge 2 ] || { echo "create-cloud-host: --region needs a value" >&2; exit 2; }; REGION="$2"; shift 2 ;;
    --type) [ $# -ge 2 ] || { echo "create-cloud-host: --type needs a value" >&2; exit 2; }; TYPE="$2"; shift 2 ;;
    --token-file) [ $# -ge 2 ] || { echo "create-cloud-host: --token-file needs a value" >&2; exit 2; }; TOKEN_FILE="$2"; shift 2 ;;
    --age-key-from) [ $# -ge 2 ] || { echo "create-cloud-host: --age-key-from needs a value" >&2; exit 2; }; AGE_SRC="$2"; shift 2 ;;
    --preflight-only) PREFLIGHT_ONLY=1; shift ;;
    --then-install) THEN_INSTALL=1; shift ;;
    -h|--help) sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "create-cloud-host: unknown argument $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
bad() { printf '   FAIL %s\n' "$*" >&2; PROBLEMS=$((PROBLEMS + 1)); }
# die says what has and has not happened yet, because the two states differ by an hourly bill.
die() { printf '\ncreate-cloud-host: %s\n' "$*" >&2; printf '   phase stopped after %ss\n' "$((SECONDS - PHASE_T0))" >&2; exit 1; }

PROBLEMS=0
PHASE_T0=0

# Each phase reports how long it took, so a slow provision is visible without a second run.
phase_begin() { say "$*"; PHASE_T0=$SECONDS; }
phase_end() { printf '   took %ss\n' "$((SECONDS - PHASE_T0))"; }

# ---------------------------------------------------------------------------------------
# Arguments.
# ---------------------------------------------------------------------------------------

if [ -z "$CONFIRM" ]; then
  echo "create-cloud-host: --confirm $EXPECT_CONFIRM is required: it is the only thing that says a machine may be rented" >&2
  exit 2
fi
if [ "$CONFIRM" != "$EXPECT_CONFIRM" ]; then
  echo "create-cloud-host: --confirm names '$CONFIRM', not '$EXPECT_CONFIRM'; refusing, nothing was created" >&2
  exit 2
fi

# Both are interpolated into the API request body below, so keep them to what a region and a
# type id are made of. A value the API would reject is refused here instead, before a call.
for pair in "region:$REGION" "type:$TYPE"; do
  value=${pair#*:}
  case "$value" in
    ""|*[!a-z0-9-]*) echo "create-cloud-host: ${pair%%:*} '$value' is not a region or type id (letters, digits, dashes)" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------------------
# Phase 1: preflight. Read-only: every call here is a GET, and --preflight-only stops at the
# end of it. Nothing is rented, so a failure costs nothing.
# ---------------------------------------------------------------------------------------

phase_begin "Preflight"
echo "   read-only: no step in this phase creates or changes anything"

# ---------------------------------------------------------------------------------------
# The API token. It is read once into a shell variable and stays out of every command line,
# every child's environment and every file this script writes; linode-api.sh owns that rule
# and the request itself, so it is the one place to read when checking it.
# ---------------------------------------------------------------------------------------

# shellcheck source=linode-api.sh disable=SC1091
. "$HERE/linode-api.sh"

if ! read_token; then
  bad "cannot read a Linode API token from $TOKEN_FILE. Patrick has to create a Linode Personal Access Token scoped to Linodes: Read/Write only, with an expiry, put it in sops as 'linode-api-token', and switch hermes so sops writes this file. Nothing was created"
elif [ -z "$TOKEN" ]; then
  bad "$TOKEN_FILE is readable but holds no token; nothing was created"
else
  ok "read the API token from $TOKEN_FILE (never printed)"
fi

command -v "$JQ" >/dev/null 2>&1 || bad "jq is not on PATH; it reads the API's answers, so nothing can be checked"
command -v "$CURL" >/dev/null 2>&1 || bad "curl is not on PATH; nothing was created"
command -v "$NC" >/dev/null 2>&1 || bad "nc is not on PATH; the ssh port could not be waited for"

# The token's own check: /v4/profile answers for any valid token, and 401 is the token itself
# rather than the request. A token scoped to Linodes cannot read /v4/account; profile is the
# one endpoint every scope can read.
API_OK=0
if [ -z "$TOKEN" ]; then
  warn "skipping the API checks: there is no token to send"
elif ! api GET /v4/profile; then
  bad "could not reach the Linode API at $API_BASE; nothing was created"
elif [ "$API_STATUS" = 200 ]; then
  API_OK=1
  ok "the API accepts the token (GET /v4/profile 200)"
else
  # The body is not printed: an error from the API is about the token, and the token is
  # exactly what must not end up in a log.
  bad "the Linode API refused GET /v4/profile with HTTP $API_STATUS. The token is expired, revoked, or not a Linode token; create a new one (Linodes: Read/Write, with an expiry) and put it in sops. Nothing was created"
fi
if [ "$API_OK" = 0 ] && [ -n "$TOKEN" ]; then
  warn "skipping the instance, region and type checks: they would all fail the same way"
fi

# A Linode is rented by label, and two machines with one label is the state where the next
# script cannot tell which is the pool's. The filter is server-side, so a page of somebody
# else's instances is not downloaded and grepped.
INSTANCE_ID=""
INSTANCE_IPV4=""
if [ "$API_OK" = 1 ]; then
  if ! api GET "/v4/linode/instances?page_size=500" "" '{"label":"pm-vm-cloud"}'; then
    bad "could not list Linodes at $API_BASE; cannot tell whether a pm-vm-cloud exists, so nothing is created"
  elif [ "$API_STATUS" != 200 ]; then
    bad "GET /v4/linode/instances answered HTTP $API_STATUS; cannot tell whether a pm-vm-cloud exists, so nothing is created"
  else
    # The server was asked for one label, and its answer is not taken on trust: if a row with
    # another label comes back, the filter was not applied (or not sent) and this list is the
    # account, not the pool's machines. bifrost lives in this account; a create that read the
    # whole account would refuse for the wrong reason, and the same mistake in delete would
    # pick somebody else's machine. So a mismatched row stops everything, and says so.
    foreign=$(label_mismatches "$LABEL")
    existing=$(json '.data | length' 2>/dev/null) || existing=""
    if [ -n "$foreign" ]; then
      bad "the API returned Linode(s) that do not carry the label $LABEL ($(printf '%s' "$foreign" | tr '\n' ' ')), so its label filter was not applied. Nothing was created: this script will not guess which machine is the pool's"
    else
      case "$existing" in
        0)
          ok "no Linode is labelled $LABEL, and nothing else came back"
          ;;
        ''|*[!0-9]*)
          bad "the instance list came back in a shape this script cannot read; refusing to create a second machine"
          ;;
        *)
          # The ids are worth printing: the one to delete is the one the operator recognises.
          bad "a Linode labelled $LABEL already exists (id $(json '.data[0].id' 2>/dev/null), $(json '.data[0].status' 2>/dev/null)); nothing was created. Use it, or delete it first with delete-cloud-host.sh"
          ;;
      esac
    fi
  fi
fi

# A tailnet name is handed out once. While any record called pm-vm-cloud exists, the new
# machine joins as pm-vm-cloud-1, and install-cloud-host.sh's trust phase -- which adds the
# control host's remote by name -- then points at a name this machine does not answer to. So
# every record is a refusal, online or offline, and pm-vm-cloud-N counts as the same
# collision one install later. The same check install-cloud-host.sh makes, made here so a
# machine is not rented and then found unusable.
ts_status=$("$TAILSCALE" status 2>/dev/null) || ts_status=""
if [ -z "$ts_status" ]; then
  bad "cannot read tailscale status on hermes; refusing to rent a machine that may have to join as pm-vm-cloud-1"
else
  ts_nodes=$(printf '%s\n' "$ts_status" \
    | grep -E "^[^[:space:]]+[[:space:]]+pm-vm-cloud(-[0-9]+)?[[:space:]]" \
    | sed -E 's/^([^[:space:]]+)[[:space:]]+(pm-vm-cloud(-[0-9]+)?).*/\2 (\1)/' \
    | tr '\n' ' ' || true)
  ts_nodes=${ts_nodes% }
  if [ -z "$ts_nodes" ]; then
    ok "no $LABEL record on the tailnet; the name is free"
  else
    bad "an old $LABEL node still holds the name ($ts_nodes); the new machine would join as $LABEL-1 and the install would refuse. Remove it in the Tailscale admin console (Machines); an ephemeral record also goes on its own, 18-79 minutes after its machine is gone. Nothing was created"
  fi
fi

# The key the new machine is reached with: the install connects as root with hermes's own
# key, so it has to be root's authorized_keys from the first boot.
root_key=""
if [ ! -f "$PUBKEY" ]; then
  bad "$PUBKEY does not exist; the new machine's root would have no key to log in with"
else
  # Only the type and the key go into the request: a trailing comment is cosmetic and would
  # only be another thing to escape.
  root_key=$(awk 'NF >= 2 { print $1 " " $2; exit }' "$PUBKEY")
  case "$root_key" in
    ssh-*" "*|ecdsa-*" "*) ok "hermes has a public key to put on the new machine" ;;
    *) root_key=""; bad "$PUBKEY does not hold an SSH public key" ;;
  esac
fi

# The region and the type are checked against the account's own lists, not assumed: a typo
# otherwise comes back as a 400 with a body nobody reads, and the price is worth saying out
# loud before a machine is rented.
REGION_LABEL=""
TYPE_SUMMARY=""
TYPE_MONTHLY=""
TYPE_HOURLY=""
if [ "$API_OK" = 1 ]; then
  if ! api GET "/v4/regions?page_size=500"; then
    bad "could not read the region list from $API_BASE"
  elif [ "$API_STATUS" != 200 ]; then
    bad "GET /v4/regions answered HTTP $API_STATUS; cannot check the region"
  elif ! json '.data[] | select(.id == "'"$REGION"'") | .id' | grep -qx "$REGION"; then
    bad "the Linode API has no region '$REGION'; nothing was created"
  else
    REGION_LABEL=$(json '.data[] | select(.id == "'"$REGION"'") | .label' 2>/dev/null | head -n 1)
    ok "region $REGION${REGION_LABEL:+ ($REGION_LABEL)} exists"
  fi

  if ! api GET "/v4/linode/types?page_size=500"; then
    bad "could not read the type list from $API_BASE"
  elif [ "$API_STATUS" != 200 ]; then
    bad "GET /v4/linode/types answered HTTP $API_STATUS; cannot check the type"
  elif ! json '.data[] | select(.id == "'"$TYPE"'") | .id' | grep -qx "$TYPE"; then
    bad "the Linode API has no type '$TYPE'; nothing was created"
  else
    TYPE_SUMMARY=$(json '.data[] | select(.id == "'"$TYPE"'") | "\(.vcpus) vCPU, \(.memory / 1024 | floor) GiB RAM, \(.disk / 1024 | floor) GiB disk"' 2>/dev/null | head -n 1)
    TYPE_MONTHLY=$(json '.data[] | select(.id == "'"$TYPE"'") | .price.monthly' 2>/dev/null | head -n 1)
    TYPE_HOURLY=$(json '.data[] | select(.id == "'"$TYPE"'") | .price.hourly' 2>/dev/null | head -n 1)
    case "$TYPE_MONTHLY$TYPE_HOURLY" in
      ''|*[!0-9.]*)
        bad "could not read the price of type $TYPE; refusing to rent a machine at an unknown price"
        ;;
      *)
        ok "type $TYPE exists: $TYPE_SUMMARY, \$$TYPE_MONTHLY/month, \$$TYPE_HOURLY/hour"
        ;;
    esac
  fi
fi

# --then-install has one extra requirement, and it is checked here rather than after the
# machine exists: a Linode with no age key on it cannot be switched, so it would be deleted
# unused.
if [ "$THEN_INSTALL" = 1 ]; then
  if [ -z "$AGE_SRC" ]; then
    bad "--then-install needs --age-key-from root@<host-with-the-sops-key>; install-cloud-host.sh cannot finish without it"
  fi
  if [ ! -x "$INSTALL_SCRIPT" ]; then
    bad "$INSTALL_SCRIPT is missing or not executable; --then-install has nothing to run"
  fi
fi

if [ "$PROBLEMS" -ne 0 ]; then
  echo
  echo "preflight FAILED with $PROBLEMS problem(s); nothing was created, and nothing is billing." >&2
  printf '   took %ss\n' "$((SECONDS - PHASE_T0))" >&2
  exit 1
fi

# What is about to be rented, said before it is: the panel used to show this on the order
# form, and the price is the part that matters.
printf 'about to create: %s in %s, %s, image %s, no Cloud Firewall\n' "$LABEL" "$REGION" "$TYPE" "$IMAGE"
printf '                 %s, first boot bills hourly (about $%s/hour)\n' "$TYPE_SUMMARY" "$TYPE_HOURLY"
phase_end

if [ "$PREFLIGHT_ONLY" = 1 ]; then
  echo
  echo "preflight OK; nothing was created, and --preflight-only stops here"
  exit 0
fi

# created_note is printed by every failure from here on: the machine exists, and what matters
# is that it keeps billing until somebody deletes it.
created_note() {
  printf '   the Linode exists: id %s%s, and it bills hourly until it is deleted.\n' \
    "$INSTANCE_ID" "${INSTANCE_IPV4:+, $INSTANCE_IPV4}"
  printf '   delete it with: scripts/phillymasters/delete-cloud-host.sh --confirm delete-pm-vm-cloud\n'
}
die_created() {
  printf '\ncreate-cloud-host: %s\n' "$*" >&2
  created_note >&2
  printf '   phase stopped after %ss\n' "$((SECONDS - PHASE_T0))" >&2
  exit 1
}

# ---------------------------------------------------------------------------------------
# Phase 2: create. From here a machine exists and bills hourly, whatever happens next.
# ---------------------------------------------------------------------------------------

phase_begin "Creating the Linode"

# The API requires a root password and this one is never meant to be used: NixOS replaces it
# within minutes (the install stages hermes's key as root's authorized_keys and the
# configuration sets its own password state), and it is discarded from this shell as soon as
# the request has been sent. It is built from /dev/urandom rather than a word, and it is
# never printed, logged, or written to a file. The four-character prefix only satisfies the
# API's "upper, lower, digit, symbol" rule.
ROOT_PASS="Aa1!$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"

body=$(printf '{"label":"%s","region":"%s","type":"%s","image":"%s","root_pass":"%s","authorized_keys":["%s"],"booted":true,"tags":["%s"]}' \
  "$LABEL" "$REGION" "$TYPE" "$IMAGE" "$ROOT_PASS" "$root_key" "$TAG")

if ! api POST /v4/linode/instances "$body"; then
  unset ROOT_PASS body
  die "the request to create the Linode did not complete. If it did reach Linode, a Linode labelled $LABEL now exists and bills hourly: check https://cloud.linode.com before retrying, and delete it with delete-cloud-host.sh if it is there"
fi
unset ROOT_PASS body

if [ "$API_STATUS" != 200 ]; then
  # The body is not printed: it can echo parts of the request, and the request held a
  # password. The status and the label are enough to act on.
  die "the Linode API answered HTTP $API_STATUS to the create request. Nothing is recorded as created; check https://cloud.linode.com for a Linode labelled $LABEL before retrying, because a timeout can report failure for a request that went through"
fi

INSTANCE_ID=$(json '.id' 2>/dev/null) || INSTANCE_ID=""
case "$INSTANCE_ID" in
  ''|*[!0-9]*) die "the create request was accepted but its answer had no instance id. Check https://cloud.linode.com: a Linode labelled $LABEL may exist and bill hourly; delete it with delete-cloud-host.sh if so" ;;
esac
INSTANCE_IPV4=$(json '.ipv4[0] // empty' 2>/dev/null) || INSTANCE_IPV4=""

# The created instance is checked against the request, exactly as the preflight checks the
# list: the answer is the only description of what now exists, and a body that was dropped or a
# request that landed elsewhere must not go on to be installed as the pool's machine.
mismatch=""
[ "$(json '.label' 2>/dev/null)" = "$LABEL" ] || mismatch="$mismatch label=$(json '.label' 2>/dev/null)"
[ "$(json '.region' 2>/dev/null)" = "$REGION" ] || mismatch="$mismatch region=$(json '.region' 2>/dev/null)"
[ "$(json '.type' 2>/dev/null)" = "$TYPE" ] || mismatch="$mismatch type=$(json '.type' 2>/dev/null)"
[ "$(json '.image' 2>/dev/null)" = "$IMAGE" ] || mismatch="$mismatch image=$(json '.image' 2>/dev/null)"
if [ -n "$mismatch" ]; then
  die_created "the API answered the create with an instance that does not match the request:$mismatch (wanted label=$LABEL region=$REGION type=$TYPE image=$IMAGE). It may not be the machine that was asked for; check the account before installing anything on it"
fi
ok "created Linode id $INSTANCE_ID (label $LABEL, $REGION, $TYPE), booting"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 3: wait. Provisioning is the provider's, from here: poll the instance until it is
# running, then wait for sshd's port. Neither answers the question "is it installed"; that is
# install-cloud-host.sh's preflight.
# ---------------------------------------------------------------------------------------

phase_begin "Waiting for the Linode to be running"

STATUS=""
deadline=$((SECONDS + RUNNING_TIMEOUT))
while :; do
  if ! api GET "/v4/linode/instances/$INSTANCE_ID"; then
    die_created "lost contact with the Linode API while waiting for the machine to boot"
  fi
  case "$API_STATUS" in
    200) ;;
    404) die_created "the instance is no longer listed (HTTP 404); it was deleted while it was booting" ;;
    *) die_created "the instance check answered HTTP $API_STATUS while waiting for the machine to boot" ;;
  esac
  STATUS=$(json '.status' 2>/dev/null) || STATUS=""
  INSTANCE_IPV4=$(json '.ipv4[0] // empty' 2>/dev/null) || INSTANCE_IPV4=""
  case "$STATUS" in
    running) break ;;
    deleting|deleted) die_created "the instance is '$STATUS'; it will not boot" ;;
  esac
  if [ "$SECONDS" -ge "$deadline" ]; then
    die_created "the instance is still '${STATUS:-unknown}' after ${RUNNING_TIMEOUT}s; it has not been running long enough for the install to reach it"
  fi
  sleep "$POLL_INTERVAL"
done

case "$INSTANCE_IPV4" in
  '') die_created "the instance is running but has no IPv4 address in its record" ;;
esac
ok "running at $INSTANCE_IPV4"
phase_end

phase_begin "Waiting for ssh on $INSTANCE_IPV4"

# The port, not a login: the image's root key is hermes's key, but the install's own preflight
# is what proves that, and it runs next. A closed port means cloud-init has not finished
# writing authorized_keys; a refusal means something is listening and is not sshd.
deadline=$((SECONDS + SSH_PORT_TIMEOUT))
while :; do
  if "$NC" -z -w 5 "$INSTANCE_IPV4" 22 >/dev/null 2>&1; then
    break
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    die_created "nothing answers on port 22 at $INSTANCE_IPV4 after ${SSH_PORT_TIMEOUT}s. The machine is running and billing; the provider's console may show why sshd did not start"
  fi
  sleep "$POLL_INTERVAL"
done
ok "ssh port 22 answers at $INSTANCE_IPV4"
phase_end

# ---------------------------------------------------------------------------------------
# Done, and optionally on to the install.
# ---------------------------------------------------------------------------------------

INSTALL_CMD="scripts/phillymasters/install-cloud-host.sh --target root@$INSTANCE_IPV4 --age-key-from root@${AGE_SRC#root@} --confirm root@$INSTANCE_IPV4"
if [ -z "$AGE_SRC" ]; then
  INSTALL_CMD="scripts/phillymasters/install-cloud-host.sh --target root@$INSTANCE_IPV4 --age-key-from root@<host-with-the-sops-key> --confirm root@$INSTANCE_IPV4"
fi

if [ "$THEN_INSTALL" = 0 ]; then
  say "Created"
  printf 'id:     %s\n' "$INSTANCE_ID"
  printf 'ipv4:   %s\n' "$INSTANCE_IPV4"
  printf 'region: %s\n' "$REGION"
  printf 'type:   %s (%s)\n' "$TYPE" "$TYPE_SUMMARY"
  printf 'image:  %s, no Cloud Firewall\n\n' "$IMAGE"
  printf 'The Linode is running and billing by the hour. Next, install NixOS on it:\n\n'
  printf '  %s\n\n' "$INSTALL_CMD"
  printf 'It changes nothing until its own preflight passes, and the Linode is deleted at the\n'
  printf 'end of the game with delete-cloud-host.sh, after retire-cloud-host.sh.\n'
  exit 0
fi

phase_begin "Installing NixOS (install-cloud-host.sh)"

# The confirm word is passed here rather than typed again because it is the same machine the
# operator just agreed to rent: install-cloud-host.sh's --confirm exists so a *different*
# address cannot be installed by a stale command line, and this command line's address was
# read from the instance the API just created.
if ! "$INSTALL_SCRIPT" \
      --target "root@$INSTANCE_IPV4" \
      --confirm "root@$INSTANCE_IPV4" \
      --age-key-from "$AGE_SRC"; then
  die_created "install-cloud-host.sh failed; it says what state the machine is in. The machine is running and billing"
fi
phase_end

say "Done"
printf 'Linode id %s at %s is installed as pm-vm-cloud.\n' "$INSTANCE_ID" "$INSTANCE_IPV4"
printf 'Next: create or move the pool container onto it (hosts/phillymasters/README.md).\n'
