{ config, lib, pkgs, modulesPath, ... }:

# Checked against the running machine on 2026-12-06 rather than trusted as written.
# sda is GPT; sda2 is grub's 1 MiB BIOS-boot partition; sda1 is not unused, it is
# the ESP mounted at /boot, and that is where the kernels and grub.cfg live
# (grub.cfg's entries find it by its UUID). The root filesystem and both UUIDs
# match the machine.
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [ "ata_piix" "uhci_hcd" "virtio_pci" "sr_mod" "virtio_blk" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  fileSystems."/" = {
    device = "/dev/disk/by-uuid/f222513b-ded1-49fa-b591-20ce86a2fe7f";
    fsType = "ext4";
  };

  # Without this the ESP would only be mounted by systemd's GPT auto-generator,
  # and a rebuild would write kernels and grub.cfg to a /boot directory on the root
  # filesystem while grub kept reading them from the ESP.
  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/12CE-A600";
    fsType = "vfat";
    options = [ "fmask=0077" "dmask=0077" ];
  };

  swapDevices = [ ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
