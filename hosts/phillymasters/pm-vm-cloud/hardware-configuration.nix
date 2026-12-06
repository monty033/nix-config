{ lib, modulesPath, ... }:

# A Linode (shared CPU, 1 vCPU, 2 GiB), set up the way bifrost is. Checked against the node on
# 2026-12-06: BIOS boot, virtio disk and network (virtio_scsi, virtio_net), the kernel given
# console=ttyS0,19200n8 and net.ifnames=0, so the interface is eth0.
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_scsi" "ahci" "sd_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  # Linode's console (LISH) is the serial port; without these the console is blank.
  boot.kernelParams = [ "console=ttyS0,19200n8" ];
  boot.loader.grub.extraConfig = ''
    serial --speed=19200 --unit=0 --word=8 --parity=no --stop=1;
    terminal_input serial;
    terminal_output serial;
  '';

  # Linode's GRUB 2 profile loads grub.cfg from the root filesystem itself, so NixOS only
  # writes the menu ("nodev") and installs no boot sector.
  boot.loader.grub.forceInstall = true;
  boot.loader.grub.device = "nodev";
  boot.loader.timeout = 10;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
