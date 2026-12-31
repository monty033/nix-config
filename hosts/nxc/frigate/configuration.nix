{ config, lib, pkgs, ... }:

# Frigate VM on Stark (Proxmox VM 142), the production Frigate since the
# 2026-12-22 cutover. The service itself is shared with the retired LXC
# definition in ../frigate-lxc; this file is only what differs because it is a
# q35 VM rather than a Proxmox LXC.
{
  networking.hostName = "frigate";

  system.stateVersion = "26.05";

  services.openssh.enable = true;

  # UEFI boot from the virtio-scsi disk (disko.nix writes the ESP at /boot).
  # systemd-boot is EFI-only, so it cannot fall back to a BIOS install.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = false;
  boot.loader.efi.efiSysMountPoint = "/boot";

  # Static addressing: the VM took over 116's identity at cutover, so it keeps
  # 192.168.86.116. ens18 is the virtio interface's slot-based name on this
  # Proxmox VM (same convention as pm-vm-home). The tailnet address comes from
  # extra-services.tailscale.
  networking.useDHCP = false;
  networking.interfaces.ens18.ipv4.addresses = [
    {
      address = "192.168.86.116";
      prefixLength = 24;
    }
  ];
  networking.defaultGateway = "192.168.86.1";
  networking.nameservers = [ "192.168.86.1" ];

  # Camera-VLAN leg (net1 on Stark, vmbr0 tag=10). The five cameras live on
  # 192.168.10.50-54, so the RTSP streams go straight from the switch to this
  # interface instead of being routed by OPNsense: recording keeps running
  # while the firewall is down, and the firewall VM stops moving ~20 Mbps of
  # video on Loki. .40 sits below the IoT DHCP pool (192.168.10.150-250) and
  # is unused by every reservation in inventory/default.nix. No gateway: the
  # default route stays on ens18. IPv6 is off so this leg carries no
  # link-local or global address.
  networking.interfaces.ens19.ipv4.addresses = [
    {
      address = "192.168.10.40";
      prefixLength = 24;
    }
  ];
  boot.kernel.sysctl = {
    "net.ipv6.conf.ens19.disable_ipv6" = 1;
    "net.ipv6.conf.ens19.accept_ra" = 0;
  };

  # Intel iGPU: Stark splits its iGPU with GVT-g and passes one V5_8 slice to
  # this VM as a second PCI device (hostpci1). It provides VAAPI video decode;
  # detection still runs on the Coral (passed through as hostpci0).
  hardware.intelGpu.enable = true;

  # The initrd must carry virtio_scsi: without it the root disk is invisible
  # at boot and the system drops into emergency mode.
  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_scsi" ];
  boot.kernelModules = [ "virtio_scsi" ];

  # Coral TPU (M.2 A+E, passed through from Stark as a PCIe device). nixpkgs
  # provides the gasket kernel module and the apex udev rule.
  hardware.coral.pcie.enable = true;

  # Frigate on this VM: the Coral Edge TPU (PCIe, /dev/apex_0) is passed
  # through from Stark and is the only detector on this host.
  extra-services.frigate.detector = {
    type = "edgetpu";
    device = "pci";
    plusModelId = "4baafd19abf44858bc418a5302cc85d4"; # Frigate+ yolov9s base model
  };
  # Decode on the GVT-g vGPU via VAAPI; the Coral stays the detector.
  extra-services.frigate.hwaccel = "preset-vaapi";
  # Same MQTT client id the LXC always used, so the HA integration and the
  # broker see no identity change at cutover.
  extra-services.frigate.mqttClientId = "frigate";

  extra-services.tailscale = {
    enable = true;
    lxc = false;
  };
  extra-services.host-checkin.enable = true;

  # Every host service is opened on ens18 only, so no host port answers on the
  # camera-VLAN leg: nothing on the IoT segment may reach the Frigate UI/API
  # (Linux answers for any local address on any interface, so binding the UI to
  # the LAN address would not isolate it). The port lists that services.openssh
  # (tcp), services.tailscale (udp) and extra-services.frigate
  # (5000/8554/8555/1984/8971, udp/8555) add globally are switched off at the
  # source and re-added per interface below. ICMP echo is a global switch in
  # NixOS, so allowPing is off as well - nothing probes this host by ping.
  # Tailscale's own ts-input chain still accepts its WireGuard port on any
  # interface; that only answers authenticated peers.
  extra-services.frigate.networkInterface = "ens18";
  services.openssh.openFirewall = false;
  services.tailscale.openFirewall = lib.mkForce false;
  networking.firewall.allowPing = false;
  networking.firewall.interfaces.ens18.allowedTCPPorts = config.services.openssh.ports;
  networking.firewall.interfaces.ens18.allowedUDPPorts = [ config.services.tailscale.port ];
}
