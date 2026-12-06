{ lib, modulesPath, ... }:

# The Philly Masters pool as an Incus system container: the same pool.nix as the Proxmox guest
# (hosts/nxc/phillymasters, until the cutover), inside NixOS's LXC-container profile instead of Proxmox's.
#
# One container, moved whole between Incus hosts (pm-vm-home off-season, pm-vm-cloud for a game;
# see hosts/phillymasters/README.md). Everything that makes it the pool travels inside it: the database,
# the Tailscale state (so it stays `phillymasters` at the same tailnet address), the sops age key,
# and the SSH host keys. Bifrost, deploys and backups address it by that tailnet address and never
# need to know which host it is on.
#
# The host's `pool` profile (modules/incus-host.nix) gives it /dev/net/tun for Tailscale and the
# nesting NixOS needs.
{
  imports = [
    ../../common
    (modulesPath + "/virtualisation/lxc-container.nix")
    ../common/pool.nix
  ];

  # The pool's hostname, written by NixOS itself (environment.etc.hostname), so it is right on
  # first boot and stays right after a copy to the other host. Not taken from the Incus container
  # name: the machine's identity is the pool's, and a copy under another name must still be
  # `phillymasters` for the tailnet and for anyone reading a log. (The Proxmox guest has the same
  # name, set by Proxmox; proxmox-lxc.nix forces this option to the empty string there.)
  networking.hostName = "phillymasters";

  # The shared host settings turn on auto-upgrade, which fetches
  # `nixosConfigurations.<hostname>` from the public flake. This container's hostname is
  # `phillymasters`, which is the Proxmox guest's configuration: an upgrade would boot the
  # container into the wrong shape, with Proxmox's LXC profile instead of Incus's. System updates
  # to this container are deliberate, in the cutover and move steps in the README.
  extra-services.auto-upgrade.enable = lib.mkForce false;
}
