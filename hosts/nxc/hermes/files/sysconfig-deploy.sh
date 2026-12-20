#!/bin/sh
# Root-owned deploy runner for nix-config master.
#
# Trust boundary: the agent controls exactly one input -- it can create the
# trigger file /var/lib/sysconfig/in/request. Everything else is decided here:
# the repository is fetched from Forgejo into a root-owned mirror, the tip is
# gated by sysconfig-deploy-gate.py (merged PR, authored by the agent account,
# merged by Patrick), and the switch runs this script's fixed arguments only.
# Nothing the agent writes feeds the build: no branch, ref, commit, path or
# option is read from the trigger.
set -eu

state=/var/lib/sysconfig
build=$state/build
out=$state/out
mirror=$state/repo.git
# Set by the unit wrapper (a store path); never taken from the state directory,
# which the agent could otherwise influence.
gate=${SYSCONFIG_DEPLOY_GATE:?gate path not set}
url=https://git.montycasa.net/patrick/nix-config.git

finish() {
  rc=$?
  trap - EXIT
  # Claim the trigger first so a failure cannot leave it looping.
  rm -rf -- "$state/in/request" 2>/dev/null || true
  rm -rf -- "$build/src" "$build/home" 2>/dev/null || true
  # Publish this run's outcome atomically; never write through a symlink.
  if [ -d "$out" ] && [ ! -L "$out" ]; then
    tmp=$build/status.$$
    if printf '{"ok":%s,"rc":%s,"at":"%s"}\n' \
        "$([ "$rc" -eq 0 ] && echo true || echo false)" "$rc" "$(date -Iseconds)" > "$tmp" 2>/dev/null; then
      chmod 0644 "$tmp" 2>/dev/null || true
      mv -f "$tmp" "$out/status.json" 2>/dev/null || true
    fi
  fi
  exit "$rc"
}

# Refuse a symlinked or non-directory state root before any write.
for d in "$state" "$state/in" "$state/out" "$state/build"; do
  if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
    echo "sysconfig-deploy: refusing: $d is not a plain directory" >&2
    exit 1
  fi
done
install -d -m 0755 -o root -g root "$state" "$state/out"
install -d -m 0700 -o root -g root "$state/build"
install -d -m 1733 -o root -g root "$state/in"
trap finish EXIT

# Started by systemd.paths.sysconfig-deploy when the trigger appears, so an
# absent trigger is a skip (exit 1 would mark the unit failed, and a failed
# unit must mean a real problem). A symlink is refused: the trigger dir is
# agent-writable, so the trigger must be a real file, not a link to one.
if [ -L "$state/in/request" ]; then
  echo "sysconfig-deploy: refusing a symlinked trigger" >&2
  exit 1
fi
[ -e "$state/in/request" ] || { echo "sysconfig-deploy: no trigger, nothing to do" >&2; exit 0; }

# A fresh root-owned home keeps the build away from any inherited nix.conf.
home=$build/home
rm -rf -- "$home"
install -d -m 0700 -o root -g root "$home"
export HOME=$home
export XDG_CONFIG_HOME=$home/.config
export NIX_CONFIG='experimental-features = nix-command flakes'

umask 077
rm -rf "$mirror"
git init --quiet --bare "$mirror"
git --git-dir="$mirror" remote add origin "$url"
git --git-dir="$mirror" fetch --quiet --no-tags --depth=1 origin \
  +refs/heads/master:refs/remotes/origin/master
tip=$(git --git-dir="$mirror" rev-parse refs/remotes/origin/master)

# The gate: refuses with one reason line on stdout. It gets the tip and the
# root-owned mirror, so it can check the merge's parents against the PR.
# The gate is a store .py (mode 0444), so it runs through the interpreter that
# is on this unit's PATH -- invoking it directly is "Permission denied".
if ! verdict=$(python3 "$gate" "$tip" "$mirror"); then
  echo "sysconfig-deploy: $verdict" >&2
  # The reason goes to a plain text file, not into JSON: it is a fixed
  # message from the gate, and hand-rolled JSON escaping is how a status
  # file becomes unparseable.
  if [ -d "$out" ] && [ ! -L "$out" ]; then
    printf '%s\n' "$verdict" > "$build/refusal.txt"
    chmod 0644 "$build/refusal.txt"
    mv -f "$build/refusal.txt" "$out/last-refusal.txt"
  fi
  exit 3
fi
rm -f "$out/last-refusal.txt"
echo "sysconfig-deploy: $verdict" >&2

src=$build/src
rm -rf -- "$src"
mkdir -m 0700 "$src"
git --git-dir="$mirror" archive --format=tar "$tip" | tar --no-same-owner -x -C "$src"
if [ -n "$(find "$src" -type l -print -quit)" ]; then
  echo "sysconfig-deploy: refusing to build a tree containing symlinks" >&2
  exit 1
fi
cd "$src"

# Fixed arguments only. --impure because the flake reads the host's paths.
nix build --impure --no-write-lock-file \
  '.#nixosConfigurations.hermes.config.system.build.toplevel' \
  --out-link "$build/current"
"$build/current"/bin/switch-to-configuration switch
echo "sysconfig-deploy: switched to $tip" >&2
