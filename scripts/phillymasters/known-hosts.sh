#!/usr/bin/env bash
# Remove a host's entry from hermes's known_hosts, for scripts that replace or delete a
# machine at an address hermes already knows.
#
# Sourced, not run: install-cloud-host.sh and delete-cloud-host.sh both need the same
# behaviour, and two copies of this would drift. It defines forget_host_key and the two
# variables that go with it; the calling script sets KNOWN_HOSTS first if it wants a file
# other than ~/.ssh/known_hosts (a test does), and nothing else.
#
# Not marked `set -euo pipefail`: it is sourced into scripts that already set those.

# accept-new, not yes: the first connection to a fresh Linode, to a reinstalled system and to
# the tailnet name is to a key nobody has authenticated yet, so refusing an unknown key would
# make the install impossible. What is *not* accepted is a changed key for a host hermes
# already knows — and an install changes exactly those. forget_host_key below clears the
# entries the install script knows are replaced; a key that changes for any other reason
# still stops the connection instead of being accepted.
# Overridable so the removal can be tested against a copy instead of the real file.
KNOWN_HOSTS=${KNOWN_HOSTS:-"$HOME/.ssh/known_hosts"}
KNOWN_HOSTS_BACKED_UP=0

# forget_host_key <name-or-address> [<dns-name>] removes the known_hosts entries for a host
# whose key an install replaces, or whose machine is about to be deleted. Members are
# compared exactly, never as substrings: forgetting 198.51.100.4 must not forget
# 198.51.100.45, and forgetting pm-vm-cloud must not forget pm-vm-cloudx. The optional second
# argument also removes field members of the form <dns-name>.<something> — the MagicDNS FQDN,
# whose tailnet domain is not written down here. A line whose comma-separated host list
# matches is removed whole; keeping the other members would mean rewriting a key line into a
# different host list, which is more ways to be wrong. Hashed entries (|1|...) are left alone:
# their hosts cannot be read, and the ssh-keygen path below is what can still match those.
forget_host_key() {
  local host=$1 dns=${2:-} line field member drop tmp st
  local -a members fqdn_members
  [ -f "$KNOWN_HOSTS" ] || return 0
  if [ "$KNOWN_HOSTS_BACKED_UP" = 0 ]; then
    cp -p -- "$KNOWN_HOSTS" "${KNOWN_HOSTS}.bak-phillymasters" 2>/dev/null || true
    KNOWN_HOSTS_BACKED_UP=1
  fi

  # ssh-keygen is the tool that knows every form of the file, but it is not guaranteed to be
  # on this machine's PATH, so it is the fast path and not the only one.
  if command -v ssh-keygen >/dev/null 2>&1; then
    st=0
    ssh-keygen -R "$host" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || st=$?
    ssh-keygen -R "[$host]:22" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || st=$?
    if [ -n "$dns" ]; then
      # Collect first, then call ssh-keygen: it rewrites the file, and reading it in the same
      # loop that writes it is how a half-rewritten known_hosts is read.
      fqdn_members=()
      while IFS= read -r line || [ -n "$line" ]; do
        field=${line%%[[:space:]]*}
        case "$field" in '#'*|'|'*) continue ;; esac
        IFS=, read -ra members <<< "$field"
        for member in "${members[@]}"; do
          case "$member" in "$dns".*) fqdn_members+=("$member") ;; esac
        done
      done < "$KNOWN_HOSTS"
      for member in "${fqdn_members[@]}"; do
        ssh-keygen -R "$member" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || st=$?
      done
    fi
    # It returns 0 whether it removed something or nothing matched. A non-zero status means it
    # refused to touch the file at all — one malformed line anywhere is enough — so fall
    # through to the parser below rather than leave the stale entry in place.
    if [ "$st" = 0 ]; then return 0; fi
  fi

  # No ssh-keygen: rewrite the file, dropping whole lines whose host list matches.
  tmp=$(mktemp "${KNOWN_HOSTS}.XXXXXX") || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    field=${line%%[[:space:]]*}
    drop=0
    case "$field" in
      '#'*|'|'*) ;;
      *)
        IFS=, read -ra members <<< "$field"
        for member in "${members[@]}"; do
          if [ "$member" = "$host" ] || [ "$member" = "[$host]:22" ] ||
             { [ -n "$dns" ] && [ "${member#"$dns".}" != "$member" ]; }; then
            drop=1
            break
          fi
        done
        ;;
    esac
    if [ "$drop" = 0 ]; then printf '%s\n' "$line"; fi
  done < "$KNOWN_HOSTS" > "$tmp"
  # cat into the original file, not mv over it, so its mode and owner stay as they were.
  cat "$tmp" > "$KNOWN_HOSTS"
  rm -f "$tmp"
}
