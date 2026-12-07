#!/usr/bin/env bash
# Tests for scripts/phillymasters/create-cloud-host.sh and delete-cloud-host.sh.
#
# No real Linode is created or deleted and the Linode API is never contacted: curl is a stub
# that answers from the scenario each test sets, so the scripts run their real code paths
# against a fake API. ssh, tailscale and nc are stubs for the same reason.
#
# Two things here exist because of the first real read-only API test (#651):
#
#   - the curl stub parses its --config stream with curl's own grammar, one directive per line,
#     and refuses a line that holds two. The bug was a config built by command substitution:
#     the newline was stripped and "header = ...header = ..." glued together, curl silently read
#     the first value and dropped the rest, so X-Filter was never sent and delete-cloud-host.sh
#     read bifrost as the machine to delete. The stub used to ignore the config entirely, which
#     is why every test passed while that was true.
#   - the stub's fake account always holds bifrost as a decoy, and the real curl test at the
#     bottom runs the actual curl binary against a local listener and checks the headers arrive
#     as separate headers, with the body.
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
LISTENER_PID=""
trap 'if [ -n "$LISTENER_PID" ]; then kill "$LISTENER_PID" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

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
# Fake curl. Parses the --config stream the way curl does -- one directive per line,
# key = "value", backslash escapes -- and refuses a line carrying two directives, which is the
# shape that broke the real thing. Records its argv (to prove the token is not there) and the
# raw config, then answers from the environment the test set.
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

raw_config=$(cat)

die() { printf 'curl-stub: %s\n' "$*" >&2; exit 97; }

trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# unquote <rest-of-line> sets VALUE. A quoted value is read to its closing quote, escapes
# included; anything but whitespace after that quote means the line holds a second directive.
unquote() {
  local s=$1 out="" i=1 n=${#1} c closed=0
  if [ "${s:0:1}" != '"' ]; then VALUE=$(trim "$s"); return 0; fi
  while [ "$i" -lt "$n" ]; do
    c=${s:i:1}
    if [ "$c" = '\' ]; then
      i=$((i+1))
      [ "$i" -lt "$n" ] || die "config line ends in a backslash: $s"
      c=${s:i:1}
      case "$c" in
        n) out+=$'\n' ;;
        t) out+=$'\t' ;;
        r) out+=$'\r' ;;
        '"') out+='"' ;;
        '\') out+='\' ;;
        *) die "config escape backslash-$c is not one curl knows: $s" ;;
      esac
      i=$((i+1))
      continue
    fi
    if [ "$c" = '"' ]; then
      i=$((i+1)); closed=1; break
    fi
    out+=$c
    i=$((i+1))
  done
  [ "$closed" = 1 ] || die "config line starts a quote it never closes: $s"
  if [ -n "$(trim "${s:i}")" ]; then
    die "two directives on one config line: $s"
  fi
  VALUE=$out
}

headers=()
data_binary=""
while IFS= read -r line || [ -n "$line" ]; do
  line=$(trim "$line")
  [ -n "$line" ] || continue
  case "$line" in '#'*) continue ;; esac
  key=$(trim "${line%%=*}")
  [ "$key" != "$line" ] || die "config line has no '=' in it: $line"
  unquote "$(trim "${line#*=}")"
  case "$key" in
    header) headers+=("$VALUE") ;;
    data-binary) data_binary=$VALUE ;;
    *) die "unexpected config directive '$key'" ;;
  esac
done <<< "$raw_config"

header_value() { # <name>
  local h name
  for h in "${headers[@]}"; do
    name=${h%%:*}
    if [ "${name,,}" = "${1,,}" ]; then
      printf '%s' "${h#*: }"
      return 0
    fi
  done
  return 1
}

path=${url#*://}
path=/${path#*/}
path=${path%%\?*}

{
  printf '%s\n' "=== $method $path"
  printf 'arg %q\n' "${argv[@]}"
} >> "${FAKE_ARGV_LOG:?}"
{
  printf '%s\n' "=== $method $path"
  printf '%s\n' "$raw_config"
} >> "${FAKE_CONFIG_LOG:?}"

emit() { printf '%s\n%s\n' "$1" "${2:-200}"; }

# The account always holds bifrost: the production Caddy front, untagged, and the machine the
# missing X-Filter exposed. Tests add instances around it with FAKE_EXTRA_INSTANCES.
account() {
  local decoy='{"id":1000,"label":"bifrost","status":"running","tags":[],"ipv4":["192.0.2.10"]}'
  local extra=${FAKE_EXTRA_INSTANCES:-}
  [ -n "$extra" ] || extra='[]'
  jq -c -n --argjson decoy "$decoy" --argjson extra "$extra" '[$decoy] + $extra'
}

list_response() {
  local filter label
  if [ "${FAKE_IGNORE_FILTER:-0}" = 1 ]; then
    account | jq -c '{data: .}'
    return 0
  fi
  if filter=$(header_value X-Filter); then
    label=$(printf '%s' "$filter" | jq -r '.label // empty' 2>/dev/null)
    if [ -n "$label" ]; then
      account | jq -c --arg l "$label" '{data: [.[] | select(.label == $l)]}'
      return 0
    fi
  fi
  # No usable X-Filter: this is what a real server answers, and the scripts must catch it.
  account | jq -c '{data: .}'
}

instance_response() { # <id>
  jq -c -n --argjson id "$1" \
    --arg label "${FAKE_GET_INSTANCE_LABEL:-pm-vm-cloud}" \
    --argjson tags "${FAKE_GET_INSTANCE_TAGS:-[\"philly-masters\"]}" \
    --arg status "${FAKE_INSTANCE_STATUS:-running}" \
    --arg ip "${FAKE_IPV4:-198.51.100.10}" \
    '{id:$id,label:$label,status:$status,tags:$tags,ipv4:[$ip]}'
}

regions_body=${FAKE_REGIONS_BODY:-}
[ -n "$regions_body" ] || regions_body='{"data":[{"id":"us-east","label":"Newark, NJ"},{"id":"us-west","label":"Fremont, CA"}]}'
types_body=${FAKE_TYPES_BODY:-}
[ -n "$types_body" ] || types_body='{"data":[{"id":"g6-standard-1","vcpus":1,"memory":2048,"disk":51200,"price":{"hourly":0.018,"monthly":12}}]}'

case "$method $path" in
  "GET /v4/profile")
    emit '{"username":"fake-account"}' "${FAKE_PROFILE_STATUS:-200}"
    ;;
  "GET /v4/linode/instances")
    emit "$(list_response)" "${FAKE_LIST_STATUS:-200}"
    ;;
  "POST /v4/linode/instances")
    if [ "${FAKE_CREATE_STATUS:-200}" != 200 ]; then
      emit '{"errors":[{"reason":"fake failure"}]}' "$FAKE_CREATE_STATUS"
      exit 0
    fi
    # The body is the request. A script whose config lost data-binary must fail here rather
    # than get an instance that happens to look right.
    [ -n "$data_binary" ] || die "the POST arrived with no body: data-binary was lost"
    if ! printf '%s' "$data_binary" | jq -e '
          .label == "pm-vm-cloud"
          and .region == "us-east"
          and .type == "g6-standard-1"
          and .image == "linode/debian12"
          and .tags == ["philly-masters"]
          and .booted == true
          and ((.root_pass // "") | length) >= 12' >/dev/null 2>&1; then
      die "the POST body is not the JSON this test expects: $data_binary"
    fi
    resp=$(printf '%s' "$data_binary" | jq -c --argjson id "${FAKE_CREATE_ID:-4242}" \
      --arg status provisioning --arg ip "${FAKE_IPV4:-198.51.100.10}" \
      '{id:$id,label:.label,region:.region,type:.type,image:.image,status:$status,tags:.tags,ipv4:[$ip]}')
    if [ -n "${FAKE_CREATE_ECHO_LABEL:-}" ]; then
      resp=$(printf '%s' "$resp" | jq -c --arg l "$FAKE_CREATE_ECHO_LABEL" '.label = $l')
    fi
    emit "$resp" 200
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
      emit "$(instance_response "${path##*/}")" "${FAKE_INSTANCE_GET_STATUS:-200}"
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

# One pm-vm-cloud instance, tagged the way create-cloud-host.sh tags it.
TAGGED_CLOUD='[{"id":4242,"label":"pm-vm-cloud","status":"running","tags":["philly-masters"],"ipv4":["198.51.100.10"]}]'

# ---------------------------------------------------------------------------------------
# The stub's config parser
# ---------------------------------------------------------------------------------------

# (a) The shape that broke #651: a config built by command substitution, so the newline was
# stripped and the next directive was glued on. curl reads the first quoted value and silently
# drops the rest; this stub must not, or the bug can come back unseen.
reset
if printf '%s\n' 'header = "Content-Type: application/json"header = "X-Filter: {\"label\":\"pm-vm-cloud\"}"' \
   | "$tmp/bin/curl" -sS -K - "http://api.test/v4/profile" > "$tmp/glued.out" 2> "$tmp/glued.err"; then
  fail "the curl stub accepted a config line carrying two directives"
fi
contains "$tmp/glued.err" "two directives on one config line"
pass "stub: a config line with two directives is rejected"

# And a well-formed config is still read: every directive on its own line.
reset
out=$(printf '%s\n' 'header = "Accept: application/json"' 'header = "X-Filter: {\"label\":\"pm-vm-cloud\"}"' \
  | "$tmp/bin/curl" -sS -K - "http://api.test/v4/linode/instances")
[ "$(printf '%s' "$out" | tail -n 1)" = 200 ] || fail "the curl stub could not read a well-formed config"
[ "$(printf '%s' "$out" | head -n 1)" = '{"data":[]}' ] \
  || fail "the curl stub did not apply the X-Filter it parsed: $(printf '%s' "$out" | head -n 1)"
pass "stub: a well-formed config is parsed and its X-Filter applied"

# ---------------------------------------------------------------------------------------
# create-cloud-host.sh
# ---------------------------------------------------------------------------------------

reset
run_case "create: happy path" 0 run_create --confirm create-pm-vm-cloud
contains "$tmp/out" "no Linode is labelled pm-vm-cloud, and nothing else came back"
contains "$tmp/out" "created Linode id 4242"
contains "$tmp/out" "running at 198.51.100.10"
contains "$tmp/out" "scripts/phillymasters/install-cloud-host.sh --target root@198.51.100.10"
contains "$tmp/out" "--confirm root@198.51.100.10"
contains "$tmp/out" "\$12/month"
# The API reports disk in MiB; 51200 is 50 GiB, not 51200.
contains "$tmp/out" "50 GiB disk"
not_contains "$tmp/out" "51200 GiB"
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
# Nothing in the config is glued onto the line before it.
if grep -q 'application/json"header' "$CONFIG_LOG"; then
  fail "create: two config directives were written on one line"
fi
pass "create: every curl config directive is on its own line"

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
FAKE_EXTRA_INSTANCES='[{"id":777,"label":"pm-vm-cloud","status":"running","tags":["philly-masters"]}]' \
  run_case "create: a Linode labelled pm-vm-cloud already exists" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "already exists (id 777, running)"
no_post

# (b) A server that ignores X-Filter answers with the account, bifrost included. The create
# must refuse rather than call bifrost the pool's machine, and must not POST.
reset
FAKE_IGNORE_FILTER=1 run_case "create: the server ignores the label filter" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "1000 bifrost"
contains "$tmp/err" "label filter was not applied"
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

# The answer to the POST is checked against the request. An instance that comes back with
# another label is not the machine that was asked for, and must not be installed as the pool's.
reset
FAKE_CREATE_ECHO_LABEL=bifrost \
  run_case "create: the answer to the POST does not match the request" 1 run_create --confirm create-pm-vm-cloud
contains "$tmp/err" "does not match the request"
contains "$tmp/err" "label=bifrost"
contains "$tmp/err" "the Linode exists: id 4242"
contains "$tmp/err" "delete-cloud-host.sh --confirm delete-pm-vm-cloud"

reset
INSTALL_SCRIPT="$tmp/bin/install-cloud-host.sh" FAKE_INSTALL_ARGV="$tmp/install-argv" \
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
INSTALL_SCRIPT="$tmp/bin/install-cloud-host.sh" FAKE_INSTALL_ARGV="$tmp/install-argv" \
  FAKE_INSTALL_STATUS=1 \
  run_case "create: --then-install reports an install that failed" 1 \
  run_create --confirm create-pm-vm-cloud --then-install --age-key-from root@pm-vm-home
contains "$tmp/err" "install-cloud-host.sh failed"
contains "$tmp/err" "the Linode exists: id 4242"
contains "$tmp/err" "delete-cloud-host.sh --confirm delete-pm-vm-cloud"

reset
run_case "create: --then-install without --age-key-from" 1 run_create --confirm create-pm-vm-cloud --then-install
contains "$tmp/err" "--then-install needs --age-key-from"
no_post

reset
run_case "create: --preflight-only" 0 run_create --confirm create-pm-vm-cloud --preflight-only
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
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" \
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

# (b) The failure from the first real run: no X-Filter reached the server, so the answer was
# the whole account, bifrost first. Nothing may be deleted, and the message has to say why.
reset
seed_known_hosts
FAKE_IGNORE_FILTER=1 \
  run_case "delete: the server ignores the label filter" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "1000 bifrost"
contains "$tmp/err" "label filter was not applied"
no_delete

# (c) A pm-vm-cloud that create-cloud-host.sh did not rent: the label alone is not enough.
reset
seed_known_hosts
FAKE_EXTRA_INSTANCES='[{"id":4242,"label":"pm-vm-cloud","status":"running","tags":[],"ipv4":["198.51.100.10"]}]' \
  run_case "delete: a pm-vm-cloud without the philly-masters tag" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "does not carry the philly-masters tag"
no_delete

# (d) The instance changes between the lookup and the delete: the second read must catch it.
reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" FAKE_GET_INSTANCE_LABEL=bifrost \
  run_case "delete: the instance is relabelled before the delete" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "is labelled 'bifrost' now, not pm-vm-cloud"
no_delete

reset
seed_known_hosts
run_case "delete: no Linode labelled pm-vm-cloud" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "there is no Linode labelled pm-vm-cloud"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES='[{"id":1,"label":"pm-vm-cloud","status":"running","tags":["philly-masters"]},{"id":2,"label":"pm-vm-cloud","status":"offline","tags":["philly-masters"]}]' \
  run_case "delete: two Linodes labelled pm-vm-cloud" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "2 Linodes are labelled pm-vm-cloud (ids 1, 2)"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" FAKE_CLOUD_INSTANCES='phillymasters' \
  run_case "delete: the pool is still on the machine" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "still has Incus instance(s): phillymasters"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" FAKE_HOME_REMOTES='local
pm-vm-cloud' \
  run_case "delete: the control host still has the remote" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "pm-vm-home still has an Incus remote named pm-vm-cloud"
contains "$tmp/err" "retire-cloud-host.sh"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" FAKE_SSH_CLOUD=fail \
  run_case "delete: the machine does not answer ssh" 0 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "does not answer ssh, so it cannot be shown to be empty"
contains "$tmp/err" "Allowing the delete because the machine may already be broken"
contains "$tmp/out" "now answers 404"

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" FAKE_SSH_CLOUD=hostkey \
  run_case "delete: hermes refuses the host key" 1 run_delete --confirm delete-pm-vm-cloud
contains "$tmp/err" "refuses pm-vm-cloud's host key, so the machine is up"
contains "$tmp/err" "ssh-keygen -R pm-vm-cloud"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" \
  run_case "delete: --preflight-only" 0 run_delete --confirm delete-pm-vm-cloud --preflight-only
contains "$tmp/out" "preflight OK; nothing was deleted"
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" \
  run_case "delete: a wrong confirm word" 2 run_delete --confirm create-pm-vm-cloud
no_delete

reset
seed_known_hosts
FAKE_EXTRA_INSTANCES="$TAGGED_CLOUD" \
  run_case "delete: the token file is missing" 1 run_delete --confirm delete-pm-vm-cloud --token-file "$tmp/no-such-token"
contains "$tmp/err" "cannot read a Linode API token from"
no_delete

# ---------------------------------------------------------------------------------------
# The real curl binary, against a local listener
#
# This is the test that was missing: the stub above is only as good as its own parser, so the
# request is also sent by the real curl and read off a real socket. It catches what actually
# happened in #651 -- a header that never left, or arrived glued to another one -- and the body
# that only exists if data-binary was on its own line.
# ---------------------------------------------------------------------------------------

if ! command -v python3 >/dev/null 2>&1; then
  fail "python3 is needed for the real-curl test and is not on PATH"
fi

cat > "$tmp/listener.py" <<'PY'
import http.server, json, sys

log_path, port_path = sys.argv[1], sys.argv[2]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def record(self, body):
        with open(log_path, "a") as log:
            log.write(json.dumps({
                "method": self.command,
                "path": self.path,
                "headers": [[name, value] for name, value in self.headers.items()],
                "body": body.decode("utf-8", "replace"),
            }) + "\n")

    def send(self, code, payload):
        data = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.record(b"")
        path = self.path.split("?")[0]
        if path == "/v4/profile":
            self.send(200, {"username": "fake"})
        elif path == "/v4/linode/instances":
            self.send(200, {"data": []})
        elif path == "/v4/regions":
            self.send(200, {"data": [{"id": "us-east", "label": "Newark, NJ"}]})
        elif path == "/v4/linode/types":
            self.send(200, {"data": [{"id": "g6-standard-1", "vcpus": 1, "memory": 2048,
                                      "disk": 51200,
                                      "price": {"hourly": 0.018, "monthly": 12}}]})
        elif path.startswith("/v4/linode/instances/"):
            self.send(200, {"id": 4242, "label": "pm-vm-cloud", "status": "running",
                            "tags": ["philly-masters"], "ipv4": ["198.51.100.10"]})
        else:
            self.send(404, {"errors": [{"reason": "no such route"}]})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        self.record(body)
        try:
            request = json.loads(body)
        except ValueError:
            request = {}
        self.send(200, {"id": 4242, "label": request.get("label"),
                        "region": request.get("region"), "type": request.get("type"),
                        "image": request.get("image"), "status": "provisioning",
                        "tags": request.get("tags"), "ipv4": ["198.51.100.10"]})


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY

rm -f "$tmp/requests.jsonl" "$tmp/port"
python3 "$tmp/listener.py" "$tmp/requests.jsonl" "$tmp/port" &
LISTENER_PID=$!
i=0
while [ ! -s "$tmp/port" ] && [ "$i" -lt 50 ]; do
  sleep 0.1
  i=$((i + 1))
done
[ -s "$tmp/port" ] || fail "the local listener did not start"
PORT=$(cat "$tmp/port")

REAL_TOKEN="linode-real-curl-fake-token-9876543210"
printf '%s\n' "$REAL_TOKEN" > "$tmp/real-token"
chmod 600 "$tmp/real-token"

( cd "$REPO" && \
  NC="$tmp/bin/nc" TAILSCALE="$tmp/bin/tailscale" \
  PUBKEY="$tmp/id_ed25519.pub" LINODE_API_BASE="http://127.0.0.1:$PORT" \
  RUNNING_TIMEOUT=10 POLL_INTERVAL=1 \
  "$SCRIPTS/create-cloud-host.sh" --token-file "$tmp/real-token" \
    --confirm create-pm-vm-cloud ) > "$tmp/out" 2> "$tmp/err" \
  || { sed 's/^/  out: /' "$tmp/out" >&2; sed 's/^/  err: /' "$tmp/err" >&2; fail "the real-curl create run failed"; }

contains "$tmp/out" "created Linode id 4242"
not_contains "$tmp/out" "$REAL_TOKEN"
not_contains "$tmp/err" "$REAL_TOKEN"
pass "real curl: a full create run succeeds against the local listener"

jq -s '.' "$tmp/requests.jsonl" > "$tmp/requests.json"
[ "$(jq 'length' "$tmp/requests.json")" -ge 5 ] || fail "real curl: the listener saw fewer requests than expected"

# Every header name is one header name. A glued config line would have produced one header
# called 'Content-Type\"header' and silently dropped the second one.
jq -e '[.[].headers[][0] | test("^[A-Za-z0-9-]+$")] | all' "$tmp/requests.json" >/dev/null \
  || { jq -r '.[].headers[][0]' "$tmp/requests.json" | sort -u >&2; fail "real curl: a header name holds more than one header"; }
pass "real curl: every header name is a single header name"

# X-Filter is its own header, with the filter in it, on the instance list request.
jq -e --arg f '{"label":"pm-vm-cloud"}' \
  '[.[] | select(.method == "GET" and (.path | startswith("/v4/linode/instances")))
        | .headers[] | select(.[0] == "X-Filter") | .[1]] | . == [$f]' \
  "$tmp/requests.json" >/dev/null \
  || { jq -r '.[] | .method + " " + .path + " " + (.headers|tostring)' "$tmp/requests.json" >&2; fail "real curl: X-Filter did not arrive as its own header"; }
pass "real curl: X-Filter arrives as its own header, with the label in it"

# Authorization and Content-Type, separately, on every request.
jq -e --arg a "Bearer $REAL_TOKEN" \
  '[.[] | .headers[] | select(.[0] == "Authorization") | .[1]] | length > 0 and all(. == $a)' \
  "$tmp/requests.json" >/dev/null || fail "real curl: Authorization did not arrive as its own header"
jq -e '[.[] | .headers[] | select(.[0] == "Content-Type") | .[1]] | length > 0 and all(. == "application/json")' \
  "$tmp/requests.json" >/dev/null || fail "real curl: Content-Type did not arrive as its own header"
pass "real curl: Authorization and Content-Type arrive as their own headers"

# The POST body arrived, as JSON, with what the request was supposed to carry.
jq -e '[.[] | select(.method == "POST") | .body | fromjson
        | select(.label == "pm-vm-cloud" and .region == "us-east" and .type == "g6-standard-1"
                 and .image == "linode/debian12" and .tags == ["philly-masters"]
                 and .booted == true and ((.root_pass // "") | length) >= 12)] | length == 1' \
  "$tmp/requests.json" >/dev/null \
  || { jq -r '.[] | select(.method == "POST") | .body' "$tmp/requests.json" >&2; fail "real curl: the POST body did not arrive as the expected JSON"; }
pass "real curl: the POST body arrives as the expected JSON"

kill "$LISTENER_PID" 2>/dev/null || true
wait "$LISTENER_PID" 2>/dev/null || true
LISTENER_PID=""

printf '\nAll create/delete cloud host tests passed.\n'
