{ ... }:

# Disk layout for VM 124. GPT with a 512 MiB ESP at /boot and the rest as ext4 /,
# installed by nixos-anywhere (S107). The ESP is separate because the guest boots
# with systemd-boot under OVMF, unlike pm-vm-home's BIOS/grub layout.
{
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/vda";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          priority = 1;
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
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
}
