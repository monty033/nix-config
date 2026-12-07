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
  local method=$1 path=$2 body=${3:-} filter=${4:-} cfg raw
  cfg=$(printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/json"\nheader = "Content-Type: application/json"\n' "$TOKEN")
  if [ -n "$filter" ]; then
    cfg+=$(printf 'header = "X-Filter: %s"\n' "$(request_quote "$filter")")
  fi
  if [ -n "$body" ]; then
    # The body is written by printf inside the pipeline below: it is never an argument, so a
    # password in it is not in the process list.
    cfg+=$(printf 'data-binary = "%s"\n' "$(request_quote "$body")")
  fi

  API_STATUS=""
  API_BODY=""
  if ! raw=$(printf '%s' "$cfg" | "$CURL" -sS --max-time 30 -X "$method" -w '\n%{http_code}' -K - "$API_BASE$path"); then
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
