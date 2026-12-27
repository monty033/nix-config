# Frigate VM on Stark (Proxmox VM 142)

NixOS guest for VM 142, the production Frigate since the 2026-12-22 cutover
from LXC 116 (retired, kept under ../frigate-lxc for rollback). The Coral TPU
(M.2 A+E) is passed through from Stark; the service file is shared with the
retired LXC definition.

- Installed with nixos-anywhere (disko formats the virtio disk).
- Address: 192.168.86.116 on the home LAN (took over 116's identity), NIC slotted as ens18 (q35).
- Intel iGPU via GVT-g: Stark passes a V5_8 vGPU to this VM, so VAAPI decodes
  in Frigate (`hwaccel = "preset-vaapi"`). The Coral remains the detector;
  decode ran on the CPU before the vGPU gate passed on 2026-12-27.
- The detector loads a Frigate+ model (`plusModelId`). `/var/lib/frigate/model_cache`
  holds it and is a persistent volume: a cold cache re-downloads it at first start,
  which needs network and `PLUS_API_KEY` in `frigate-env`, with no fallback to the
  bundled model. Keep it in the backup set.
