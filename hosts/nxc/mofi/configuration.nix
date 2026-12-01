# MoFi — household finance and HSA ledger.
#
# The app is Patrick's own Django project. It is built from a pinned commit
# rather than a nixpkgs package. The only direct listener is on the tailnet:
# the Caddy proxy on local-proxy terminates TLS for mofi.montycasa.net and
# forwards to this host over the tailnet, so the LAN side of the estate is
# served by the proxy rather than by this container.
{ config, pkgs, lib, modulesPath, ... }:

let
  # Bump deliberately, with the tests for that commit green: the deployment
  # is the artifact, so the pin is the release.
  mofiRev = "6955b29e28824759b9168a14a88b9a06bc6a2744";

  mofiSrc = pkgs.fetchzip {
    url = "https://git.montycasa.net/patrick/mofi/archive/${mofiRev}.tar.gz";
    sha256 = "sha256-B2sKcpld1+dVpT5lssOki6WvyO5h2KDAC36KZYU+wsw=";
  };

  # Runtime dependencies come from the pinned nixpkgs, not from pip: the
  # requirements file is the development record, this list is what runs.
  pythonEnv = pkgs.python312.withPackages (ps: with ps; [
    django
    psycopg2
    whitenoise
    gunicorn
    numpy
    scipy
    requests
  ]);

  mofi = pkgs.stdenv.mkDerivation {
    pname = "mofi";
    version = builtins.substring 0 12 mofiRev;
    src = mofiSrc;

    nativeBuildInputs = [ pythonEnv ];
    dontBuild = true;

    installPhase = ''
      runHook preInstall

      mkdir -p $out/share/mofi
      cp -r . $out/share/mofi
      cd $out/share/mofi

      # Collect static files at build time. The WhiteNoise manifest has to
      # exist before the service serves a request, and the store is the only
      # place writable during a build. The key is throwaway: collectstatic
      # never signs anything, it only needs settings to import.
      SECRET_KEY=build-time-only DEBUG=false \
        ${pythonEnv}/bin/python manage.py collectstatic --noinput

      # Local test databases must never end up in a store path.
      rm -rf .pgdata .pgsock media staticfiles/.cache

      runHook postInstall
    '';

    meta.description = "MoFi household finance and HSA ledger";
  };

  manage = "${pythonEnv}/bin/python manage.py";
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
  ];

  networking.hostName = "mofi";

  services.openssh.enable = true;

  extra-services.tailscale = {
    enable = true;
    lxc = true;
  };
  extra-services.host-checkin.enable = true;

  # ─── Database ───────────────────────────────────────────────────────────────
  # Local unix socket only: the app runs on this host, so a TCP listener and
  # a password would be surface with no benefit.
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "mofi" ];
    ensureUsers = [{
      name = "mofi";
      ensureDBOwnership = true;
    }];
  };

  services.postgresqlBackup = {
    enable = true;
    databases = [ "mofi" ];
  };

  # ─── Application ────────────────────────────────────────────────────────────
  users.users.mofi = {
    isSystemUser = true;
    group = "mofi";
    home = "/var/lib/mofi";
  };
  users.groups.mofi = { };

  sops.secrets."mofi-env" = {
    owner = "mofi";
    group = "mofi";
    mode = "0400";
    restartUnits = [ "mofi.service" ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/mofi/media 0750 mofi mofi -"
  ];

  systemd.services.mofi = {
    description = "MoFi household finance and HSA ledger";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "postgresql.service"
      "postgresql-setup.service"
      "sops-install-secrets.service"
    ];
    # postgresql-setup creates the role and database; without it migrate can
    # run against a cluster where user mofi does not exist yet.
    requires = [ "postgresql.service" "postgresql-setup.service" ];
    wants = [ "sops-install-secrets.service" ];

    path = [ pythonEnv pkgs.coreutils ];

    environment = {
      DJANGO_SETTINGS_MODULE = "config.settings";
      DEBUG = "false";

      DB_ENGINE = "postgresql";
      DB_NAME = "mofi";
      DB_USER = "mofi";
      DB_HOST = "/run/postgresql";

      MEDIA_ROOT = "/var/lib/mofi/media";

      ALLOWED_HOSTS = "mofi.montycasa.net,mofi,localhost,127.0.0.1";
      MOFI_CSRF_TRUSTED_ORIGINS = "https://mofi.montycasa.net";
      MOFI_USE_PROXY_HEADERS = "true";

      PYTHONUNBUFFERED = "1";
      PYTHONDONTWRITEBYTECODE = "1";
    };

    serviceConfig = {
      User = "mofi";
      Group = "mofi";
      WorkingDirectory = "${mofi}/share/mofi";
      # SECRET_KEY arrives from this file; the service refuses to start
      # without it, which is the intended failure.
      EnvironmentFile = config.sops.secrets."mofi-env".path;

      ExecStartPre = "${manage} migrate --noinput";
      ExecStart = lib.concatStringsSep " " [
        "${pythonEnv}/bin/gunicorn"
        "config.wsgi:application"
        "--bind" "0.0.0.0:8000"
        "--workers" "2"
        "--timeout" "60"
        "--access-logfile" "-"
      ];

      Restart = "on-failure";
      RestartSec = "5s";
      StateDirectory = "mofi";
      StateDirectoryMode = "0750";

      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ "/var/lib/mofi" ];
      RestrictSUIDSGID = true;
      LockPersonality = true;
    };
  };

  # ─── Exposure ───────────────────────────────────────────────────────────────
  # Only the proxy needs to reach the app, and only across the tailnet. The
  # LXC has a LAN address; this keeps the app's own port off it, so every
  # client goes through the proxy's TLS site and its login.
  networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ 8000 ];
  networking.firewall.allowedTCPPorts = [ 22 ];

  system.stateVersion = "25.11";
}
