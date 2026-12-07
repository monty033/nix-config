#!/usr/bin/env bash
# Tests for scripts/phillymasters/create-cloud-host.sh and delete-cloud-host.sh.
#
# No real Linode is created or deleted and the Linode API is never contacted: curl is a stub
# that answers from the scenario each test sets, so the scripts run their real code paths
# against a fake API. ssh, tailscale and nc are stubs for the same reason.
#
# What these tests cannot prove: that the real API accepts the request these scripts build.
# No call was made against Linode, read-only or otherwise, so the first real run is the one
# that answers that. See hosts/phillymasters/README.md.
#
# Every case also asserts the API token is nowhere in the stub's argv, in the scripts' stdout
# or in their stderr; the fake token makes that a greppable string.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd -P)
SCRIPTS=$REPO/scripts/phillymasters
if [ ! -f "$SCRIPTS/create-cloud-host.sh" ]; then
  echo "FAIL: $SCRIPTS/create-cloud-host.sh not found; run this from the repository's tests/" >&2
  exit 1
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pm-linode-api-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

TOKEN_VALUE="linode-fake-token-0123456789abcdef"
ARGV_LOG=$tmp/curl-argv.log
CONFIG_LOG=$tmp/curl-config.log
STATE=$tmp/state
mkdir -p "$tmp/bin" "$STATE"
# Where the stubs record what they were given: one argv log and one config log per run, and
# one marker for the delete that a later GET must answer 404 for.
export FAKE_ARGV_LOG=$ARGV_LOG FAKE_CONFIG_LOG=$CONFIG_LOG FAKE_STATE=$STATE
printf '%s\n' "$TOKEN_VALUE" > "$tmp/token"
chmod 600 "$tmp/token"
cat > "$tmp/id_ed25519.pub" <<'KEY'
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTheTestsOnly test@hermes
KEY

pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------------------
# The stubs.
# ---------------------------------------------------------------------------------------

cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Fake curl. Records its argv (to prove the token is not there), reads the --config stream
# (where the token must be), and answers from the environment the test set. It prints the
# body and then the status code, which is what the scripts' -w asks a real curl for.
set -uo pipefail
argv=("$@")
method=GET
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    --max-time|-w|-K|-o) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
config=$(cat)

path=${url#*://}
path=/${path#*/}
path=${path%%\?*}

{
  printf '%s\n' "=== $method $path"
  printf 'arg %q\n' "${argv[@]}"
} >> "${FAKE_ARGV_LOG:?}"
{
  printf '%s\n' "=== $method $path"
  printf '%s\n' "$config"
} >> "${FAKE_CONFIG_LOG:?}"

emit() { printf '%s\n%s\n' "$1" "${2:-200}"; }

list_body=${FAKE_LIST_BODY:-}
[ -n "$list_body" ] || list_body='{"data":[]}'
regions_body=${FAKE_REGIONS_BODY:-}
[ -n "$regions_body" ] || regions_body='{"data":[{"id":"us-east","label":"Newark, NJ"},{"id":"us-west","label":"Fremont, CA"}]}'
types_body=${FAKE_TYPES_BODY:-}
[ -n "$types_body" ] || types_body='{"data":[{"id":"g6-standard-1","vcpus":1,"memory":2048,"disk":51200,"price":{"hourly":0.018,"monthly":12}}]}'

case "$method $path" in
  "GET /v4/profile")
    emit '{"username":"fake-account"}' "${FAKE_PROFILE_STATUS:-200}"
    ;;
  "GET /v4/linode/instances")
    emit "$list_body" "${FAKE_LIST_STATUS:-200}"
    ;;
  "POST /v4/linode/instances")
    if [ "${FAKE_CREATE_STATUS:-200}" = 200 ]; then
      emit "{\"id\":${FAKE_CREATE_ID:-4242},\"label\":\"pm-vm-cloud\",\"status\":\"provisioning\",\"ipv4\":[\"${FAKE_IPV4:-198.51.100.10}\"]}" 200
    else
      emit '{"errors":[{"reason":"fake failure"}]}' "$FAKE_CREATE_STATUS"
    fi
    ;;
  "GET /v4/regions")
    emit "$regions_body" "${FAKE_REGIONS_STATUS:-200}"
    ;;
  "GET /v4/linode/types")
    emit "$types_body" "${FAKE_TYPES_STATUS:-200}"
    ;;
  "GET /v4/linode/instances/"*)
    if [ -e "$FAKE_STATE/deleted" ]; then
      emit '{"errors":[{"reason":"Not found"}]}' 404
    else
      emit "{\"id\":${FAKE_CREATE_ID:-4242},\"status\":\"${FAKE_INSTANCE_STATUS:-running}\",\"ipv4\":[\"${FAKE_IPV4:-198.51.100.10}\"]}" "${FAKE_INSTANCE_GET_STATUS:-200}"
    fi
    ;;
  "DELETE /v4/linode/instances/"*)
    : > "$FAKE_STATE/deleted"
    emit '{}' "${FAKE_DELETE_STATUS:-200}"
    ;;
  *)
    emit '{"errors":[{"reason":"the fake API has no such route"}]}' 404
    ;;
esac
STUB

cat > "$tmp/bin/ssh" <<'STUB'
#!/usr/bin/env bash
# Fake ssh: succeeds or fails for the two hosts the scripts name, and answers the one list
# command each of them asks for. The scripts feed a bash script on stdin, so the answers are
# chosen by what that script contains.
set -uo pipefail
host=""
for a in "$@"; do
  case "$a" in root@*) host=${a#root@} ;; esac
done
last=${!#}
case "$host" in
  pm-vm-cloud)
    case "${FAKE_SSH_CLOUD:-ok}" in
      ok) ;;
      hostkey)
        printf '%s\n' "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@" \
          "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @" >&2
        exit 255
        ;;
      *) exit 255 ;;
    esac
    if [ "$last" = true ]; then exit 0; fi
    script=$(cat)
    case "$script" in
      *"incus list"*) printf '%s' "${FAKE_CLOUD_INSTANCES:-}" ;;
    esac
    exit 0
    ;;
  pm-vm-home)
    [ "${FAKE_SSH_HOME:-ok}" = ok ] || exit 255
    if [ "$last" = true ]; then exit 0; fi
    script=$(cat)
    case "$script" in
      *"incus remote list"*) printf '%s\n' "${FAKE_HOME_REMOTES:-}" ;;
    esac
    exit 0
    ;;
  *)
    exit 255
    ;;
esac
STUB

cat > "$tmp/bin/tailscale" <<'STUB'
#!/usr/bin/env bash
# Fake tailscale status: one ordinary node, plus pm-vm-cloud when the test says the name is
# taken.
set -uo pipefail
case "${FAKE_TAILSCALE:-free}" in
  error) exit 1 ;;
  taken)
    printf '%s\n' \
      '100.64.0.1    hermes        fake@linux  linux  -' \
      '100.64.0.9    pm-vm-cloud   fake@linux  linux  -'
    ;;
  taken1)
    printf '%s\n' '100.64.0.9    pm-vm-cloud-1 fake@linux  linux  -'
    ;;
  *)
    printf '%s\n' '100.64.0.1    hermes        fake@linux  linux  -'
    ;;
esac
STUB

cat > "$tmp/bin/nc" <<'STUB'
#!/usr/bin/env bash
# Fake nc -z: port 22 answers.
exit "${FAKE_NC_STATUS:-0}"
STUB

cat > "$tmp/bin/install-cloud-host.sh" <<'STUB'
#!/usr/bin/env bash
# Stands in for install-cloud-host.sh: records the arguments --then-install handed it, and
# fails when FAKE_INSTALL_STATUS is set.
set -uo pipefail
printf '%s\n' "$@" > "${FAKE_INSTALL_ARGV:?}"
exit "${FAKE_INSTALL_STATUS:-0}"
STUB

chmod +x "$tmp/bin/curl" "$tmp/bin/ssh" "$tmp/bin/tailscale" "$tmp/bin/nc" \
  "$tmp/bin/install-cloud-host.sh"

# run_case <label> <expected exit: 0|1> <command...>
# Runs one script, keeps stdout in $tmp/out and stderr in $tmp/err, and checks the exit status
# and the token on the way out. The FAKE_* variables a case exports reach the stubs because
# bash hands a function's prefix assignments to its children.
run_case() {
  local label=$1 want=$2 rc=0
  shift 2
  "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
  if [ "$want" = 0 ] && [ "$rc" != 0 ]; then
    printf 'FAIL: %s: expected success, got exit %s\n' "$label" "$rc" >&2
    sed 's/^/  out: /' "$tmp/out" >&2
    sed 's/^/  err: /' "$tmp/err" >&2
    exit 1
  fi
  if [ "$want" != 0 ] && [ "$rc" = 0 ]; then
    printf 'FAIL: %s: expected a refusal, got exit 0\n' "$label" >&2
    sed 's/^/  out: /' "$tmp/out" >&2
    exit 1
  fi
  # The token must not be in any process's command line. The stub writes its argv here.
  if grep -Fq -- "$TOKEN_VALUE" "$ARGV_LOG"; then
    printf 'FAIL: %s: the API token appeared in curl argv:\n' "$label" >&2
    grep -F -- "$TOKEN_VALUE" "$ARGV_LOG" >&2
    exit 1
  fi
  if grep -Fq -- "$TOKEN_VALUE" "$tmp/out" "$tmp/err"; then
    printf 'FAIL: %s: the API token appeared in the output\n' "$label" >&2
    exit 1
  fi
  pass "$label"
}

contains() { # <file> <text>
  grep -Fq -- "$2" "$1" || { printf 'FAIL: expected "%s" in %s:\n' "$2" "$1" >&2; sed 's/^/  /' "$1" >&2; exit 1; }
}
not_contains() { # <file> <text>
  if grep -Fq -- "$2" "$1"; then
    printf 'FAIL: did not expect "%s" in %s:\n' "$2" "$1" >&2
    grep -F -- "$2" "$1" >&2
    exit 1
  fi
}
no_post() {
  if grep -Fq '=== POST /v4/linode/instances' "$ARGV_LOG"; then
    printf 'FAIL: a create request was sent where the script should have refused:\n' >&2
    cat "$ARGV_LOG" >&2
    exit 1
  fi
}
no_delete() {
  if grep -Fq '=== DELETE' "$ARGV_LOG"; then
    printf 'FAIL: a delete request was sent where the script should have refused:\n' >&2
    cat "$ARGV_LOG" >&2
    exit 1
  fi
}
reset() {
  : > "$ARGV_LOG"
  : > "$CONFIG_LOG"
  rm -f "$STATE/deleted"
  : > "$tmp/out"
  : > "$tmp/err"
}

run_create() {
  ( cd "$REPO" && \
    CURL="$tmp/bin/curl" NC="$tmp/bin/nc" TAILSCALE="$tmp/bin/tailscale" \
    PUBKEY="$tmp/id_ed25519.pub" LINODE_API_BASE="http://api.test" \
    INSTALL_SCRIPT="${INSTALL_SCRIPT:-$SCRIPTS/install-cloud-host.sh}" \
    RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-60}" POLL_INTERVAL=0 \
    "$SCRIPTS/create-cloud-host.sh" --token-file "$tmp/token" "$@" )
}

run_delete() {
  ( cd "$REPO" && \
    CURL="$tmp/bin/curl" SSH="$tmp/bin/ssh" TAILSCALE="$tmp/bin/tailscale" \
    LINODE_API_BASE="http://api.test" DELETE_TIMEOUT="${DELETE_TIMEOUT:-60}" POLL_INTERVAL=0 \
    KNOWN_HOSTS="$KNOWN_HOSTS_FILE" \
    "$SCRIPTS/delete-cloud-host.sh" --token-file "$tmp/token" "$@" )
}

# ---------------------------------------------------------------------------------------
# create-cloud-host.sh
# ---------------------------------------------------------------------------------------

reset
FAKE_LIST_BODY='{"data":[]}' run_case "create: happy path" 0 run_create --confirm create-pm-vm-cloud
contains "$tmp/out" "created Linode id 4242"
contains "$tmp/out" "running at 198.51.100.10"
contains "$tmp/out" "scripts/phillymasters/install-cloud-host.sh --target root@198.51.100.10"
contains "$tmp/out" "--confirm root@198.51.100.10"
contains "$tmp/out" "\$12/month"
grep -Fq '=== POST /v4/linode/instances' "$ARGV_LOG" || fail "create: no POST was sent"
grep -Fq 'header = "Authorization: Bearer '"$TOKEN_VALUE"'"' "$CONFIG_LOG" \
  || fail "create: the token did not reach curl on stdin, where it belongs"
# The request body is escaped for curl's config syntax; unescaping the quotes again makes the
# JSON readable for the assertions below without pretending the script did not escape it.
sed 's/\\"/"/g' "$CONFIG_LOG" > "$tmp/requests"
contains "$tmp/requests" '"image":"linode/debian12"'
contains "$tmp/requests" '"booted":true'
contains "$tmp/requests" '"tags":["philly-masters"]'
contains "$tmp/requests" '"label":"pm-vm-cloud"'
contains "$tmp/requests" '"region":"us-east"'
contains "$tmp/requests" '"type":"g6-standard-1"'
contains "$tmp/requests" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeKeyForTheTestsOnly"

# The throwaway root password is in the request and nowhere else.
root_pass=$(sed -n 's/.*"root_pass":"\([^"]*\)".*/\1/p' "$tmp/requests" | head -n 1)
case "$root_pass" in
  ?????????????*) pass "create: the request carried a generated root password" ;;
  *) fail "create: the create request had no root password" ;;
esac
not_contains "$tmp/out" "$root_pass"
not_contains "$tmp/err" "$root_pass"
pass "create: the root password is not printed"

reset
FAKE_LIST_BODY='{"data":[{"id":777,"label":"pm-vm-cloud","status":"running"}]}' \
  run_case "create: a Linode labelled pm-vm-cloud already exists" 1 \
  run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "already exists (id 777, running)"
no_post

reset
FAKE_TAILSCALE=taken run_case "create: the tailnet name is taken" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "still holds the name"
no_post

reset
FAKE_PROFILE_STATUS=401 run_case "create: the token is refused" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "refused GET /v4/profile with HTTP 401"
no_post
# A token that is refused is not then sent to every other endpoint: one failure, not five.
if grep -Fq '=== GET /v4/linode/instances' "$ARGV_LOG"; then
  fail "create: the instance list was called after the token was refused"
fi
pass "create: no further API calls after the token was refused"

reset
RUNNING_TIMEOUT=0 FAKE_INSTANCE_STATUS=provisioning \
  run_case "create: the Linode never reaches running" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "the Linode exists: id 4242, 198.51.100.10, and it bills hourly"
contains "$tmp/err" "delete-cloud-host.sh --confirm delete-pm-vm-cloud"
contains "$tmp/err" "still 'provisioning' after 0s"

reset
FAKE_LIST_BODY='{"data":[]}' INSTALL_SCRIPT="$tmp/bin/install-cloud-host.sh" \
  FAKE_INSTALL_ARGV="$tmp/install-argv" \
  run_case "create: --then-install hands over with the same address" 0 \
  run_create --confirm create-pm-vm-cloud --then-install --age-key-from root@pm-vm-home
contains "$tmp/install-argv" "--target
root@198.51.100.10"
contains "$tmp/install-argv" "--confirm
root@198.51.100.10"
contains "$tmp/install-argv" "--age-key-from
root@pm-vm-home"
contains "$tmp/out" "is installed as pm-vm-cloud"

reset
FAKE_LIST_BODY='{"data":[]}' INSTALL_SCRIPT="$tmp/bin/install-cloud-host.sh" \
  FAKE_INSTALL_ARGV="$tmp/install-argv" FAKE_INSTALL_STATUS=1 \
  run_case "create: --then-install reports an install that failed" 1 \
  run_create --confirm create-pm-vm-cloud --then-install --age-key-from root@pm-vm-home
contains "$tmp/err" "install-cloud-host.sh failed"
contains "$tmp/err" "the Linode exists: id 4242"
contains "$tmp/err" "delete-cloud-host.sh --confirm delete-pm-vm-cloud"

reset
FAKE_LIST_BODY='{"data":[]}' run_case "create: --then-install without --age-key-from" 1 \
  run_create --confirm create-pm-vm-cloud --then-install
contains "$tmp/err" "--then-install needs --age-key-from"
no_post

reset
FAKE_LIST_BODY='{"data":[]}' run_case "create: --preflight-only" 0 \
  run_create --confirm create-pm-vm-cloud --preflight-only
contains "$tmp/out" "preflight OK; nothing was created"
no_post

reset
run_case "create: a wrong confirm word" 2 run_create --confirm delete-pm-vm-cloud
no_post

reset
run_case "create: the token file is missing" 1 run_create --confirm create-pm-vm-cloud --token-file "$tmp/no-such-token"
contains "$tmp/err" "cannot read a Linode API token from"
contains "$tmp/err" "Linodes: Read/Write only, with an expiry"
no_post

# ---------------------------------------------------------------------------------------
# delete-cloud-host.sh
# ---------------------------------------------------------------------------------------

KNOWN_HOSTS_FILE=$tmp/known_hosts

# The file holds the entries a real one would: the address of the machine being deleted, its
# name and MagicDNS FQDN, a neighbouring address that must survive (198.51.100.100 is not
# 198.51.100.10) and a different host.
seed_known_hosts() {
  cat > "$KNOWN_HOSTS_FILE" <<'KH'
198.51.100.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
198.51.100.100 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
pm-vm-cloud ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
pm-vm-cloud.example.ts.net ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD
bifrost ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE
KH
}

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  run_case "delete: happy path" 0 run_delete --confirm delete-pm-vm-cloud
grep -Fq '=== DELETE /v4/linode/instances/4242' "$ARGV_LOG" || fail "delete: no DELETE was sent"
contains "$tmp/out" "now answers 404; the Linode is gone"
contains "$tmp/out" "Linode 4242 (198.51.100.10) is deleted"
contains "$tmp/out" "login.tailscale.com/admin/machines"
if grep -Fq '198.51.100.10 ' "$KNOWN_HOSTS_FILE"; then
  fail "delete: the address is still in known_hosts"
fi
if grep -Fq 'pm-vm-cloud' "$KNOWN_HOSTS_FILE"; then
  fail "delete: pm-vm-cloud is still in known_hosts"
fi
grep -Fq '198.51.100.100 ' "$KNOWN_HOSTS_FILE" || fail "delete: the neighbouring address was removed from known_hosts"
grep -q '^bifrost ' "$KNOWN_HOSTS_FILE" || fail "delete: an unrelated known_hosts entry was removed"
pass "delete: known_hosts keeps the neighbours and loses this machine"

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[]}' run_case "delete: no Linode labelled pm-vm-cloud" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "there is no Linode labelled pm-vm-cloud"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":1,"label":"pm-vm-cloud","status":"running"},{"id":2,"label":"pm-vm-cloud","status":"offline"}]}' \
  run_case "delete: two Linodes labelled pm-vm-cloud" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "2 Linodes are labelled pm-vm-cloud (ids 1, 2)"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  FAKE_CLOUD_INSTANCES='phillymasters' \
  run_case "delete: the pool is still on the machine" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "still has Incus instance(s): phillymasters"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  FAKE_HOME_REMOTES='local
pm-vm-cloud' \
  run_case "delete: the control host still has the remote" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "pm-vm-home still has an Incus remote named pm-vm-cloud"
contains "$tmp/err" "retire-cloud-host.sh"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  FAKE_SSH_CLOUD=fail \
  run_case "delete: the machine does not answer ssh" 0 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "does not answer ssh, so it cannot be shown to be empty"
contains "$tmp/err" "Allowing the delete because the machine may already be broken"
contains "$tmp/out" "now answers 404"

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  FAKE_SSH_CLOUD=hostkey \
  run_case "delete: hermes refuses the host key" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "refuses pm-vm-cloud's host key, so the machine is up"
contains "$tmp/err" "ssh-keygen -R pm-vm-cloud"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  run_case "delete: --preflight-only" 0 run_delete --confirm delete-pm-vm-cloud --preflight-only
contains "$tmp/out" "preflight OK; nothing was deleted"
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  run_case "delete: a wrong confirm word" 2 run_delete --confirm create-pm-vm-cloud
no_delete

reset
seed_known_hosts
FAKE_LIST_BODY='{"data":[{"id":4242,"label":"pm-vm-cloud","status":"running","ipv4":["198.51.100.10"]}]}' \
  run_case "delete: the token file is missing" 1 run_delete --confirm delete-pm-vm-cloud --token-file "$tmp/no-such-token"
contains "$tmp/err" "cannot read a Linode API token from"
no_delete

printf '\nAll create/delete cloud host tests passed.\n'
