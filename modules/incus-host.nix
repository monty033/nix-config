{ config, lib, pkgs, ... }:

# A NixOS machine that hosts Incus system containers, declared the same way on every host that
# runs one, so a container moved between them lands on the same storage, network and profiles.
# Today that is the Philly Masters pool, moved between a home VM and a game-week cloud host
# (hosts/phillymasters/README.md).
#
# What is declarative here: Incus itself, its storage pool, its bridge and its profiles. What is
# not: which containers exist, which is Incus's own state, as it is on Proxmox. A container's
# contents are declarative through its own NixOS configuration.

let
  cfg = config.extra-services.incus-host;
in
{
  options.extra-services.incus-host = {
    enable = lib.mkEnableOption "Incus, for hosting system containers that can move between hosts";

    apiPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = ''
        The port the Incus API listens on for another Incus host: moving a container is one Incus
        host talking to the other, and the tailnet is the only network both are on. It listens on
        every interface, because an address that does not exist yet at boot (the tailnet's, before
        Tailscale is up) would make Incus fail to start and take the containers with it; the
        firewall below is what makes the tailnet the only way in. Access still needs a client
        certificate, so a container that can reach the port can do nothing with it.
      '';
    };

    storageDriver = lib.mkOption {
      type = lib.types.enum [ "dir" "btrfs" "zfs" ];
      default = "dir";
      description = ''
        The storage pool's driver. "dir" needs nothing from the host's disks and is enough for a
        container of a few gigabytes; a move copies its files either way.
      '';
    };

    bridgeAddress = lib.mkOption {
      type = lib.types.str;
      default = "10.70.0.1/24";
      description = ''
        The containers' private network, NATed out through the host. The same on every host,
        so a container's view of its own network does not change when it moves. It must not
        overlap a network the host is on.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The NixOS Incus module refuses iptables.
    networking.nftables.enable = true;

    # Containers reach the internet (Backblaze, ESPN, the mail API) and their tailnet through
    # the bridge; the host firewall does not stand between them and their own gateway. This is
    # the setup the nixpkgs Incus tests use.
    networking.firewall.trustedInterfaces = [ "incusbr0" ];

    # The Incus API, for a move, only from the tailnet. Nothing on the LAN or the container
    # bridge is allowed to open it (the bridge is trusted above, so a container could connect,
    # but without a client certificate it is refused).
    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ cfg.apiPort ];

    virtualisation.incus = {
      enable = true;
      # The long-term release: both hosts take it from the same nixpkgs, so a container leaves
      # and arrives on the same Incus version.
      package = pkgs.incus-lts;

      preseed = {
        config = {
          "core.https_address" = ":${toString cfg.apiPort}";
        };

        networks = [
          {
            name = "incusbr0";
            type = "bridge";
            config = {
              "ipv4.address" = cfg.bridgeAddress;
              "ipv4.nat" = "true";
              "ipv6.address" = "none";
            };
          }
        ];

        storage_pools = [
          {
            name = "default";
            driver = cfg.storageDriver;
          }
        ];

        profiles = [
          {
            name = "default";
            devices = {
              eth0 = {
                name = "eth0";
                network = "incusbr0";
                type = "nic";
              };
              root = {
                path = "/";
                pool = "default";
                type = "disk";
              };
            };
          }
          {
            # What a NixOS container running Tailscale needs on top of the default: nesting
            # for systemd's own sandboxing, and the TUN device Tailscale opens. The Proxmox
            # equivalent is the two lxc.* lines in modules/tailscale.nix's header.
            name = "pool";
            config = {
              "security.nesting" = "true";
            };
            devices = {
              tun = {
                type = "unix-char";
                path = "/dev/net/tun";
              };
            };
          }
        ];
      };
    };
  };
}
