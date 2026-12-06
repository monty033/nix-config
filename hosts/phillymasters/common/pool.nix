{ config, lib, pkgs, ... }:

{
  # Everything about the pool, and nothing about the machine it runs on. The same file is the
  # inside of the Proxmox guest (hosts/nxc/phillymasters) and of the Incus container
  # (hosts/phillymasters/phillymasters), so moving the pool between platforms cannot change what runs.

  # The Philly Masters pool: one application, its database and its outbox, and
  # nothing else on the machine. It has run on its own guest since the cutover, so
  # that a deploy, a snapshot and a restore can be done to the pool alone. The
  # module it enables is the same one the VPS runs in March (DECISIONS.md D2, D6)
  # and stays free of this network's names and addresses; only the host files
  # around it, which are about this network, pin one.

  environment.systemPackages = with pkgs; [
    curl
    sqlite
  ];

  system.stateVersion = "26.05";

  extra-services.tailscale = {
    enable = true;
    lxc = true;
  };
  extra-services.host-checkin.enable = true;

  services.openssh.enable = true;

  # The mail key lives in one sops entry: either the bare ZeptoMail send token or
  # a `ZEPTOMAIL_API_KEY=...` line, whichever shape was pasted. The launcher
  # reads it as data and exports it, so the key never appears in a unit file or in
  # the Nix store. Everything that is not a secret — provider, sender, endpoint —
  # is configuration below, where it can be read and reviewed.
  sops.secrets."philly-masters-env" = {
    owner = "philly-masters";
    mode = "0400";
  };

  # The bucket key is a different secret and reaches a different process. Only
  # Litestream reads it; the application's unit still gets nothing but its own
  # mail key, so a bug in the app cannot reach the backups and a backup restore
  # cannot reach the mail sender. Two fields, exactly what the litestream
  # config below expands.
  sops.secrets."philly-masters-litestream-env" = {
    owner = "philly-masters";
    mode = "0400";
  };

  # Continuous replication of the one file that matters. Litestream reads the
  # database beside the running app and ships committed pages to Backblaze, so a
  # lost host loses at most the last sync rather than the season.
  #
  # The bucket and its location are configuration, not secrets, and are written
  # here where they can be read. The account key is not: the config holds only
  # placeholders, expanded by Litestream from the environment file above.
  #
  # The upstream module runs this as its own `litestream` user. That user cannot
  # read a database in a 0750 directory owned by the app, and widening the
  # directory to compensate would expose the file to everything on the host. The
  # unit therefore runs as the application user: same privilege, no widening.
  services.litestream = {
    enable = true;
    environmentFile = config.sops.secrets."philly-masters-litestream-env".path;
    settings = {
      dbs = [
        {
          path = "/var/lib/philly-masters/pool.sqlite";
          replicas = [
            {
              type = "s3";
              bucket = "philly-masters-litestream";
              path = "philly-masters";
              endpoint = "s3.us-east-005.backblazeb2.com";
              region = "us-east-005";
              access-key-id = "\${LITESTREAM_ACCESS_KEY_ID}";
              secret-access-key = "\${LITESTREAM_SECRET_ACCESS_KEY}";
            }
          ];
        }
      ];
    };
  };

  systemd.services.litestream = {
    serviceConfig = {
      User = lib.mkForce "philly-masters";
      Group = lib.mkForce "philly-masters";
      StateDirectory = "philly-masters";
      StateDirectoryMode = "0750";
    };
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    after = [ "network-online.target" "sops-install-secrets.service" ];
  };

  # A rebuilt host, or a container created from scratch, starts with no database.
  # This pulls the newest copy down before either the app or replication starts,
  # and does nothing at all when a database is already there — which is also why
  # it is safe on every boot, not just the first.
  #
  # Both exits are tolerated as "nothing to do": a database that exists
  # (`-if-db-not-exists`) and a bucket that has never been written to
  # (`-if-replica-exists`). Anything else stops the boot loudly rather than
  # letting the app create an empty season beside a good replica.
  systemd.services.litestream-restore = {
    description = "Restore the Philly Masters database from the replica when absent";
    wantedBy = [ "litestream.service" "philly-masters.service" ];
    before = [ "litestream.service" "philly-masters.service" ];
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    after = [ "network-online.target" "sops-install-secrets.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "philly-masters";
      Group = "philly-masters";
      StateDirectory = "philly-masters";
      StateDirectoryMode = "0750";
      EnvironmentFile = config.sops.secrets."philly-masters-litestream-env".path;
      ExecStart = "${pkgs.litestream}/bin/litestream restore -if-db-not-exists -if-replica-exists -integrity-check quick -config /etc/litestream.yml /var/lib/philly-masters/pool.sqlite";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
    };
  };

  # The application comes up last: after sops has written both keys, and after a
  # restore has had its chance. Ordered rather than merely declared, because the
  # app creates an empty database on first start, and an empty database is
  # indistinguishable from a fresh season once it exists.
  systemd.services.philly-masters = {
    after = [ "litestream-restore.service" "sops-install-secrets.service" ];
    wants = [ "litestream-restore.service" "sops-install-secrets.service" ];
  };

  # The reverse proxy on bifrost will reach this port over the tailnet once the
  # vhost is switched, and it is the only thing that may. The server binds every
  # interface inside the guest; the rule below is what makes the proxy the single
  # entrance.
  #
  # It has to live in the raw table. Tailscale jumps its own `ts-input` chain
  # ahead of nixos-fw and accepts everything arriving on tailscale0, so a rule
  # placed in nixos-fw for this port would filter nothing (see the note in
  # hosts/nix-fury); the raw table carries no tailscale rules and runs first.
  #
  # Only 100.106.205.39 — bifrost — may reach 3440. The application takes the
  # client address from X-Forwarded-For and keys its sign-in rate limits on it
  # with XFF_DEPTH=1, so any other tailnet peer that could open this port could
  # send its own header and spend the front door's budget while claiming any
  # address it liked. That address is pinned by hand in two places today, the
  # other being nextcloud's trusted_proxies (hosts/nextcloud/configuration.nix:103);
  # if bifrost ever re-enrols in the tailnet, both move together.
  #
  # The rule sits in its own chain so that changing its text cannot strand an old
  # version: a reload only runs the commands in the new generation, and those
  # would delete text that no longer exists. The jump line never changes, so the
  # stale rule is always removed.
  #
  # IPv6 is dropped outright rather than left to a default: ts-input accepts
  # tailscale0 there too, and only the server's own IPv4-only listener kept a
  # peer out.
  networking.firewall.extraCommands = ''
    iptables -w -t raw -N phillymasters-front-door 2>/dev/null || true
    iptables -w -t raw -F phillymasters-front-door
    iptables -w -t raw -A phillymasters-front-door -p tcp --dport 3440 ! -s 100.106.205.39 -j DROP
    iptables -w -t raw -D PREROUTING -i tailscale0 -j phillymasters-front-door 2>/dev/null || true
    iptables -w -t raw -I PREROUTING -i tailscale0 -j phillymasters-front-door

    ip6tables -w -t raw -N phillymasters-front-door 2>/dev/null || true
    ip6tables -w -t raw -F phillymasters-front-door
    ip6tables -w -t raw -A phillymasters-front-door -p tcp --dport 3440 -j DROP
    ip6tables -w -t raw -D PREROUTING -i tailscale0 -j phillymasters-front-door 2>/dev/null || true
    ip6tables -w -t raw -I PREROUTING -i tailscale0 -j phillymasters-front-door
  '';
  networking.firewall.extraStopCommands = ''
    iptables -w -t raw -D PREROUTING -i tailscale0 -j phillymasters-front-door 2>/dev/null || true
    iptables -w -t raw -F phillymasters-front-door 2>/dev/null || true
    iptables -w -t raw -X phillymasters-front-door 2>/dev/null || true

    ip6tables -w -t raw -D PREROUTING -i tailscale0 -j phillymasters-front-door 2>/dev/null || true
    ip6tables -w -t raw -F phillymasters-front-door 2>/dev/null || true
    ip6tables -w -t raw -X phillymasters-front-door 2>/dev/null || true
  '';

  # The application itself. Patrick's own address, and a placeholder until
  # Andrew's is known: the placeholder cannot receive mail and is not a working
  # administrator, it is only here because the application refuses to start
  # without exactly two.
  extra-services.philly-masters = {
    enable = true;
    bindAddress = "0.0.0.0";
    port = 3440;
    # The name people are given: the public address, the one the vhost serves
    # and the one links in mail point at. It has to agree with the vhost on
    # bifrost, which serves this name and redirects the other two to it.
    publicOrigin = "https://phillymasters.win";
    adminEmails = [ "patrick@montycasa.com" "andrew-placeholder@example.com" ];
    # Real mail from the day this host exists, rather than the demo outbox: the
    # LXC is where sign-in links have to be deliverable, so the switch and the
    # key are part of standing it up rather than a later edit.
    email = {
      provider = "zeptomail";
      fromAddress = "no-reply@phillymasters.win";
      fromName = "Philly Masters";
      # The key was issued in ZeptoMail's current console, which sends to the
      # cpaas host rather than the older api.zeptomail.com default.
      endpoint = "https://cpaas.zoho.com/v1.1/email";
      apiKeyFile = config.sops.secrets."philly-masters-env".path;
    };
  };
}
