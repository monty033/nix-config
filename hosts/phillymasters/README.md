# The Philly Masters pool

One container holds the whole pool, and it moves between two Incus hosts: home, off-season, and a
rented cloud machine, during a game. Nothing here depends on which provider that is. There is only
ever one copy of it, so there is never a second database to fall behind or a second host to point
at by mistake.

## The pieces

Each folder here is a host, named for its hostname (`ssh root@<folder>`), except `common`.

| Piece | What it is | Declared in |
| --- | --- | --- |
| `phillymasters` | NixOS system container: the app, Litestream, Tailscale, mail | `phillymasters/`, which imports `common/pool.nix` |
| `pm-vm-home` | small NixOS VM on the home Proxmox (not an LXC: nesting containers inside an unprivileged LXC is fragile) | `pm-vm-home/`, its hardware configuration checked against VM 136 on stark; imports `modules/incus-host.nix` |
| `pm-vm-cloud` | a Linode (shared CPU, 1 vCPU, 2 GiB, 50 GiB), in bifrost's Linode layout; deleted between games and created again | `pm-vm-cloud/`, installed with `nixos-anywhere` (disko formats sda and sdb); imports `modules/incus-host.nix` |
| Proxmox guest | today's `phillymasters`, until the cutover below; it imports the same `common/pool.nix` | `hosts/nxc/phillymasters`, deleted after the cutover |
| bifrost | public front, unchanged: Caddy forwards to `phillymasters` on the tailnet | `hosts/bifrost` |

`pm-vm-home` is fixed at `192.168.86.136` on the home LAN, the address the first-boot image
left it on: the switch is run against that address, so it is declared rather than leased. Its
stable name comes from the tailnet, which its first switch is also what gives it; no tailnet
address is written down anywhere. The deny-by-default firewall goes on with that same switch.

Both Incus hosts take `incus-lts` from the same nixpkgs and declare the same storage pool,
bridge (`incusbr0`, `10.70.0.1/24`) and profiles (`default`, plus `pool`: nesting and
`/dev/net/tun`). The Incus API listens on port 8443, and each host's firewall allows it only on `tailscale0`.

## What travels inside the container

| Path | Why it must move with the pool |
| --- | --- |
| `/var/lib/philly-masters/` | the database (`pool.sqlite`), its pre-deploy copies, the auth secret |
| `/var/lib/tailscale/` | the node identity: the container stays `phillymasters` at the same tailnet address, so bifrost, `deploy.sh --host`, the nightly backup and the restore drill never change |
| `/etc/sops/age/keys.txt` | decrypts the mail and Backblaze keys |
| `/etc/ssh/ssh_host_*` | the host keys hermes already trusts at that address |
| `/nix/var/nix/profiles/philly-masters*` | the deployed release. A move carries the whole filesystem, store included, so it travels. At the one-time cutover it does not: a fresh image has none of those store paths, so redeploy instead (step 6) |

**Never run two.** Two containers with the same Tailscale state fight over one address, and two
Litestreams write to one Backblaze replica. A move ends with the source deleted, and the copy on
the target is the only one. Backblaze and the nightly copies on hermes are the safety net, not a
stopped duplicate.

## One-time: from the Proxmox guest to Incus at home

1. Build and import the image, on the home host:
   ```
   nix build --out-link pm-rootfs   .#nixosConfigurations.phillymasters-incus.config.system.build.tarball
   nix build --out-link pm-metadata .#nixosConfigurations.phillymasters-incus.config.system.build.metadata
   incus image import pm-metadata/tarball/*.tar.xz pm-rootfs/tarball/*.tar.xz --alias phillymasters-base
   ```
   Both outputs are directories holding one tarball each, with the same file name; the first is
   the metadata, the second the root filesystem.
2. `incus init phillymasters-base phillymasters --profile default --profile pool` (created, not started).
3. Stop the Proxmox guest and disable its start-on-boot. From here it must not run again.
4. Copy the paths in the table above, except the profile, from the guest into the stopped
   container (`incus file push --recursive`), keeping owners and modes.
5. Start it. Check: it has the same tailnet address; `systemctl is-active philly-masters
   litestream`; `/healthz` 200 through bifrost; `PRAGMA integrity_check` ok; row counts match the
   last nightly copy.
6. The container first comes up on the release nix-config pins. Bring it to the current one with
   `scripts/deploy.sh --host root@<tailnet address> --confirm root@<tailnet address>`. Future
   configuration changes use `nixosConfigurations.phillymasters-incus`
   (`nixos-rebuild switch --flake .#phillymasters-incus --target-host root@<tailnet address>`).
7. Once it has run a few days, delete the Proxmox guest.

## Installing the cloud host

The Linode is deleted between games and created again before the next one, so installing it is a
repeated step, not a one-off. `scripts/phillymasters/install-cloud-host.sh` does everything from
the provider's fresh image to a host that answers to `ssh root@pm-vm-cloud` with Incus running:

```
scripts/phillymasters/install-cloud-host.sh \
  --target root@<public-ip> \
  --age-key-from root@<host-with-the-sops-key> \
  --confirm root@<public-ip> \
  [--flake .#pm-vm-cloud] [--preflight-only]
```

It checks the target first and changes nothing (the image is not NixOS, `sda` is a whole-disk
ext4 with no partition table, `sdb` is there for swap, BIOS, enough memory, no `pm-vm-cloud` node
online on the tailnet, the age-key host has its key, the flake builds), then runs
`nixos-anywhere`, copies `/etc/sops/age/keys.txt` from the other host straight across, activates
the generation, brings the tailnet up and verifies disks, Tailscale, Incus, the 8443 firewall rule
and key-only SSH. `--preflight-only` stops after the read-only part.

It does not create or delete the Linode: do that in the provider's panel, from the **Debian 12**
image, with hermes's SSH key on it. It also does not create or move the pool container; that is
the next step in "Moving between hosts" below.

## Moving between hosts

Planned, never automatic: before a game's entries open, and after it ends.

1. Pre-copy while the pool runs: `incus copy phillymasters pm-vm-cloud:phillymasters` on the first
   move, and with `--refresh` afterwards. Incus copies a running container by briefly freezing it,
   so the site stays up. To verify: a refresh from a running instance.
2. Stop the pool: `incus stop phillymasters`. The site is down from here.
3. Final catch-up: the same copy with `--refresh`, or `incus move` of the stopped container (which
   deletes the source itself).
4. Start on the target: `incus start pm-vm-cloud:phillymasters`.
5. Verify as in step 5 above, plus a sign-in email.
6. Delete the source if it is still there: `incus delete phillymasters`.

Moving home is the same with the hosts swapped.

## Rehearsal, before the pool ever moves

With a throwaway container (`moveprobe`) on the same profiles, joined to the tailnet:

- pm-vm-home → pm-vm-cloud → pm-vm-home, timing each step;
- after each move: same tailnet address, same SSH host key, a file written before the move is
  still there;
- `--refresh` from a running container works as step 1 assumes;
- with the pool: once to pm-vm-cloud and back, before the ~26 February dress rehearsal.

## Still to verify

- `incus copy --refresh` from a running instance on this Incus version.
- Tailscale keeps its address when its state directory is moved and the old node is gone (expected:
  the identity is the state).
- A NixOS container's own firewall (`pool.nix` uses iptables `raw` rules) inside an Incus host that
  runs nftables: both are kernel netfilter; to be checked on the first container.
