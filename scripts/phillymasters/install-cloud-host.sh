#!/usr/bin/env bash
# Install the pm-vm-cloud Incus host onto a fresh Linode.
#
# pm-vm-cloud is the cloud half of the Philly Masters pool: a rented machine that runs the
# pool's container during a game, then is deleted again (hosts/phillymasters/README.md). It
# is not updated in place — every game week starts from the provider's Debian 12 image, and
# this script turns that image into the declared NixOS host. Creating and deleting the Linode
# is still manual. This covers everything from a fresh Debian image to a host that answers
# to `ssh root@pm-vm-cloud` and runs the Incus setup in modules/incus-host.nix.
#
# Usage:
#   scripts/phillymasters/install-cloud-host.sh \
#     --target root@<public-ip> \
#     --age-key-from root@<host-with-the-sops-key> \
#     --confirm root@<public-ip> \
#     [--control pm-vm-home] [--flake .#pm-vm-cloud] [--preflight-only] [--allow-dirty]
#
#   --target root@<public-ip>   the fresh Linode, reached as root over its public address
#   --age-key-from root@<host>  a host that already holds /etc/sops/age/keys.txt. The key is
#                               copied from it straight to the new host, never to a file on
#                               hermes and never into this script's output
#   --confirm root@<public-ip>  the target again, typed out. Nothing is written anywhere
#                               unless it matches --target exactly
#   --control <host>            the host that runs the pool's Incus commands: the one named
#                               by move-pool.sh's --control. It is given an Incus remote for
#                               this machine, so its stale one from before a reinstall is
#                               replaced. Default pm-vm-home
#   --flake .#pm-vm-cloud       the configuration to install; the name must be pm-vm-cloud,
#                               because the checks below are that host's
#   --preflight-only            run the read-only checks and stop. Changes nothing anywhere
#   --allow-dirty               skip the clean-checkout check. For testing this script only
#
# What it does, in order:
#   1. preflight — every read-only check, then stop if --preflight-only
#   2. install   — nixos-anywhere partitions and installs; the machine then reboots
#   3. wait      — wait for SSH on the new system, whose host key is new
#   4. key       — copy the sops age key from --age-key-from, host to host
#   5. activate  — switch to the installed generation and bring the tailnet up
#   6. trust     — replace --control's Incus remote for this machine, adding it by name
#   7. verify    — check the result; exit non-zero if anything does not match
#
# What it does not do: create or delete the Linode, create or move the pool container, run
# move-pool.sh, or touch the pool's database. The Linode must already exist, made from the
# Debian 12 image with hermes's SSH key on it.
set -euo pipefail

# Anything run from a scheduler or over SSH has a PATH that is not a user's PATH. The
# system profile carries nix, coreutils and openssh, so put it in front.
PATH="/run/current-system/sw/bin:${PATH:-}"
export PATH

# nixos-anywhere is not a flake input here, and `nix run github:…/master` would install a
# different program every week. This is tag 1.14.0, pinned by revision so a moved tag cannot
# change what an install runs. Overridable only so a test can stand in for it.
NIXOS_ANYWHERE=${NIXOS_ANYWHERE:-github:nix-community/nixos-anywhere/58bdb570377fd6e8b6c59132daa649617d19833e}
# Overridable the same way, and for the same reason.
SSH=${SSH:-ssh}
NIX=${NIX:-nix}

TARGET=""
CONFIRM=""
AGE_SRC=""
CONTROL="pm-vm-home"
FLAKE=".#pm-vm-cloud"
PREFLIGHT_ONLY=0
ALLOW_DIRTY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --target) [ $# -ge 2 ] || { echo "install-cloud-host: --target needs a value" >&2; exit 2; }; TARGET="$2"; shift 2 ;;
    --confirm) [ $# -ge 2 ] || { echo "install-cloud-host: --confirm needs a value" >&2; exit 2; }; CONFIRM="$2"; shift 2 ;;
    --age-key-from) [ $# -ge 2 ] || { echo "install-cloud-host: --age-key-from needs a value" >&2; exit 2; }; AGE_SRC="$2"; shift 2 ;;
    --control) [ $# -ge 2 ] || { echo "install-cloud-host: --control needs a value" >&2; exit 2; }; CONTROL="$2"; shift 2 ;;
    --flake) [ $# -ge 2 ] || { echo "install-cloud-host: --flake needs a value" >&2; exit 2; }; FLAKE="$2"; shift 2 ;;
    --preflight-only) PREFLIGHT_ONLY=1; shift ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    -h|--help) sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "install-cloud-host: unknown argument $1" >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
bad() { printf '   FAIL %s\n' "$*" >&2; PROBLEMS=$((PROBLEMS + 1)); }
# die says what state the machine is in, because most failures here leave a half-installed
# Linode behind and the next person needs to know whether to boot it or throw it away.
die() { printf '\ninstall-cloud-host: %s\n' "$*" >&2; printf '   phase stopped after %ss\n' "$((SECONDS - PHASE_T0))" >&2; exit 1; }

PROBLEMS=0
PHASE_T0=0

# Each phase reports how long it took, so a slow one (the first build, the reboot) is visible
# without a second run.
PHASE_T0=$SECONDS
phase_begin() { say "$*"; PHASE_T0=$SECONDS; }
phase_end() { printf '   took %ss\n' "$((SECONDS - PHASE_T0))"; }

# ---------------------------------------------------------------------------------------
# Arguments and the checkout this runs from.
# ---------------------------------------------------------------------------------------

[ -n "$TARGET" ] || { echo "install-cloud-host: --target is required, e.g. --target root@198.51.100.10" >&2; exit 2; }
[ -n "$AGE_SRC" ] || { echo "install-cloud-host: --age-key-from is required, e.g. --age-key-from root@pool-host" >&2; exit 2; }
[ -n "$CONFIRM" ] || { echo "install-cloud-host: --confirm is required: pass $TARGET again to agree to install there" >&2; exit 2; }

case "$TARGET" in
  root@*) ;;
  *) echo "install-cloud-host: --target must be root@<address>; this script installs as root" >&2; exit 2 ;;
esac

# The control host is interpolated into remote scripts, so keep it to a host name: no
# shell metacharacters, no user@ (commands there always run as root, like move-pool.sh).
case "$CONTROL" in
  ""|*[!A-Za-z0-9.-]*) echo "install-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac
case "$CONTROL" in
  [A-Za-z0-9]*) ;;
  *) echo "install-cloud-host: --control must be a host name, not '$CONTROL'" >&2; exit 2 ;;
esac

# The host part of root@address, used for ssh-keygen and for the public port check.
DEST_ADDR=${TARGET#root@}

# The flake ref and the configuration name are split because the attribute this script
# builds is nixosConfigurations.<name>.config.system.build.toplevel, not .#<name>.
case "$FLAKE" in
  *'#'*) FLAKE_REF=${FLAKE%%#*}; FLAKE_NAME=${FLAKE#*#} ;;
  *) FLAKE_REF=$FLAKE; FLAKE_NAME=pm-vm-cloud ;;
esac
[ -n "$FLAKE_REF" ] || FLAKE_REF="."
if [ "$FLAKE_NAME" != "pm-vm-cloud" ]; then
  echo "install-cloud-host: --flake names '$FLAKE_NAME'; this script only installs pm-vm-cloud," >&2
  echo "  because the tailnet name, the Incus setup and the firewall checks after it are that host's" >&2
  exit 2
fi
TOPLEVEL_ATTR="${FLAKE_REF}#nixosConfigurations.${FLAKE_NAME}.config.system.build.toplevel"

HERE=$(cd "$(dirname "$0")" && pwd -P)
REPO=$(cd "$HERE/../.." && pwd -P)
# Everything below runs from the checkout being installed, so a relative flake ref (".")
# means that checkout and not wherever the script happened to be called from.
cd "$REPO"

SSH_OPTS=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
PUBKEY="$HOME/.ssh/id_ed25519.pub"
PRIVKEY="$HOME/.ssh/id_ed25519"

# Preflight is promised to change nothing, and accept-new writes to known_hosts, so the
# target is reached in that phase with the host-key check off and no known_hosts file at all.
# That costs nothing: the first contact with a fresh image is unauthenticated either way, the
# key is not the thing being trusted here (the install replaces it), and a stale entry for a
# rebuilt Linode at a known address must not be reported as "the Linode is down". Only the
# target: the control host and the age-key host keep the strict options. SSH_OPTS itself is
# not reused here because ssh keeps the first value it is given for an option, so an
# inherited accept-new would win over the "no" that follows it.
TARGET_PREFLIGHT_OPTS=(-o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10
                       -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o LogLevel=ERROR)

# accept-new, not yes: the first connection to a fresh Linode, to a reinstalled system and to
# the tailnet name is to a key nobody has authenticated yet, so refusing an unknown key would
# make the install impossible. What is *not* accepted is a changed key for a host hermes
# already knows — and an install changes exactly those. forget_host_key below clears the
# entries this script knows are replaced; a key that changes for any other reason still stops
# the connection instead of being accepted.
# Overridable so the removal can be tested against a copy instead of the real file.
KNOWN_HOSTS=${KNOWN_HOSTS:-"$HOME/.ssh/known_hosts"}
KNOWN_HOSTS_BACKED_UP=0

# host_key_note <ssh-stderr> prints the sentence that goes after an ssh failure to the target
# when ssh gave up on the host key. That failure is hermes's stale entry for the address and
# says nothing about the machine: the address was rebuilt, or the old NixOS install has a new
# key, and ssh refuses to talk to a key it did not expect. Said out loud because the bare
# failure ("is the Linode up with that key on it?") sends the next person to the provider's
# panel for a machine that is running fine.
host_key_note() {
  case "$1" in
    *"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
      printf ' The cause is a stale known_hosts entry on hermes for this address, not the machine: its host key changed and ssh refused the new one. Remove the old entry for that address (ssh-keygen -R <address>) and retry'
      ;;
  esac
}

# forget_host_key <name-or-address> [<dns-name>] removes the known_hosts entries for a host
# whose key an install replaces. Members are compared exactly, never as substrings: forgetting
# 198.51.100.4 must not forget 198.51.100.45, and forgetting pm-vm-cloud must not forget
# pm-vm-cloudx. The optional second argument also removes field members of the form
# <dns-name>.<something> — the MagicDNS FQDN, whose tailnet domain is not written down here.
# A line whose comma-separated host list matches is removed whole; keeping the other members
# would mean rewriting a key line into a different host list, which is more ways to be wrong.
# Hashed entries (|1|...) are left alone: their hosts cannot be read, and the ssh-keygen path
# below is what can still match those.
forget_host_key() {
  local host=$1 dns=${2:-} line field member drop tmp st
  local -a members fqdn_members
  [ -f "$KNOWN_HOSTS" ] || return 0
  if [ "$KNOWN_HOSTS_BACKED_UP" = 0 ]; then
    cp -p -- "$KNOWN_HOSTS" "${KNOWN_HOSTS}.bak-install-cloud-host" 2>/dev/null || true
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

# Remote commands go over stdin and run under bash. Root's login shell on the installed host
# is fish (the same as on the pool host), and `stamp=$(date …)` is a syntax error in fish. A
# remote step should not depend on what someone's shell is.
remote() { "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$TARGET" bash -s; }

# The same read of the target during preflight, which may not touch known_hosts.
remote_preflight() { "$SSH" "${TARGET_PREFLIGHT_OPTS[@]}" -i "$PRIVKEY" "$TARGET" bash -s; }

# The control host runs the pool's Incus commands (move-pool.sh's --control). Its commands
# go the same way as the target's: a bash script on stdin, so root's fish login shell never
# parses them. This machine is always root there, as in move-pool.sh.
on_control() { "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "root@$CONTROL" bash -s; }

# ---------------------------------------------------------------------------------------
# Phase 1: preflight. Read-only: nothing on the target, on the age-key host or on the
# tailnet is changed by any step here. --preflight-only stops at the end of this phase.
# ---------------------------------------------------------------------------------------

phase_begin "Preflight"
echo "   read-only: no step in this phase changes anything on any machine"

# The confirmation is the last moment nothing has happened. It is checked before the
# checkout, so a wrong host stops before anything is inspected.
if [ "$CONFIRM" != "$TARGET" ]; then
  die "--confirm names $CONFIRM but --target is $TARGET; refusing, nothing was changed"
fi
ok "confirmation matches the target"

# The declared host is built from this checkout, so it has to be the reviewed one: master,
# pulled, nothing uncommitted that would end up on a rented machine unnoticed.
if ! git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
  die "$REPO is not a git checkout; run this from the nix-config repository"
fi
if [ "$ALLOW_DIRTY" = 0 ]; then
  if [ -n "$(git -C "$REPO" status --porcelain)" ]; then
    echo "install-cloud-host: the checkout at $REPO has uncommitted changes:" >&2
    git -C "$REPO" status --porcelain | head -n 10 >&2
    echo "  commit or stash them first; --allow-dirty skips this check when testing the script" >&2
    printf '   took %ss\n' "$((SECONDS - PHASE_T0))" >&2
    exit 1
  fi
  ok "checkout is clean"
else
  warn "checkout may be dirty (--allow-dirty)"
fi

head_rev=$(git -C "$REPO" rev-parse HEAD)
base_rev=$(git -C "$REPO" rev-parse origin/master 2>/dev/null || true)
if [ -z "$base_rev" ] || [ "$head_rev" != "$base_rev" ]; then
  die "this is not origin/master: HEAD is ${head_rev:0:12}, origin/master is ${base_rev:-unknown}; run: git fetch origin && git switch master && git pull"
fi
ok "HEAD is origin/master (${head_rev:0:12})"

[ -f "$PUBKEY" ] || die "$PUBKEY does not exist; the new system's root would have no key to log in with"
[ -f "$PRIVKEY" ] || die "$PRIVKEY does not exist; this script connects with hermes's own key"
ok "hermes has an SSH key pair to install and connect with"

command -v "$NIX" >/dev/null 2>&1 || die "nix is not on PATH; nothing was changed"
command -v "$SSH" >/dev/null 2>&1 || die "ssh is not on PATH; nothing was changed"

# SSH to the fresh image. BatchMode makes a key that needs a passphrase or a password fail
# now rather than hang later. The host key is not checked in this phase (see
# TARGET_PREFLIGHT_OPTS): preflight changes nothing, so it must not write a key to known_hosts,
# and a stale one left by a previous Linode at this address must not stop it.
if ! target_ssh_out=$("$SSH" "${TARGET_PREFLIGHT_OPTS[@]}" -i "$PRIVKEY" "$TARGET" true 2>&1); then
  die "cannot ssh to $TARGET with hermes's key and no prompt; is the Linode up with that key on it? nothing was changed$(host_key_note "$target_ssh_out")"
fi
ok "ssh to $TARGET works without a prompt"

# A fresh Linode, not a NixOS machine already: this script wipes /dev/sda with disko, and a
# machine that already runs NixOS is either the host being replaced by mistake or one that
# should be updated, not reinstalled.
os_release=$(remote_preflight <<'R'
. /etc/os-release 2>/dev/null || true
printf '%s|%s\n' "${ID:-unknown}" "${VERSION_ID:-}"
R
) || os_release="unknown|"
os_id=${os_release%%|*}
os_version=${os_release#*|}
if [ "$os_id" = "nixos" ]; then
  bad "$TARGET already runs NixOS ($os_version); this script only installs onto a fresh distro image"
else
  ok "target runs $os_id ${os_version:-(no version)}, not NixOS"
fi

# The disk layout the flake's disk-config.nix expects, checked rather than assumed: Linode
# gives each "disk" as a whole block device with no partition table, sda the root filesystem
# and sdb swap. On any other layout disko would format the wrong thing.
disk=$(remote_preflight <<'R'
if [ ! -b /dev/sda ]; then
  echo "sda=missing"
else
  printf 'sda_type=%s\n' "$(lsblk -dno TYPE /dev/sda 2>/dev/null || echo unknown)"
  printf 'sda_fs=%s\n' "$(lsblk -dno FSTYPE /dev/sda 2>/dev/null || echo none)"
  printf 'sda_parts=%s\n' "$(lsblk -rno NAME /dev/sda 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')"
fi
printf 'sdb=%s\n' "$([ -b /dev/sdb ] && echo yes || echo no)"
printf 'efi=%s\n' "$([ -d /sys/firmware/efi ] && echo yes || echo no)"
printf 'mem_kb=%s\n' "$(grep -m1 '^MemTotal:' /proc/meminfo | tr -dc '0-9')"
R
) || disk=""

field() { printf '%s\n' "$disk" | sed -n "s/^$1=//p" | head -n 1; }
sda_type=$(field sda_type)
sda_fs=$(field sda_fs)
sda_parts=$(field sda_parts)
sdb=$(field sdb)
efi=$(field efi)
mem_kb=$(field mem_kb)

if [ -z "$sda_type" ]; then
  bad "/dev/sda is missing on $TARGET; the flake expects sda to be the root disk"
elif [ "$sda_type" != "disk" ]; then
  bad "/dev/sda is a $sda_type, not a whole disk; disko would format something else"
elif [ "${sda_parts:-1}" != "0" ]; then
  bad "/dev/sda has a partition table; this Linode layout is a whole-disk filesystem"
elif [ "$sda_fs" = "none" ] || [ -z "$sda_fs" ]; then
  bad "/dev/sda has no filesystem; expected the provider image's ext4 root"
else
  ok "/dev/sda is a whole disk with $sda_fs and no partition table"
fi

if [ "$sdb" = "yes" ]; then
  ok "/dev/sdb exists, for swap"
else
  bad "/dev/sdb is missing; the flake's swap disk is declared there"
fi

if [ "$efi" = "yes" ]; then
  bad "/sys/firmware/efi exists; this configuration is BIOS-booted (GRUB from sda) and would not boot here"
else
  ok "BIOS boot, as the configuration expects"
fi

case "$mem_kb" in
  ''|*[!0-9]*) bad "could not read the target's memory from /proc/meminfo" ;;
  *) if [ "$mem_kb" -ge 1572864 ]; then
       ok "memory is $((mem_kb / 1024)) MiB (at least 1.5 GiB)"
     else
       bad "memory is $((mem_kb / 1024)) MiB; the pool and Incus need at least 1.5 GiB"
     fi ;;
esac

# A tailnet name is handed out once. While any record called pm-vm-cloud exists, the new
# machine joins as pm-vm-cloud-1, and the trust phase below — which adds the control host's
# remote by name — then points at a name this machine does not answer to. An ephemeral node
# that is logged out goes at once (measured: under a second), but one whose Linode was
# deleted without `tailscale logout` lingers: Tailscale removes it only after a delay, and a
# record left by an older non-ephemeral install can stay for good. So every record is a
# refusal, online or offline, and pm-vm-cloud-N counts because it is the same collision one
# install later.
ts_status=$(tailscale status 2>/dev/null) || ts_status=""
if [ -z "$ts_status" ]; then
  bad "cannot read tailscale status on hermes; refusing to risk a duplicate pm-vm-cloud without checking"
else
  ts_nodes=$(printf '%s\n' "$ts_status" \
    | grep -E "^[^[:space:]]+[[:space:]]+pm-vm-cloud(-[0-9]+)?[[:space:]]" \
    | sed -E 's/^([^[:space:]]+)[[:space:]]+(pm-vm-cloud(-[0-9]+)?).*/\2 (\1)/' \
    | tr '\n' ' ' || true)
  ts_nodes=${ts_nodes% }
  if [ -z "$ts_nodes" ]; then
    ok "no pm-vm-cloud record on the tailnet; the name is free"
  else
    bad "an old pm-vm-cloud node still holds the name ($ts_nodes); Tailscale would give this one pm-vm-cloud-1. Remove it in the Tailscale admin console (Machines), or, if its machine still exists, run 'tailscale logout' on it before deleting it. Nothing was changed"
  fi
fi

# The sops age key is the only secret this machine cannot get back on its own. On the source
# host the read-only phase runs `test -s` and nothing else: the key is not read here, and a
# production host sees no other command until phase 4.
if ! "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$AGE_SRC" 'test -s /etc/sops/age/keys.txt' 2>/dev/null; then
  bad "cannot reach $AGE_SRC or /etc/sops/age/keys.txt is empty there; the new host would have no sops key"
else
  ok "$AGE_SRC has a non-empty /etc/sops/age/keys.txt"
fi

# Phase 6 makes the control host trust this machine as an Incus remote. Both halves are
# read-only here: one `true` over ssh and one lookup of the incus binary.
if ! "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "root@$CONTROL" true 2>/dev/null; then
  bad "cannot ssh to the control host $CONTROL as root; phase 6 could not give it an Incus remote for this machine"
else
  ok "ssh to the control host $CONTROL works"
  if ! on_control <<'R' >/dev/null 2>&1
command -v incus >/dev/null
R
  then
    bad "$CONTROL has no incus on PATH; it could not be given a remote for this machine"
  else
    ok "$CONTROL has incus"
  fi
fi

# The build is last because it is the slow part, and there is no point building a
# configuration for a machine that already failed a check. disko is in this configuration,
# so a successful build also proves the part that runs first on the target.
if [ "$PROBLEMS" -eq 0 ]; then
  echo "   building $TOPLEVEL_ATTR (this is the slow part)"
  if toplevel=$("$NIX" build --no-link --print-out-paths "$TOPLEVEL_ATTR"); then
    ok "the pm-vm-cloud system builds: $toplevel"
  else
    bad "the pm-vm-cloud system does not build; nothing was changed on any machine"
  fi
else
  warn "skipping the build check: earlier checks already failed"
fi

if [ "$PROBLEMS" -ne 0 ]; then
  echo
  echo "preflight FAILED with $PROBLEMS problem(s); nothing was changed on any machine." >&2
  printf '   took %ss\n' "$((SECONDS - PHASE_T0))" >&2
  exit 1
fi
phase_end

if [ "$PREFLIGHT_ONLY" = 1 ]; then
  echo
  echo "preflight OK; nothing was changed, and --preflight-only stops here"
  exit 0
fi

# ---------------------------------------------------------------------------------------
# Phase 2: install. From here every step writes to the Linode.
# ---------------------------------------------------------------------------------------

phase_begin "Installing NixOS (nixos-anywhere)"

# The image's host key and the installed system's host key are different keys. Forget the
# old one before nixos-anywhere connects, so its own ssh and kexec are not stopped by it.
forget_host_key "$DEST_ADDR" ||
  warn "could not remove the old key for $DEST_ADDR from $KNOWN_HOSTS; delete it by hand if ssh refuses the new one"

# A private directory holding exactly what nixos-anywhere copies into the new system's root
# before it boots: hermes's public key as root's authorized key, so the wait in phase 3 can
# log in. The directory dies with this script.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/install-cloud-host.XXXXXX")
cleanup() { if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi; }
trap cleanup EXIT
chmod 700 "$WORK"
mkdir -p "$WORK/root/.ssh"
chmod 700 "$WORK/root" "$WORK/root/.ssh"
cp "$PUBKEY" "$WORK/root/.ssh/authorized_keys"
chmod 600 "$WORK/root/.ssh/authorized_keys"
ok "staged hermes's public key for root's authorized_keys"

if ! "$NIX" run "$NIXOS_ANYWHERE" -- \
      --flake "$FLAKE" \
      --target-host "$TARGET" \
      --build-on local \
      --extra-files "$WORK"; then
  die "nixos-anywhere failed; the target is part-way through an install and must not be booted. Delete the Linode and create a fresh one from the provider image"
fi
ok "install finished; the target is rebooting"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 3: the new system's SSH.
# ---------------------------------------------------------------------------------------

phase_begin "Waiting for SSH on the new system"

# The installed system has just created its own host keys, so the image's entry (and anything
# nixos-anywhere's kexec added for this address) is stale. Forget it again now that the
# install has returned: the first ssh below must not meet an old key.
forget_host_key "$DEST_ADDR" ||
  warn "could not remove the old key for $DEST_ADDR from $KNOWN_HOSTS; delete it by hand if ssh refuses the new one"

deadline=$((SECONDS + 300))
while :; do
  if ssh_out=$("$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$TARGET" true 2>&1); then
    break
  fi
  case "$ssh_out" in
    *"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
      die "ssh refused the key at $TARGET: hermes still holds the old host key for that address and the installed system has a new one. The machine is installed and booting; remove the stale entry from $KNOWN_HOSTS and finish by hand (or rerun once the entry is gone). Nothing else has been changed"
      ;;
  esac
  if [ "$SECONDS" -ge "$deadline" ]; then
    die "the install finished but the new system has not answered ssh for 5 minutes. It may still be booting or may have failed to boot; check the provider's console. Nothing else has been changed"
  fi
  sleep 5
done
ok "the new system answers ssh at $TARGET"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 4: the sops age key, host to host.
# ---------------------------------------------------------------------------------------

phase_begin "Copying the sops age key"

# Straight from the source host into the target: it is never written on hermes, never in a
# variable this script prints, and never in the process list on either side. umask 077 before
# the file is created, so it is never briefly readable.
if ! "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$AGE_SRC" 'cat /etc/sops/age/keys.txt' \
   | "$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$TARGET" \
       "bash -c 'umask 077; mkdir -p /etc/sops/age && chmod 700 /etc/sops/age && cat > /etc/sops/age/keys.txt && chmod 600 /etc/sops/age/keys.txt'"; then
  die "the age key did not copy from $AGE_SRC to $TARGET; the machine is installed and reachable but has no sops key. Copy it by hand before using it"
fi

# Compare by digest, and say only whether they match: the hashes themselves are a
# fingerprint of the key.
src_hash=$("$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$AGE_SRC" "bash -c 'sha256sum /etc/sops/age/keys.txt'" | cut -d' ' -f1)
dst_hash=$("$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" "$TARGET" "bash -c 'sha256sum /etc/sops/age/keys.txt'" | cut -d' ' -f1)
if [ -z "$src_hash" ] || [ "$src_hash" != "$dst_hash" ]; then
  die "the age key copied to $TARGET differs from the one on $AGE_SRC; the machine is installed and reachable but its sops key is wrong. Copy it by hand"
fi
ok "age key match (checksums compared, not printed)"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 5: activate.
# ---------------------------------------------------------------------------------------

phase_begin "Activating the installed generation"

# nixos-anywhere boots the built generation but does not run its activation, so units that
# were not part of the boot (Incus, the firewall's interface rules) are not started yet.
if ! remote <<'R'
/run/current-system/bin/switch-to-configuration switch
R
then
  die "the machine booted but switch-to-configuration failed; it is running the booted generation without the switch, so some services are not started. Fix on the target with: /run/current-system/bin/switch-to-configuration switch"
fi
ok "switched to the installed generation"

# Enrolment is a unit, so a failure here is a unit failure and not a lost tailnet.
if ! remote <<'R'
systemctl restart tailscaled-autoconnect
R
then
  die "the system is active but tailscaled-autoconnect failed to restart; it has no tailnet address, so it cannot be reached by name. Check: journalctl -u tailscaled-autoconnect"
fi

# hermes already knows the name pm-vm-cloud from the machine this one replaces, and that
# machine's key is not this one's. Forget the short name and whatever MagicDNS FQDN it was
# recorded under, so the check below meets the new key rather than a stale one.
forget_host_key pm-vm-cloud pm-vm-cloud ||
  warn "could not remove the old pm-vm-cloud key from $KNOWN_HOSTS; delete it by hand if ssh refuses the new one"

# Two things have to be true before the name is usable: the node has an address, and hermes
# can reach it by name. Both are polled because enrolment takes a few seconds after the unit
# returns.
TT_IP=""
deadline=$((SECONDS + 180))
while [ "$SECONDS" -lt "$deadline" ]; do
  TT_IP=$(remote <<'R' || true
tailscale ip -4 2>/dev/null | head -n 1
R
)
  if [ -n "$TT_IP" ]; then
    if name_out=$("$SSH" "${SSH_OPTS[@]}" -i "$PRIVKEY" root@pm-vm-cloud true 2>&1); then
      break
    fi
    case "$name_out" in
      *"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
        die "the new system is on the tailnet but hermes refuses the host key for pm-vm-cloud: a stale entry remains in $KNOWN_HOSTS (a hashed one is left alone). The machine is installed, active and on the tailnet; remove that entry by hand to reach it by name"
        ;;
    esac
  fi
  TT_IP=""
  sleep 5
done
if [ -z "$TT_IP" ]; then
  # What the tailnet calls the node, if it joined at all: the next person needs to know
  # whether it never joined or joined under a suffixed name. --peers=false leaves only the
  # node's own DNSName in the JSON, so one sed reads it without jq.
  got_name=$(remote <<'R' || true
tailscale status --json --peers=false 2>/dev/null \
  | sed -n 's/.*"DNSName":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
R
  )
  got_name=${got_name%.}
  if [ -n "$got_name" ]; then
    die "the machine is installed and switched, but the name pm-vm-cloud did not come up within 3 minutes: the tailnet calls this node '${got_name%%.*}'. An old pm-vm-cloud record still holds the name; log that machine out ('tailscale logout' on it) and remove it in the Tailscale admin console. A re-run needs a fresh provider image, because preflight refuses a target that already runs NixOS. Log this node out ('tailscale logout' on it) before deleting the Linode, so its record goes with it"
  else
    die "the machine is installed and switched, but it has no tailnet name after 3 minutes. Check: systemctl status tailscaled-autoconnect on the target. A re-run needs a fresh provider image, because preflight refuses a target that already runs NixOS. Log this node out ('tailscale logout' on it) before deleting the Linode"
  fi
fi
ok "tailnet address $TT_IP; hermes reaches it as pm-vm-cloud"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 6: trust. move-pool.sh runs every Incus command on the control host and addresses
# this machine as the remote `pm-vm-cloud`. A reinstall gives this machine a new Incus
# certificate and a new tailnet address, so the remote the control host already has under
# that name points at the machine this one replaces: every move fails until trust is made
# again. The remote is added by name, not by address, so a changed tailnet address does not
# break it — the address it was added with last time was the fragile part.
# ---------------------------------------------------------------------------------------

phase_begin "Giving $CONTROL an Incus remote for this machine"

# One-time token from this machine, generated over ssh. It is a credential until it is used:
# it is never printed, never logged, and it reaches the control host inside the script text
# on stdin, so it is never in this script's own ssh command line.
token=$(remote <<R || token=""
set -eu
incus config trust add '$CONTROL' 2>/dev/null | tail -n 1
R
)
token=$(printf '%s' "$token" | tr -d '[:space:]')
# The token is pasted into the script that runs on the control host, so it may only contain
# the characters a token is made of: anything else (a quote, above all) is refused here
# rather than breaking that script half way.
case "$token" in
  ''|*[!A-Za-z0-9._=+/-]*) token="" ;;
esac
if [ -z "$token" ]; then
  die "incus config trust add on $TARGET produced no token; the machine is installed and on the tailnet but $CONTROL has no remote for it. To finish by hand: run 'incus config trust add $CONTROL' on $TARGET, then on $CONTROL: incus remote add pm-vm-cloud https://pm-vm-cloud:8443 --token <token> --accept-certificate"
fi

# By name when the name resolves to this machine's tailnet address, which is what the
# tailnet's DNS should say now that the old node is gone. When it does not, an address is
# used and said out loud: that is the case that breaks at the next reinstall.
REMOTE_URL=""
resolved=$(on_control <<'R' || true
getent hosts pm-vm-cloud 2>/dev/null | awk '{print $1}' | head -n 1
R
)
resolved=$(printf '%s' "$resolved" | head -n 1 | tr -d '[:space:]')
if [ "$resolved" = "$TT_IP" ]; then
  REMOTE_URL="https://pm-vm-cloud:8443"
  ok "pm-vm-cloud resolves to $TT_IP on $CONTROL; the remote will use the name"
elif [ -z "$resolved" ]; then
  REMOTE_URL="https://${TT_IP}:8443"
  warn "pm-vm-cloud does not resolve on $CONTROL; falling back to the tailnet address $TT_IP. That remote breaks if this node's address ever changes"
else
  REMOTE_URL="https://${TT_IP}:8443"
  warn "pm-vm-cloud resolves to $resolved on $CONTROL, not to this machine at $TT_IP (the old node is probably still cached); falling back to the tailnet address $TT_IP"
fi

# Remove first, then add: `incus remote add` refuses a name that already exists, and the
# existing one is the stale one. If the add fails, the control host is left without a remote
# for this machine — which is the state move-pool.sh refuses in, not a state that misleads.
if ! on_control <<R
set -eu
url='$REMOTE_URL'
token='$token'
if incus remote list --format csv | cut -d, -f1 | grep -qx 'pm-vm-cloud'; then
  incus remote remove pm-vm-cloud
fi
incus remote add pm-vm-cloud "\$url" --token "\$token" --accept-certificate
R
then
  unset token
  die "could not add the Incus remote pm-vm-cloud on $CONTROL; it now has no remote for this machine, so move-pool.sh would refuse. The machine is installed, active and on the tailnet. To finish by hand: run 'incus config trust add $CONTROL' on $TARGET for a token, then on $CONTROL: incus remote add pm-vm-cloud $REMOTE_URL --token <token> --accept-certificate"
fi
unset token
ok "$CONTROL added pm-vm-cloud as $REMOTE_URL"

# The remote is only useful if it answers. This is the same call move-pool.sh makes first.
if ! on_control <<'R' >/dev/null 2>&1
incus list pm-vm-cloud: --format csv
R
then
  die "$CONTROL added the remote but cannot list containers on it; move-pool.sh would refuse. The machine is installed, active and on the tailnet. Check on $CONTROL: incus info pm-vm-cloud:"
fi
ok "$CONTROL lists containers through pm-vm-cloud:"
phase_end

# ---------------------------------------------------------------------------------------
# Phase 7: verify. Every check prints PASS or FAIL, and any FAIL makes the script exit
# non-zero: a host that is up but not the declared host is not an installed host.
# ---------------------------------------------------------------------------------------

phase_begin "Verifying"
VERIFY_FAILED=0
pass() { printf '   PASS %s\n' "$*"; }
fail() { printf '   FAIL %s\n' "$*" >&2; VERIFY_FAILED=$((VERIFY_FAILED + 1)); }

sys_state=$(remote <<'R' || true
systemctl is-system-running 2>/dev/null || true
R
)
failed_units=$(remote <<'R' || true
systemctl list-units --state=failed --no-legend --plain --no-pager 2>/dev/null | wc -l | tr -d ' '
R
)
if [ "$sys_state" = "running" ] && [ "${failed_units:-1}" = "0" ]; then
  pass "system is running with no failed units"
else
  fail "system is '${sys_state:-unknown}' with ${failed_units:-?} failed unit(s); see systemctl --failed on the target"
fi

mounts=$(remote <<'R' || true
printf '%s|%s|%s\n' \
  "$(findmnt -no SOURCE / 2>/dev/null)" \
  "$(findmnt -no FSTYPE / 2>/dev/null)" \
  "$(swapon --show=NAME --noheadings 2>/dev/null | head -n 1 | tr -d ' ')"
R
)
mount_src=${mounts%%|*}
rest=${mounts#*|}
mount_fs=${rest%%|*}
swap_dev=${rest#*|}
if [ "$mount_src" = "/dev/sda" ] && [ "$mount_fs" = "ext4" ]; then
  pass "/ is /dev/sda ext4"
else
  fail "/ is '${mount_src:-?}' ${mount_fs:-?}; expected /dev/sda ext4"
fi
if [ "$swap_dev" = "/dev/sdb" ]; then
  pass "swap is /dev/sdb"
else
  fail "swap is '${swap_dev:-none}'; expected /dev/sdb"
fi

host_name=$(remote <<'R' || true
hostname
R
)
ts_line=$(tailscale status 2>/dev/null | grep -E "^[^[:space:]]+[[:space:]]+pm-vm-cloud[[:space:]]" | head -n 1 || true)
if [ "$host_name" = "pm-vm-cloud" ] && [ -n "$ts_line" ] && ! printf '%s' "$ts_line" | grep -q 'offline'; then
  pass "hostname is pm-vm-cloud and the tailnet node pm-vm-cloud is online"
else
  fail "hostname is '${host_name:-?}' and the tailnet entry is '${ts_line:-missing}'; expected an online node named pm-vm-cloud"
fi

# Incus starts with the switch; give it a moment rather than call it missing on the first try.
i=0
while [ "$i" -lt 12 ]; do
  if remote <<'R' >/dev/null 2>&1
incus info
R
  then break; fi
  i=$((i + 1))
  sleep 5
done
incus_addr=$(remote <<'R' || true
incus info 2>/dev/null | sed -n 's/^[[:space:]]*core\.https_address:[[:space:]]*//p' | head -n 1
R
)
if [ -z "$incus_addr" ]; then
  # Some versions only list the server config in `incus config show`; ask for the key.
  incus_addr=$(remote <<'R' || true
incus config get core.https_address 2>/dev/null || true
R
  )
fi
incus_addr=$(printf '%s' "$incus_addr" | head -n 1 | tr -d '[:space:]')
if [ "$incus_addr" = ":8443" ]; then
  pass "incus answers with core.https_address :8443"
else
  fail "incus reports core.https_address '${incus_addr:-unset}'; a move expects :8443"
fi
incus_profiles=$(remote <<'R' || true
incus profile list --format csv 2>/dev/null | cut -d, -f1
R
)
if printf '%s\n' "$incus_profiles" | grep -qx 'default' && printf '%s\n' "$incus_profiles" | grep -qx 'pool'; then
  pass "incus profiles default and pool exist"
else
  fail "incus profiles are '$(printf '%s' "$incus_profiles" | tr '\n' ' ')'; expected default and pool"
fi
incus_networks=$(remote <<'R' || true
incus network list --format csv 2>/dev/null | cut -d, -f1
R
)
if printf '%s\n' "$incus_networks" | grep -qx 'incusbr0'; then
  pass "incus network incusbr0 exists"
else
  fail "incus networks are '$(printf '%s' "$incus_networks" | tr '\n' ' ')'; expected incusbr0"
fi

# The API is for the other Incus host, over the tailnet. Reached from hermes, the public
# address must refuse and the tailnet address must answer: anything else means the firewall
# rule is on the wrong interface, and the port is exposed to the internet.
if timeout 6 nc -z -w5 "$DEST_ADDR" 8443 >/dev/null 2>&1; then
  fail "port 8443 answers on the PUBLIC address $DEST_ADDR; the Incus API must be reachable only on tailscale0"
else
  pass "port 8443 is closed on the public address"
fi
if [ -n "$TT_IP" ] && timeout 6 nc -z -w5 "$TT_IP" 8443 >/dev/null 2>&1; then
  pass "port 8443 is open on the tailnet address $TT_IP"
else
  fail "port 8443 does not answer on the tailnet address ${TT_IP:-unknown}; another Incus host could not reach this one"
fi

# The move depends on this one direction of trust: the control host addresses this machine
# as a remote, and nothing goes the other way. A remote that exists but does not answer
# would pass a check of names only, so this lists containers through it.
if on_control <<'R' >/dev/null 2>&1
incus list pm-vm-cloud: --format csv
R
then
  pass "$CONTROL can reach pm-vm-cloud as an Incus remote"
else
  fail "$CONTROL cannot reach pm-vm-cloud as an Incus remote; move-pool.sh would refuse at preflight"
fi

# Effective configuration, not the file: a later Include makes a file line meaningless. The
# file is the fallback if sshd cannot dump its configuration.
sshd_pw=$(remote <<'R' || true
sshd_bin=$(command -v sshd 2>/dev/null || echo /run/current-system/sw/bin/sshd)
"$sshd_bin" -T 2>/dev/null | grep -i '^passwordauthentication ' || \
  grep -i '^[[:space:]]*PasswordAuthentication[[:space:]]' /etc/ssh/sshd_config 2>/dev/null || true
R
)
sshd_pw=$(printf '%s' "$sshd_pw" | head -n 1 | tr '[:upper:]' '[:lower:]' | tr -s ' ' | sed 's/[[:space:]]*$//')
if [ "$sshd_pw" = "passwordauthentication no" ]; then
  pass "sshd has PasswordAuthentication no"
else
  fail "sshd password authentication is '${sshd_pw:-unknown}'; this machine is on a public address and must take keys only"
fi

phase_end

if [ "$VERIFY_FAILED" -ne 0 ]; then
  echo
  echo "install-cloud-host: the machine is installed and reachable, but $VERIFY_FAILED check(s) FAILED." >&2
  echo "  See the FAIL lines above. It is not the declared pm-vm-cloud host yet; do not move the pool onto it." >&2
  exit 1
fi

echo
echo "pm-vm-cloud is installed at $DEST_ADDR, on the tailnet at $TT_IP, and every check passed."
echo "Next, by hand: create the pool container on it (hosts/phillymasters/README.md)."
