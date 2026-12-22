{ config, lib, pkgs, ... }:

# Frigate VM on Stark (Proxmox VM 142). The service itself is shared with the
# LXC in ../frigate/frigate-service.nix; this file is only what differs because
# it is a q35 VM rather than a Proxmox LXC.
{
  networking.hostName = "frigate-vm";

  system.stateVersion = "26.05";

  services.openssh.enable = true;

  # UEFI boot from the virtio-scsi disk (disko.nix writes the ESP at /boot).
  # systemd-boot is EFI-only, so it cannot fall back to a BIOS install.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = false;
  boot.loader.efi.efiSysMountPoint = "/boot";

  # Static addressing: 192.168.86.142 on the home LAN. ens18 is the virtio
  # interface's slot-based name on this Proxmox VM (same convention as
  # pm-vm-home). The tailnet address comes from extra-services.tailscale.
  networking.useDHCP = false;
  networking.interfaces.ens18.ipv4.addresses = [
    {
      address = "192.168.86.142";
      prefixLength = 24;
    }
  ];
  networking.defaultGateway = "192.168.86.1";
  networking.nameservers = [ "192.168.86.1" ];

  # The VM has no iGPU, so the Intel GPU stack the LXC relies on is absent.
  # Detection comes from the Coral (passed through from Stark) or the CPU
  # detector; decoding is CPU until a decoder gate proves otherwise.
  hardware.intelGpu.enable = lib.mkForce false;

  # The initrd must carry virtio_scsi: without it the root disk is invisible
  # at boot and the system drops into emergency mode.
  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_scsi" ];
  boot.kernelModules = [ "virtio_scsi" ];

  # Coral TPU (M.2 A+E, passed through from Stark as a PCIe device). nixpkgs
  # provides the gasket kernel module and the apex udev rule; the guest gets
  # the card only once Stark's IOMMU group is verified (plan gate S20).
  hardware.coral.pcie.enable = true;

  # Frigate on this VM: no iGPU here, so the LXC's OpenVINO detector does not
  # apply and the detector is chosen through the shared service option.
  # The Coral Edge TPU (PCIe, /dev/apex_0) is passed through from Stark and is
  # the only detector on this host.
  extra-services.frigate.detector = {
    type = "edgetpu";
    device = "pci";
  };
  # No iGPU in the VM: software decoding (the shared default removes the QSV line).
  # Its own MQTT client id so it cannot kick the LXC off the shared broker.
  extra-services.frigate.mqttClientId = "frigate-vm";

  extra-services.tailscale = {
    enable = true;
    lxc = false;
  };
  extra-services.host-checkin.enable = true;
}
