#!/usr/bin/env bash
# One place to talk to the Linode API v4, for create-cloud-host.sh and delete-cloud-host.sh.
#
# Sourced, not run: the caller sets TOKEN_FILE, calls read_token, and then uses api and json.
# Two copies of this would drift, and this is the code that has to keep a secret out of sight.
#
# The token discipline this file exists to keep in one place:
#   - the token is read from its file into a shell variable, never into a command line, never
#     into a child's environment and never into a file this code writes;
#   - curl receives the whole request -- method, headers, body -- as a --config stream on
#     stdin, written by the shell's own printf, so the process list shows only a URL;
#   - no response body is printed when a call fails: an error from the API is about the token,
#     and the token is exactly what must not end up in a log.
#
# Not marked `set -euo pipefail`: it is sourced into scripts that already set those.

# Linode's public API, and the two programs that read its answers. Overridable only so a test
# can answer instead of Linode; nothing here is meant to be pointed elsewhere in normal use.
API_BASE=${LINODE_API_BASE:-https://api.linode.com}
CURL=${CURL:-curl}
JQ=${JQ:-jq}

# Set by read_token and api; read by the caller.
TOKEN=""
API_STATUS=""
API_BODY=""

# read_token reads TOKEN_FILE into TOKEN and rejects anything that is not a token. The value
# is pasted into a curl config line, so a quote or a backslash there would break the request
# in a confusing way; a file holding a whole sops document is refused rather than half-sent.
read_token() {
  local t
  [ -r "$TOKEN_FILE" ] || return 1
  t=$(tr -d '[:space:]' < "$TOKEN_FILE") || return 1
  case "$t" in
    ""|*[!A-Za-z0-9._~+/=-]*) return 1 ;;
  esac
  TOKEN=$t
}

# request_quote escapes a value for a quoted curl --config string: backslash and the double
# quote are the only characters that have meaning there.
request_quote() {
  local s=$1
  s=${s//\\/\\\\}
  printf '%s' "${s//\"/\\\"}"
}

# api <method> <path> [<json body>] [<x-filter json>] performs one call and leaves the status
# in API_STATUS and the response in API_BODY. Returns non-zero when the request did not
# complete at all, which is different from an HTTP error and is reported differently.
api() {
  local method=$1 path=$2 body=${3:-} filter=${4:-} raw
  local -a config=()

  # One array element per directive, and printf terminates every element with its own newline.
  # That is the whole fix for the bug found on the first real API test: this used to build the
  # config with command substitution, which strips the trailing newline, so a later directive
  # was glued onto the line before it --
  #   header = "Content-Type: application/json"header = "X-Filter: {\"label\":..."
  # -- and curl reads the first quoted value on a line and ignores the rest. The X-Filter was
  # therefore never sent, the instance list came back as the whole account (bifrost, the
  # production Caddy front, was the only Linode), and delete-cloud-host.sh would have deleted
  # bifrost. curl reports no error for a config line it has half-read, so nothing here may
  # build a line by command substitution again.
  #
  # The body is written by the same printf: it is never an argument, so a password in it is not
  # in the process list.
  config+=("header = \"Authorization: Bearer $TOKEN\"")
  config+=('header = "Accept: application/json"')
  config+=('header = "Content-Type: application/json"')
  if [ -n "$filter" ]; then
    config+=("header = \"X-Filter: $(request_quote "$filter")\"")
  fi
  if [ -n "$body" ]; then
    config+=("data-binary = \"$(request_quote "$body")\"")
  fi

  API_STATUS=""
  API_BODY=""
  if ! raw=$(printf '%s\n' "${config[@]}" | "$CURL" -sS --max-time 30 -X "$method" -w '\n%{http_code}' -K - "$API_BASE$path"); then
    return 1
  fi
  API_STATUS=${raw##*$'\n'}
  if [ "$API_STATUS" != "$raw" ]; then
    API_BODY=${raw%$'\n'*}
  fi
  case "$API_STATUS" in
    ''|*[!0-9]*) API_STATUS=""; return 1 ;;
  esac
  return 0
}

# json <expression> reads the current API_BODY. jq is in hermes's system profile; the
# responses here are nested (instance records, price blocks) and text matching would guess.
json() { printf '%s' "$API_BODY" | "$JQ" -r "$1"; }

# label_mismatches <wanted> reads a list response and prints "<id> <label>" for every instance
# whose label is not exactly <wanted>; empty output means every row matched. Callers use this
# because the server's filter is a request, not a guarantee: a server that ignores X-Filter (or
# a request that never carried it) answers with the whole account, and the rows that come back
# are somebody else's machines -- bifrost in this account. Nothing that deletes may act on a
# label it has not checked here.
label_mismatches() {
  # The $want is jq's argument, not a shell variable.
  # shellcheck disable=SC2016
  printf '%s' "$API_BODY" | "$JQ" -r --arg want "$1" \
    '.data[] | select(.label != $want) | "\(.id) \(.label)"' 2>/dev/null
}

# json_has_tag <json> <tag> succeeds when that instance object carries <tag>. A label can be
# set by anyone with access to the account; the tag is what create-cloud-host.sh sets on the
# machine it rents, and delete-cloud-host.sh wants both before it deletes anything.
json_has_tag() {
  # The $tag is jq's argument, not a shell variable.
  # shellcheck disable=SC2016
  printf '%s' "$1" | "$JQ" -e --arg tag "$2" '((.tags // []) | index($tag)) != null' >/dev/null 2>&1
}
