{ config, pkgs, modulesPath, inputs, outputs, ... }:

{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    # The service module lives with the production VM host; it reads its
    # frigate-config.yml from its own directory, and this LXC overrides
    # hwaccel = preset-intel-qsv-h264 for the iGPU it had.
    ../frigate/frigate-service.nix
  ];

  # No extra packages needed - Frigate includes go2rtc

  networking.hostName = "frigate";

  services.openssh.enable = true;

  # The LXC has the Intel iGPU, so it keeps OpenVINO on the GPU. The shared
  # service renders this into the Frigate detectors block.
  extra-services.frigate.detector = {
    type = "openvino";
    device = "GPU";
  };
  extra-services.frigate.hwaccel = "preset-intel-qsv-h264";
  # Same identity the LXC has always used. The VM now uses it too; rollback
  # requires stopping the VM first (both would hold 192.168.86.116).
  extra-services.frigate.mqttClientId = "frigate";

  extra-services.tailscale = {
    enable = true;
    lxc = true;
  };
  extra-services.host-checkin.enable = true;

  system.stateVersion = "25.05";
}
