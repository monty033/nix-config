{ lib, modulesPath, ... }:

# VM 124 on Starlord: q35, OVMF, virtio disk and network. Measured against the
# S106 `qm create` line rather than assumed: the root and ESP are produced by
# disk-config.nix (disko), so this file carries only what the hypervisor supplies.
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_scsi" "ahci" "sd_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  # The serial console is what nixos-anywhere and `qm terminal` use.
  boot.kernelParams = [ "console=ttyS0,115200n8" ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
