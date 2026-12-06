# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{ config, lib, pkgs, ... }:

{
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
    ];

  environment.systemPackages = with pkgs; [
    inetutils
    mtr
    rsync
    sysstat
  ];

  networking.hostName = "bifrost";

  users.users.patrick = {
    isNormalUser = true;
    home = "/home/patrick";
    description = "Parick";
    extraGroups = [ "wheel" "networkmanager" ];
  };

  extra-services.auto-upgrade = {
    enable = true;
    buildHost = "root@nix-fury";
  };

  extra-services.tailscale = {
    enable = true;
    extraFlags = ["--relay-server-port=40000"];
    # userspace-networking = true;
  };

  extra-services.host-checkin = {
    enable = true;
    isCentralHost = true;
    checkInInterval = "hourly";
  };

  services.openssh = {
    enable = true;
   #  permitRootLogin = "yes";
  };

  sops.secrets.cloudflare-api-token = {
    owner = "caddy";
    mode = "0400";
  };

  # The Philly Masters Pool, rollback copy. The application serves from the
  # phillymasters guest. This copy stays declared but disabled, and its database
  # is whatever it held when it stopped. To roll back: stop the guest, copy its
  # database over this one, enable this, and point the vhost upstream back to
  # http://127.0.0.1:3440.
  extra-services.philly-masters = {
    enable = false;
    bindAddress = "127.0.0.1";
    port = 3440;
    publicOrigin = "https://phillymasters.montycasa.com";
    # Patrick's own address, and a placeholder until Andrew's is known. The
    # placeholder cannot receive mail and is not a working administrator; it is
    # only here because the application refuses to start without exactly two.
    adminEmails = [ "patrick@montycasa.com" "andrew-placeholder@example.com" ];
  };

  extra-services.caddy-proxy = {
    enable = true;
    cloudflareTokenFile = config.sops.secrets.cloudflare-api-token.path;

    services = {

      "drive.montycasa.com" = {
        protocol = "http";
        upstream = "http://nextcloud:80";
      };

      "hass.montycasa.com" = {
        protocol = "http";
        upstream = "http://homeassistant:8123";
      };

      "photos.montycasa.com" = {
        protocol = "http";
        upstream = "http://immich:2283";
      };

      "audiobooks.montycasa.com" = {
        protocol = "http";
        upstream = "http://audiobookshelf:13378";
      };

      "keep.montycasa.com" = {
        protocol = "http";
        upstream = "http://karakeep:3000";
      };

      "mealie.montycasa.com" = {
        protocol = "http";
        upstream = "http://mealie:9000";
      };

      "auth.montycasa.com" = {
        protocol = "http";
        upstream = "http://pocket-id:1411";
      };

      "theoffice.montycasa.com" = {
        protocol = "http";
        upstream = "http://nextcloud:80";
      };

      # The Logseq sync server. Public because the device that needs it is a
      # managed laptop that cannot install the tailnet client. Caddy adds no
      # authentication here: the service verifies the client's Logseq token
      # against Logseq's identity provider, and membership guards existing graphs.
      #
      # What membership does not guard is this host's disk. Upstream checks tokens
      # against Logseq's public sign-up pool, so any account counts as
      # authenticated, and any authenticated account may create a graph (only graph
      # deletion requires the admin token). A stranger could then fill this LXC
      # with their own graph. Creation is refused here instead, which means the
      # graph has to be created first by a tailnet device addressing
      # http://logseq:8787 directly; the public name always passes through this
      # proxy, even on the tailnet. The API description and the admin routes stay
      # hidden. /api/v1 has to remain reachable: the desktop client authenticates
      # and moves graph data through it, so refusing it does not harden the edge,
      # it just leaves every remote client staring at a blank graph. Everything
      # under /api/v1 is graph-scoped: the service answers 404 for /api/v1/admin,
      # /api/v1/openapi.json, /api/v1/users and the root e2ee routes, and the only
      # route that creates anything is POST /graphs. The creation matcher names
      # both spellings so a future /api/v1 twin cannot slip past it.
      "logseq.montycasa.com" = {
        protocol = "http";
        upstream = "http://logseq:8787";
        extraRoutes = ''
          @createGraph {
            method POST
            path /graphs /api/v1/graphs
          }
          respond @createGraph 403
          # Everything under /api/v1 is the client's surface and stays reachable.
          # Any other /api path stays refused: that is where the semantic API and
          # access-token routes would appear, and nothing answers there today
          # (probed: /api, /api/graphs, /api/sync, /api/user, /api/v1x all 404), so
          # this is a boundary against a future upstream addition, not a live route.
          @apiOther {
            path /api/*
            not path /api/v1 /api/v1/*
          }
          respond @apiOther 404
          respond /openapi.json 404
          respond /admin/* 404

          # Key-exchange bodies are a few KB. POST /e2ee/user-keys is the one
          # write any account can make (one row per account); this cap bounds it,
          # and the service reads a JSON body whole into a container capped at
          # 512 MiB. Sync batches keep the generous limit below; Caddy applies
          # the smaller limit where both match.
          @smallJson path /e2ee /e2ee/* /api/v1/e2ee /api/v1/e2ee/*
          request_body @smallJson {
            max_size 64KB
          }
          request_body {
            max_size 1GB
          }
        '';
      };

      "office.montycasa.com" = {
        protocol = "http";
        upstream = "http://nextcloud:8100";
      };

      "endurain.montycasa.com" = {
        protocol = "http";
        upstream = "http://endurain:8080";
      };

      "fit.montycasa.com" = {
        protocol = "http";
        upstream = "http://endurain:8080";
      };

      "jellyfin.montycasa.com" = {
        protocol = "http";
        upstream = "http://jellyfin:8096";
      };

      "watchit.montycasa.com" = {
        protocol = "http";
        upstream = "http://jellyfin:8096";
      };

      "notify.montycasa.com" = {
        protocol = "http";
        upstream = "http://nix-fury:8080";
      };

      "mollysocket.montycasa.com" = {
        protocol = "http";
        upstream = "http://nix-fury:8020";
      };

      # Push endpoint for the Hermes phone client. Every message is sealed and
      # signed by the client that sends it and stored as an opaque body, so no
      # auth sits in front of this vhost: a login page here would fail both ends
      # with a 401 that only shows up as "no notifications".
      "ntfy.montycasa.com" = {
        protocol = "http";
        upstream = "http://nix-fury:2586";
      };

      "ln.montybitcoin.com" = {
        protocol = "http";
        upstream = "http://bitcoin:8080";
      };

      # The Philly Masters Pool. The application runs on its own LAN guest; this
      # vhost is the only route in from the internet. The guest accepts port 3440
      # only on tailscale0 and only from this host's tailnet IPv4 address, and it
      # drops 3440 over IPv6 and on its LAN interface. So apart from processes on
      # the guest itself, only Caddy, or another process on this host, can reach
      # the port and set the X-Forwarded-For header the application keys rate
      # limits on. The page is public; /admin and /me sit behind its login.
      "phillymasters.montycasa.com" = {
        protocol = "http";
        upstream = "http://phillymasters:3440";
      };

      # Alias for the site above. The application accepts form posts and builds
      # sign-in links only for its single public origin, and its cookies are
      # host-only, so it cannot serve two names at once. Until the owner picks
      # the canonical name, this redirects with 302 so the choice stays
      # reversible, rather than teaching browsers a permanent move that would
      # have to be unlearned. To make .win canonical instead: set publicOrigin
      # at the top of this file to https://phillymasters.win, drop the redirect
      # from the phillymasters.win block so it serves the application, point
      # www.phillymasters.win at https://phillymasters.win{uri}, and make the
      # phillymasters.montycasa.com block redirect to
      # https://phillymasters.win{uri}. The upstreams below are never reached
      # while a redirect is in place; the renderer requires the field.
      "phillymasters.win" = {
        protocol = "http";
        upstream = "http://phillymasters:3440";
        extraRoutes = ''
          redir https://phillymasters.montycasa.com{uri} 302
        '';
      };
      "www.phillymasters.win" = {
        protocol = "http";
        upstream = "http://phillymasters:3440";
        extraRoutes = ''
          redir https://phillymasters.montycasa.com{uri} 302
        '';
      };
    };

    layer4SniServices = {
      # Uncomment to add layer4 SNI services
      # "example.com" = {
      #   protocol = "tcp";
      #   upstream = "host:port";
      # };
    };
  };

  # ICS calendar server — static file serving
  # Bypasses caddy-proxy module (which only supports reverse_proxy) by
  # configuring the virtualHost directly. The CF token is already in the
  # caddy environment via extra-services.caddy-proxy.cloudflareTokenFile.
  services.caddy.virtualHosts."ical.montycasa.com".extraConfig = ''
    tls {
      dns cloudflare {env.CLOUDFLARE_API_TOKEN}
    }
    root * /var/www/ical
    file_server
    header Content-Type "text/calendar; charset=utf-8"
  '';

  # Web root for ICS calendar files — owned by patrick so deploy script can rsync without sudo
  systemd.tmpfiles.rules = [
    "d /var/www/ical 0755 patrick users -"
    "d /var/www/ical/sports 0755 patrick users -"
  ];

  networking.useDHCP = false;
  networking.interfaces.eth0.useDHCP = true;
  networking.firewall.allowedUDPPorts = [ 40000 ];

  # Use the GRUB 2 boot loader.
  boot.loader.grub.enable = true;
  # boot.loader.grub.efiSupport = true;
  # boot.loader.grub.efiInstallAsRemovable = true;
  # boot.loader.efi.efiSysMountPoint = "/boot/efi";
  # Define on which hard drive you want to install Grub.
  # boot.loader.grub.device = "/dev/sda"; # or "nodev" for efi only

  # networking.hostName = "nixos"; # Define your hostname.
  # Pick only one of the below networking options.
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.
  # networking.networkmanager.enable = true;  # Easiest to use and most distros use this by default.

  # Set your time zone.
  # time.timeZone = "Europe/Amsterdam";

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Select internationalisation properties.
  # i18n.defaultLocale = "en_US.UTF-8";
  # console = {
  #   font = "Lat2-Terminus16";
  #   keyMap = "us";
  #   useXkbConfig = true; # use xkb.options in tty.
  # };

  # Enable the X11 windowing system.
  # services.xserver.enable = true;




  # Configure keymap in X11
  # services.xserver.xkb.layout = "us";
  # services.xserver.xkb.options = "eurosign:e,caps:escape";

  # Enable CUPS to print documents.
  # services.printing.enable = true;

  # Enable sound.
  # services.pulseaudio.enable = true;
  # OR
  # services.pipewire = {
  #   enable = true;
  #   pulse.enable = true;
  # };

  # Enable touchpad support (enabled default in most desktopManager).
  # services.libinput.enable = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  # users.users.alice = {
  #   isNormalUser = true;
  #   extraGroups = [ "wheel" ]; # Enable ‘sudo’ for the user.
  #   packages = with pkgs; [
  #     tree
  #   ];
  # };

  # programs.firefox.enable = true;

  # List packages installed in system profile.
  # You can use https://search.nixos.org/ to find more packages (and options).
  # environment.systemPackages = with pkgs; [
  #   vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
  #   wget
  # ];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # Copy the NixOS configuration file and link it from the resulting system
  # (/run/current-system/configuration.nix). This is useful in case you
  # accidentally delete configuration.nix.
  # system.copySystemConfiguration = true;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "25.05"; # Did you read the comment?

}

