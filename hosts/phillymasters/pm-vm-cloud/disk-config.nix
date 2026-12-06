# Linode's own layout, the same as bifrost's: each Linode "disk" is a whole block device with
# no partition table. sda is the root filesystem; sdb is swap. Linode's GRUB 2 boot profile
# reads /boot/grub/grub.cfg straight off sda, so there is no boot partition to declare.
# Checked against the node on 2026-12-06 (Debian 12 as delivered): sda 49.5 GiB ext4, sdb 496 MiB swap.
{
  disko.devices.disk = {
    root = {
      type = "disk";
      device = "/dev/sda";
      content = {
        type = "filesystem";
        format = "ext4";
        mountpoint = "/";
      };
    };
    swap = {
      type = "disk";
      device = "/dev/sdb";
      content.type = "swap";
    };
  };
}
