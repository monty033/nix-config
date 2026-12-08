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
  mofiRev = "3e99d2179cf2fb3fffc4d11a0ca77d2f9b02234d";

  mofiSrc = pkgs.fetchzip {
    url = "https://git.montycasa.net/patrick/mofi/archive/${mofiRev}.tar.gz";
    sha256 = "sha256-p4dm1XVGvAB1pzDcfKqjTHM0G021o4FFmSF9XgvUWxY=";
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

  # Identifies the artifact, not the database state. The dump key must not
  # change when a partial run leaves a different set of migrations pending, or a
  # restart would dump the half-migrated database and push the good dump out of
  # the retention window. It changes when the app or its runtime does.
  artifactKey = builtins.substring 0 12 (builtins.hashString "sha256" "${mofiSrc}${pythonEnv}");

  # A migration rewrites columns, and the previous release cannot run against
  # the new schema, so the dump taken before `migrate` is the only real rollback.
  # It is taken only when something is pending, and only once per artifact. The
  # script prints the file it wrote, so the journal names the dump to restore.
  #
  # Rolling back, by hand, in this order — the order matters, because switching
  # first would start the old code against the new schema:
  #   1. systemctl stop mofi
  #   2. as root: pct exec/runuser to the postgres superuser, then
  #        dropdb mofi && createdb -O mofi mofi
  #      (an empty database, not `pg_restore --clean`: the dump predates tables
  #      this release created, so --clean cannot drop them and the restore ends
  #      up half-applied)
  #   3. as user mofi: pg_restore -h /run/postgresql -U mofi --no-owner \
  #        -d mofi /var/lib/mofi/backups/<file named in the journal>
  #   4. repin to the previous release and switch — that starts the unit
  #   5. delete the dump you restored, or a later redeploy of this artifact will
  #      reuse it instead of taking a fresh one
  preMigrateDump = pkgs.writeShellScript "mofi-pre-migrate-dump" ''
    set -eu
    umask 077
    dir=/var/lib/mofi/backups
    target="$dir/pre-migrate-${artifactKey}.dump"
    mkdir -p "$dir"

    # A dump interrupted mid-write leaves this behind; it is never a backup.
    rm -f "$dir"/*.dump.part

    # Nothing pending means nothing to protect against. A plan that cannot be
    # produced is not "nothing pending": fail the unit rather than migrate
    # unprotected, and let the reason reach the journal.
    plan=$(${manage} migrate --plan)
    case "$plan" in
      *"No planned migration operations"*) echo "nothing pending; no dump taken"; exit 0 ;;
    esac

    if [ -e "$target" ]; then
      echo "dump for this artifact already exists at $target; keeping it"
      exit 0
    fi

    ${config.services.postgresql.package}/bin/pg_dump \
      -h /run/postgresql -U mofi -d mofi -Fc -f "$target.part"
    mv "$target.part" "$target"
    echo "pre-migrate dump written to $target"

    # Keep the ten most recent dumps other than this one.
    ls -1t "$dir"/pre-migrate-*.dump 2>/dev/null \
      | grep -vF "$(basename "$target")" \
      | tail -n +11 | xargs -r rm -f || true
  '';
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

      ExecStartPre = [
        preMigrateDump
        "${manage} migrate --noinput"
      ];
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
