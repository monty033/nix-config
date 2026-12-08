{ config, pkgs, inputs, ... }:
let
  # Shared options for on-demand NFS mounts over Tailscale.
  # Uses x-systemd.mount-timeout (not device-timeout, which only applies to block devices)
  # and orders on tailscaled.service rather than the one-shot autoconnect enrolment unit.
  nfsOptions = [
    "x-systemd.automount"
    "noauto"
    "nofail"
    "_netdev"
    "x-systemd.idle-timeout=600"
    "x-systemd.mount-timeout=5"
    "x-systemd.requires=tailscaled.service"
    "x-systemd.after=tailscaled.service"
    "soft"
    "timeo=50"
    "retrans=3"
  ];
in {

  imports = [ ../../common ];

  users.users.patrick = {

      packages = with pkgs; [
        nfs-utils
        standardnotes
      ];
  };

  # Mount NFS shares in home directory over Tailscale on demand
  fileSystems."/home/patrick/mnt/media" = {
    device = "truenas:/mnt/HDD-Mirror-01/media";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/home/patrick/mnt/home_media" = {
    device = "truenas:/mnt/HDD-Mirror-01/home_media";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/home/patrick/mnt/nextcloud" = {
    device = "truenas:/mnt/HDD-Mirror-01/drive/patrick/files";
    fsType = "nfs";
    options = nfsOptions;
  };

  fileSystems."/home/patrick/mnt/general" = {
    device = "truenas:/mnt/HDD-Mirror-01/general";
    fsType = "nfs";
    options = nfsOptions;
  };

  systemd.tmpfiles.rules = [
    "d /home/patrick/mnt 0755 patrick users -"
    "d /home/patrick/mnt/media 0755 patrick users -"
    "d /home/patrick/mnt/home_media 0755 patrick users -"
    "d /home/patrick/mnt/nextcloud 0755 patrick users -"
    "d /home/patrick/mnt/general 0755 patrick users -"
  ];

  boot.supportedFilesystems = [ "nfs" ];

}
