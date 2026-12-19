{ config, pkgs, modulesPath, inputs, outputs, ... }:

{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ./frigate-service.nix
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
  # Same identity the LXC has always used; the VM must not share it.
  extra-services.frigate.mqttClientId = "frigate";

  extra-services.tailscale = {
    enable = true;
    lxc = true;
  };
  extra-services.host-checkin.enable = true;

  system.stateVersion = "25.05";
}
