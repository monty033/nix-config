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
repeated step, not a one-off. Two scripts do it, and the first one can call the second:
`create-cloud-host.sh` rents the machine through the Linode API, and `install-cloud-host.sh`
turns the provider's Debian 12 image into the declared NixOS host.

```
scripts/phillymasters/create-cloud-host.sh --confirm create-pm-vm-cloud \
  [--region us-east] [--type g6-standard-1] [--token-file /run/secrets/linode-api-token] \
  [--preflight-only] \
  --then-install --age-key-from root@<host-with-the-sops-key>
```

`create-cloud-host.sh` checks first and changes nothing: the API token is readable and accepted,
no Linode is labelled `pm-vm-cloud`, no `pm-vm-cloud` record is on the tailnet, hermes has a
public key, and the region (`us-east`, Newark) and type (`g6-standard-1`, 2 GB: 1 vCPU, 2 GiB,
50 GiB) exist — with the price said out loud. Then it creates one instance: that region and type,
the Debian 12 image, hermes's key as root's `authorized_keys`, booted, tagged `philly-masters`,
and **no Cloud Firewall**. The root password it sends is generated from `/dev/urandom` for that
one request and never printed; NixOS replaces it during the install anyway. It then polls until
the instance is `running` and until port 22 answers, and prints the id, the address and the exact
install command. With `--then-install` it runs that command itself. `--preflight-only` stops before
anything is rented.

The token is a Linode Personal Access Token scoped to **Linodes: Read/Write only**, with an
expiry, and it lives in sops on hermes as `linode-api-token`, which sops decrypts to
`/run/secrets/linode-api-token` (root or the hermes account only). The scripts read it from there,
or from `--token-file`, and it never reaches a command line, a log or a file they write. If
anything fails after the machine exists they say so with its id and the delete command, because
it bills by the hour from the moment it is created.

`install-cloud-host.sh` does everything from that fresh image to a host that answers to
`ssh root@pm-vm-cloud` with Incus running:

```
scripts/phillymasters/install-cloud-host.sh \
  --target root@<public-ip> \
  --age-key-from root@<host-with-the-sops-key> \
  --confirm root@<public-ip> \
  [--control pm-vm-home] [--flake .#pm-vm-cloud] [--preflight-only]
```

It checks the target first and changes nothing (the image is not NixOS, `sda` is a whole-disk
ext4 with no partition table, `sdb` is there for swap, BIOS, enough memory, no `pm-vm-cloud`
record on the tailnet at all, the age-key host has its key, the control host answers ssh and has
Incus, the flake builds), then runs `nixos-anywhere`, copies `/etc/sops/age/keys.txt` from the
other host straight across, activates the generation, brings the tailnet up, gives the control
host its Incus remote for this machine, and verifies disks, Tailscale, Incus, the 8443 rule on
the tailnet only, that remote, and key-only SSH. `--preflight-only` stops after the read-only
part.

The read-only part really is read-only: it reaches the target with the host-key check off and no
`known_hosts` file, so it never writes an entry, and a rebuilt Linode at an address hermes
already knows is not mistaken for a machine that is down. From the install phase on, the address's
old key is forgotten first. That removal uses `ssh-keygen -R`, which refuses a `known_hosts` file
containing any malformed line anywhere; when it refuses, the script falls back to reading the file
itself and dropping the lines for that host, so a damaged file still does not leave a stale entry
behind.

The tailnet check is a refusal, not a warning: a tailnet name is handed out once, so while any
record called `pm-vm-cloud` exists the new machine joins as `pm-vm-cloud-1` and the remote
below, which is added by name, points at a name it does not answer to. Retire the old machine
with `retire-cloud-host.sh` (below) before installing, and allow Tailscale time afterwards to drop
an ephemeral record: 18–35 minutes once, 57–79 minutes once, so an hour or more is possible. If you
need the name sooner, remove the machine under **Machines** in the Tailscale admin console.

The trust step is why a reinstall needs this script and not only the provider's panel: a new
machine has a new Incus certificate and a new tailnet address, and the remote `pm-vm-home` already
has under the name `pm-vm-cloud` points at the machine this one replaces, so every move fails
until it is made again. The script takes a one-time token from `incus config trust add` on the
new host, removes the old remote on the control host if there is one, and adds it again as
`https://pm-vm-cloud:8443` — the MagicDNS name, not an address, so a changed tailnet address does
not break it. It falls back to the node's current tailnet address, and says so, only when the name
does not resolve on the control host. `--control` names the host that gets the remote, default
`pm-vm-home`: the same host `move-pool.sh --control` means. The token is never printed and never
written down.

It does not create or delete the Linode — `create-cloud-host.sh` and `delete-cloud-host.sh` do —
and it does not create or move the pool container; that is the next step in "Moving between
hosts" below. A machine that already runs NixOS is refused, so a run that stops part-way is
finished by hand or started again from a fresh image.

**Fallback, by hand.** If the API is unavailable or the token is not to hand, create the Linode
in the Linode Cloud Manager instead: a Linode 2 GB (`g6-standard-1`) in Newark (`us-east`), from
the **Debian 12** image, with hermes's SSH key added, and no Cloud Firewall. Then run
`install-cloud-host.sh` above with `--target root@<public-ip>` and the address from the panel.
Everything from there is the same; only the `create-cloud-host.sh` preflight is skipped, so check
that no `pm-vm-cloud` record is on the tailnet before starting.

## Moving between hosts

Planned, never automatic: before a game's entries open, and after it ends.
`scripts/phillymasters/move-pool.sh` does the move; run it from a machine that can ssh to both Incus
hosts and to the container's tailnet address (hermes is that machine), on a clean checkout of this
repo.

```
# home -> cloud, for the game
scripts/phillymasters/move-pool.sh --to cloud --confirm pm-vm-home-to-pm-vm-cloud \
  --health-url https://phillymasters.win/healthz

# cloud -> home, after the game
scripts/phillymasters/move-pool.sh --to home --confirm pm-vm-cloud-to-pm-vm-home
```

`--confirm` must name the move exactly as `<source>-to-<target>`; a wrong or missing word stops it
before a byte is copied. `--container` defaults to `phillymasters` and exists for a rehearsal
container on the same profile, such as the retired `moveprobe`. `--precopy-only` copies and
refreshes, then stops, leaving the site up on the source.
`--health-url` is optional; when given, it is polled for HTTP 200 for two minutes after the target
starts. It is safe to re-run: a stopped copy from an earlier pre-copy is refreshed, not copied again.

What it does, in this order:

1. **Preflight, read-only.** The control host, its remote, both Incus servers, the container on the
   source (present and RUNNING), the target (no copy, or a STOPPED one from an earlier pre-copy; a
   RUNNING copy is refused, because two would run), and free space on the target (the container's
   size plus 1 GiB). It records the tailnet IPv4 and the SSH host key hermes expects, to check
   against after the move.
2. **Pre-copy while the pool runs.** `incus copy --stateless`, then
   `incus copy --refresh --stateless`. `--stateless` is required: a plain copy of a running
   container asks CRIU to dump its state and fails with "Can't dump nested uts namespace". It is a
   stateless filesystem copy, not a freeze — the site keeps serving, and the copy is a snapshot that
   will be stale by the time it lands, which is why step 3 refreshes it again.
3. **Cut over.** `incus stop` the source (downtime starts), `incus copy --refresh --stateless`
   catches the copy up, `incus start` the target. The source is not deleted here: it stays stopped as
   the fallback until the target has been verified.
4. **Verify.** Target RUNNING and source STOPPED; the same tailnet IPv4 and SSH host key as recorded;
   SSH from hermes answers (polled every two seconds for up to five minutes; downtime ends at the
   first answer); the container's own `systemctl is-system-running` is `running` (a `degraded` state
   fails, with the failed units printed); and `--health-url`, if given, returns 200.
5. **Roll back on any verification failure.** Stop the target, start the source, wait for SSH at the
   same address, and exit non-zero. The target copy is left STOPPED for inspection.
6. **Delete the source** only after verification passes, then print the per-step times and the
   downtime.

All Incus commands run on `pm-vm-home`, the control host: trust is configured one way — home has a
remote for `pm-vm-cloud`, the cloud has none for home — so both directions run from home, addressing
home as `local:` and the cloud as `pm-vm-cloud:`. That remote is made by `install-cloud-host.sh`'s
trust phase and is made again on every reinstall, because the new machine has a new certificate and
a new address. Unix commands reach the two hosts as `root@<host>`; root's login shell there is fish,
so the script feeds a bash script over stdin rather than depending on the login shell.

Measured on a rehearsal with the 1.8 GB `moveprobe`, both directions, Incus 7.0.2: first copy
24–75 s, refresh while running 9–22 s, stop 2.3–2.8 s, final refresh 5–12 s, start under 1 s, and
downtime (stop to SSH answering on the target) 20–36 s. A run that reuses an existing pre-copy
skips the first copy, so only one refresh runs before the stop. The individual runs are in the
`moveprobe` tests below.

The container's identity travels inside it (tailnet state, SSH host keys, files), so the address and
the key are the same after the move and nothing outside the container needs changing. Backblaze and
the nightly copies on hermes remain the safety net, not a stopped duplicate.

## Retiring the cloud host

The cloud host is deleted after a game, not left stopped, so the end of a game week is three
steps, in this order:

1. move the pool home — `move-pool.sh --to home --confirm pm-vm-cloud-to-pm-vm-home`;
2. retire the machine — `retire-cloud-host.sh --target root@pm-vm-cloud --confirm pm-vm-cloud`;
3. delete the Linode — `delete-cloud-host.sh --confirm delete-pm-vm-cloud`.

Step 2 removes `pm-vm-home`'s Incus remote for `pm-vm-cloud`, which points at an address that is
about to disappear and which the pool's commands would hang on. It refuses while any Incus
instance is on the machine — the pool, or anything else, has to be moved off first — and then says
the Linode can be deleted:

```
scripts/phillymasters/retire-cloud-host.sh \
  --target root@pm-vm-cloud --confirm pm-vm-cloud [--control pm-vm-home] [--preflight-only]
```

Step 3 deletes the machine through the Linode API, using the same token and token discipline as
`create-cloud-host.sh`:

```
scripts/phillymasters/delete-cloud-host.sh \
  --confirm delete-pm-vm-cloud [--token-file /run/secrets/linode-api-token] \
  [--control pm-vm-home] [--preflight-only]
```

It finds the one Linode labelled `pm-vm-cloud` and refuses if there are none or more than one,
because picking one is a guess. It refuses unless the machine has been retired: if it answers ssh,
`incus list` there must be empty (an instance left on it would be deleted with the machine), and
`pm-vm-home` must have no Incus remote named `pm-vm-cloud`. If the machine cannot be reached at
all, that is a warning and not a refusal — a broken machine is often the reason to delete it — but
it then cannot be shown to be empty, and the warning says so. It then deletes the instance and
polls the API until a GET answers 404, which is the only answer that means it is gone and no
longer billing.

Finally it forgets what hermes keeps for that machine: the `known_hosts` entries for its address
and for `pm-vm-cloud`, including the MagicDNS FQDN, so the next machine's key is not refused as a
changed one. It also reports whether the tailnet still lists the record.

There is no logout step, and it is not an omission. `pm-vm-cloud` is an ephemeral tailnet node, so
Tailscale removes its record by itself once the machine is gone, at 18–35 minutes once and 57–79
minutes once, so it can take an hour or more. Until it does, the name is still taken: a tailnet
name is handed out once, so a record called `pm-vm-cloud` makes the next install join as
`pm-vm-cloud-1`, and `install-cloud-host.sh` refuses to install at all (its remote is added by
name). That refusal is the guard, not this script: a reinstall inside the window waits for the
record to go, or removes it in the Tailscale admin console (Machines), which is the dependable way
if you need the name sooner. The record lives on the tailnet, not on the Linode, so the Linode can
be deleted straight after step 2.

On a real node, 2026-12-06, for the first time: the trimmed script, no logout and no wait for the
tailnet, ran against the cloud Linode (112819012). The preflight passed, it removed the
`pm-vm-cloud` remote on `pm-vm-home` in 256 ms and finished in 1830 ms with exit 0, saying the
Linode could be deleted. The log has no logout in it, as intended, and afterwards `pm-vm-home`'s
remotes were `images` and `local` only. `delete-cloud-host.sh` then deleted the machine, and the
first poll of the API answered 404.

`--preflight-only` runs the read-only checks and changes nothing. Each script exits 0 when it did
what it was asked, 1 when something failed, and 2 on a usage error.

**Fallback, by hand.** If the API is unavailable, delete the Linode in the Linode Cloud Manager,
then remove `pm-vm-cloud` from hermes's `known_hosts` yourself (`ssh-keygen -R <address>`,
`ssh-keygen -R pm-vm-cloud`). Steps 1 and 2 are unchanged: `retire-cloud-host.sh` needs no API
token, so it runs either way.

## The `moveprobe` tests

`moveprobe` was a throwaway NixOS system container that stood in for the pool while the move was
worked out. It was never the pool: no app, no Litestream, nothing writing to Backblaze. Every
rehearsal timed above ran on it, and it was deleted on 2026-12-06. This is the record of what it
proved; the sections above are corrected where the record disagreed.

### What it was

Built outside this repo, from the pool container's parts minus the pool:

- `hosts/common` and NixOS's LXC-container profile (`virtualisation/lxc-container.nix`), the same
  pair `hosts/phillymasters/phillymasters` imports;
- `extra-services.tailscale` with `lxc = true` and the normal auth key, so it joined the tailnet
  as an ordinary node;
- hostname `moveprobe`, written by NixOS itself, so a copy under another Incus name still
  answered to `moveprobe`;
- auto-upgrade off, for the same reason the pool turns it off;
- one iptables `raw`-table PREROUTING rule copied from `common/pool.nix`'s front-door pattern:
  drop tailnet traffic to tcp/3999 except from one address. A port of its own, so nothing else
  depended on the result.

It did not import `common/pool.nix`, so nothing in it could touch the database or Backblaze.

### Rebuilding it

1. Write a configuration outside the repo that imports `hosts/common` and the LXC-container
   profile, sets `networking.hostName = "moveprobe"`, `extra-services.tailscale.lxc = true` and
   `extra-services.auto-upgrade.enable = lib.mkForce false`, and adds the tcp/3999 `raw` rule.
2. Build the image and import it, as in step 1 of the cutover above:
   ```
   nix build --out-link mp-metadata .#nixosConfigurations.moveprobe.config.system.build.metadata
   nix build --out-link mp-rootfs   .#nixosConfigurations.moveprobe.config.system.build.tarball
   incus image import mp-metadata/tarball/*.tar.xz mp-rootfs/tarball/*.tar.xz --alias moveprobe-base
   ```
   Metadata plus root tarball came to about 311 MB.
3. `incus init moveprobe-base moveprobe --profile default --profile pool`.
4. Push `/etc/sops/age/keys.txt` in before the first start (`incus file push`), as the cutover
   does, so it comes up on the tailnet with the normal auth key.
5. Start it and check it is `moveprobe` on the tailnet at the address you expect.

### Deleting it

**Its record is not ephemeral, so deleting the container is not enough.** It joined the tailnet
with the normal auth key, so the name stays taken after the machine is gone. Delete it in this
order:

1. Log it out of Tailscale with `incus exec moveprobe -- tailscale logout`. Run that from the
   Incus host, not over SSH into the container: the logout tears down the interface it would be
   answered on, which is the hang `retire-cloud-host.sh` hit and dropped for exactly this reason.
   This expires the node's key. It does not remove the machine record: the delete on 2026-12-06
   left the node on the tailnet, with its name still taken, after the container was gone.
2. Shred the age key: `incus exec moveprobe -- shred -u /etc/sops/age/keys.txt`, so no copy of it
   leaves with the storage.
3. `incus delete moveprobe`.
4. Remove the machine under **Machines** in the Tailscale admin console. This is a required step,
   not a check: without it the record outlives the container and holds the name, so the next
   install joins as `moveprobe-1` (see "Retiring the cloud host" above).

### Same host, `pm-vm-home`

`incus copy` to a second name and back, with the container running throughout. The copy kept the
tailnet address, the SSH host key (hermes connected with strict checking both times) and the
lines in a marker file — including lines written after the first copy, which is what step 2 of a
move depends on: `--refresh` of a running container works.

The `pool.nix`-style `raw` rule works inside an Incus container on an nftables host. The
protected port is dropped silently (a timeout, not a refusal), an unprotected one is refused at
once, and both still held after two moves.

| Step | Time |
| --- | --- |
| first copy | 35.4 s |
| refresh while running | 9.7 s |
| stop | 2.3 s |
| final refresh after stop | 6.9 s |
| delete | 3.4 s |
| start | 0.2 s |

Downtime was about 23 s, from the stop until Tailscale was up on the target.

### Across hosts, home → cloud → home, by hand

A plain `incus copy` of a running container fails: Incus tries a stateful CRIU copy, which fails on
the nested UTS namespace. `--stateless` works, and the consistent copy is the final refresh after
the stop — the same reason `move-pool.sh` passes `--stateless` everywhere.

Trust is needed in one direction only: `pm-vm-home` has a remote for `pm-vm-cloud`, and the cloud
has none for home, so both directions run from home.

| Step | home → cloud | cloud → home |
| --- | --- | --- |
| first copy | 64.3 s | 29.5 s |
| refresh while running | 19.3 s | 10.9 s |
| stop | 2.3 s | 2.8 s |
| final refresh after stop | 11.7 s | 6.0 s |
| delete | 4.0 s | 6.6 s |
| start | 0.6 s | 0.3 s |
| downtime (stop → SSH) | 36.2 s | 33.3 s |

Every check passed in both directions: the same tailnet address, the same host key, the marker
lines, the `raw` rule, and exactly one copy running.

### `move-pool.sh`

- Refusals: wrong confirm word, missing container, wrong source host — all stopped before a byte
  was copied.
- `--precopy-only` with the site still up.
- Full round trips, twice: downtimes 27.1 s and 20.6 s, then 26.6 s and 20.7 s.
- Forced rollback (`MOVE_POOL_FORCE_VERIFY_FAIL=1`): the source came back and answered SSH, and
  the target was left STOPPED for inspection.
- `--health-url` not exercised here, because `moveprobe` served no HTTP.

### End to end on a fresh Linode

`install-cloud-host.sh` from #649 on a 2 GB Linode in Newark: 4 min 09 s in total — `nixos-anywhere`
143 s, SSH after the reboot 82 s, age key 1 s, activation and tailnet 11 s, trust 2 s, verify 11/11
PASS. Then a move-pool round trip:

| Step | home → cloud | cloud → home |
| --- | --- | --- |
| first copy | 74.7 s | 24.5 s |
| refresh while running | 14.7 s | 9.4 s |
| final refresh after stop | 10.2 s | 5.2 s |
| downtime (stop → SSH) | 24.2 s | 19.6 s |

About 11–12 s of each downtime is the container booting until SSH answers.

### What the tests changed

Each of these is now the behaviour described under "Installing the cloud host" and "Retiring the
cloud host":

- an ephemeral Tailscale record lingers after its machine is deleted (18–35 minutes once, 57–79
  minutes once, so an hour or more is possible), so the install preflight refuses while any
  `pm-vm-cloud` record exists, instead of joining as `pm-vm-cloud-1`;
- the preflight ignores a stale host key for a rebuilt Linode at a known address, rather than
  treating the machine as down;
- logging out over a tailnet SSH session hangs, because the logout cuts its own connection, so
  the retire script does not log out at all and lets the ephemeral record expire;
- `incus exec` in a piped `ssh … bash -s` script eats the script's stdin, so the scripts pass
  `--disable-stdin`.

## Still to verify

- A move of the real pool container, with the app and Litestream running. Everything above used
  `moveprobe`; the pool adds the database being written during the pre-copy and Litestream
  catching up afterwards.
- `--health-url` through bifrost, against a copy that serves HTTP.
