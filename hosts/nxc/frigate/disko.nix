# Disk layout for the Frigate VM (Proxmox VM 142 on Stark).
#
# The VM boots OVMF (q35) from a virtio-scsi disk, which Proxmox exposes as
# /dev/sda. The ESP is the only boot partition needed; there is no BIOS-boot
# partition on UEFI. nixos-anywhere runs disko on this layout.
{
  disko.devices = {
    disk.main = {
      device = "/dev/sda";
      type = "disk";
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "fmask=0077" "dmask=0077" ];
            };
          };
          root = {
            size = "100%";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
            };
          };
        };
      };
    };
  };
}
