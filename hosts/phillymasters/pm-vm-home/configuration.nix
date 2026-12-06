{ config, lib, pkgs, ... }:

# The home Incus host: a small NixOS VM on Proxmox (stark, VM 136) that runs the
# Philly Masters container off-season. It exists only to run Incus; the pool and
# everything about it are in hosts/phillymasters/phillymasters.
{
  imports = [ ./hardware-configuration.nix ];

  # The folder name is the hostname, as AGENT.md requires; the shared auto-upgrade
  # looks this configuration up by that name.
  networking.hostName = "pm-vm-home";

  system.stateVersion = "26.05";

  # BIOS boot from the virtio disk: grub's core image goes in the 1 MiB BIOS-boot
  # partition (sda2) and its files in the ESP at /boot. There is no EFI here.
  boot.loader.grub.enable = true;
  boot.loader.grub.efiSupport = false;
  boot.loader.grub.devices = [ "/dev/sda" ];

  # Addressing is DHCP: no address is pinned here, and none should be. The host's
  # stable name is its tailnet identity, which extra-services.tailscale below gives
  # it on the first switch; the LAN address is only how it is reached until then.
  # Nothing depends on a particular lease, and no tailnet address is written down
  # anywhere in this folder: Tailscale assigns it.
  networking.useDHCP = true;

  # Deny by default, and part of this first switch rather than later polish. The
  # openings are only what the machine needs: SSH (22, opened by services.openssh)
  # for the first reach over the LAN, the Incus API (8443) on tailscale0 only, and
  # the container bridge, which modules/incus-host.nix trusts so containers can
  # reach their gateway. Once the tailnet is proven, SSH can be narrowed to
  # tailscale0 and the LAN opening dropped.
  networking.firewall.enable = true;

  # The way in for deploys and for nixos-rebuild --target-host. The keys are in
  # hosts/common; this only makes sure the daemon stays on across a switch.
  services.openssh.enable = true;

  # Proxmox has the guest agent enabled; keep it reporting.
  services.qemuGuest.enable = true;

  # The host's own tailnet identity, and the Incus API over it (modules/incus-host.nix
  # allows that port only on tailscale0).
  extra-services.tailscale.enable = true;
  extra-services.incus-host.enable = true;
}
