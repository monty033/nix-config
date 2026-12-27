# frigate_host

Prepare a Proxmox VE node to run the Frigate NVR VM on NixOS with:

- the Intel iGPU exposed as a GVT-g vGPU slice (`i915-GVTg_V5_8`) for Frigate's
  VAAPI decode, and
- IOMMU ready for PCI passthrough of the Coral Edge TPU.

The role only touches the Proxmox host prerequisites. The Frigate guest itself
lives in `hosts/nxc/frigate` and is deployed as a NixOS VM separately.

## What it changes

- `/etc/modprobe.d/i915-gvt.conf`: `options i915 enable_gvt=1`
- `/etc/modules-load.d/kvmgt.conf`: `kvmgt`
- If no IOMMU groups exist, adds `intel_iommu=on iommu=pt` to
  `/etc/kernel/cmdline` and refreshes the Proxmox boot config.
- Reboots the host when a change is needed to activate GVT-g or IOMMU, then
  asserts `enable_gvt=Y`, `/sys/module/kvmgt`, the configured mdev type on the
  Intel iGPU, `/dev/dri/renderD128`, and at least one IOMMU group.
  Set `frigate_host_reboot_on_change: false` to stage changes without reboot.

## Enabling it on a host

In `ansible/inventory/hosts.yml` add `frigate_host: true` under the node's
entry, then run the cluster playbook:

```sh
ansible-playbook playbooks/host_cluster_nodes.yml --limit <host>
```

## New Frigate machine (on the Proxmox side)

1. Add the node to the inventory with `frigate_host: true` and run the
   playbook above.
2. Create or move the NixOS Frigate VM (config under `hosts/nxc/frigate`) and
   attach its two PCI devices:
   - Coral TPU as `hostpci0` (for example `0000:03:00.0,pcie=1`)
   - Intel iGPU vGPU as `hostpci1`:
     `0000:00:02.0,mdev=i915-GVTg_V5_8`
   Keep `hostpci1` distinct from `hostpci0`; the vGPU consumes one of the two
   `i915-GVTg_V5_8` slots (the other types are `i915-GVTg_V5_4` with one slot).
3. Boot the VM and check `/dev/apex_0` and `/dev/dri/renderD128` exist, then
   set the VM's `hardware.intelGpu.enable = true` and
   `extra-services.frigate.hwaccel = "preset-vaapi"` in nix-config.

## Rollback

Remove the two files and the `frigate_host: true` inventory setting, reboot the
host, and detach `hostpci1` from the VM while it is stopped (`qm set <vmid>
--delete hostpci1`). The Frigate VM can then run software decode with the
Coral detector unchanged.
