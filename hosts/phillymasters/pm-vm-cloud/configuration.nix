{ ... }:

# The cloud Incus host: a Linode that runs the Philly Masters container during a game
# (hosts/phillymasters/README.md). Like pm-vm-home, it exists only to run Incus; the pool
# and everything about it are in hosts/phillymasters/phillymasters.
{
  imports = [
    ./hardware-configuration.nix
    ./disk-config.nix
  ];

  # The folder name is the hostname, as AGENT.md requires; the shared auto-upgrade looks
  # this configuration up by that name.
  networking.hostName = "pm-vm-cloud";

  system.stateVersion = "26.05";

  # The address is Linode's, handed out by its DHCP: the node always receives the public
  # address it was created with, and a node deleted after a game and created again before
  # the next one gets a new one. Writing it down would break that second build. Nothing
  # depends on it: hermes, bifrost and the other Incus host reach this one by its tailnet
  # name, which extra-services.tailscale below gives it.
  networking.useDHCP = false;
  networking.interfaces.eth0.useDHCP = true;
  # Nameservers come from extra-services.tailscale: MagicDNS first, then 1.1.1.1.

  # Deny by default, on a machine that sits on the public internet. The openings are SSH (22,
  # opened by services.openssh) for the first reach before the tailnet is up, the Incus API
  # (8443) on tailscale0 only, Tailscale's own UDP port, and the container bridge, which
  # modules/incus-host.nix trusts so containers can reach their gateway. Once the tailnet is
  # proven, SSH can be narrowed to tailscale0 as well.
  networking.firewall.enable = true;

  # Keys only. Root has a password (hosts/common) for the console; it must never be usable
  # over SSH on a public address.
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  extra-services.tailscale.enable = true;
  extra-services.incus-host.enable = true;
}
