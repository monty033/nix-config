# Frigate VM on Stark (Proxmox VM 142)

NixOS guest for VM 142, which will run the Frigate service that today runs
in LXC 116 on Starlord. The Coral TPU (M.2 A+E) is passed through from Stark
once it is installed; the service file is shared with the LXC so the two
hosts cannot drift apart.

- Installed with nixos-anywhere (disko formats the virtio disk).
- Address: 192.168.86.142 on the home LAN, NIC slotted as ens18 (q35).
- No iGPU in the VM: OpenVINO/QSV acceleration is not available here. The
  Coral replaces the detector; video decode runs on the CPU until proved
  otherwise (see the decoder gate in the plan).
