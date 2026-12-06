# The Philly Masters restore drill: pull the Litestream replica back from Backblaze
# onto this machine every day, and prove it holds the pool.
#
# It runs here rather than on the pool's own guest on purpose. The drill exists for
# the day that guest is gone, so it has to work from a machine that is not
# production, and its alarm has to survive the guest failing. It also does not move
# when production moves between the home guest and a game-week host.
#
# The key is read-only and bucket-restricted, so nothing on this machine can delete
# or overwrite the replica. It is root-owned and reaches only this unit, as a systemd
# EnvironmentFile: the agents' own user never holds it, and the unit runs as its own
# user, so the agents cannot read it from the running process either.
#
# The unit writes /var/lib/pm-replica-drill/{replica.sqlite,status.json}, readable by
# the `users` group the agent user is in. A scheduled check reads status.json and
# raises the alarm; the weekly drill starts the application on replica.sqlite.
{ config, pkgs, ... }:

let
  # The same replica the guest writes (hosts/nxc/phillymasters), named by the same
  # database path. Only the credentials differ, and they are expanded by Litestream
  # from the environment, never written here.
  litestreamConfig = pkgs.writeText "philly-masters-replica-drill.yml" (builtins.toJSON {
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
  });

  drill = pkgs.writeShellApplication {
    name = "philly-masters-replica-drill";
    runtimeInputs = [ pkgs.litestream pkgs.sqlite pkgs.coreutils pkgs.findutils ];
    text = builtins.readFile ./files/philly-masters-replica-drill.sh;
  };
in
{
  sops.secrets."philly-masters-litestream-restore-env" = {
    mode = "0400";
  };

  users.users.pm-replica-drill = {
    isSystemUser = true;
    # `users` so it can read the nightly copies under /var/lib/hermes (group users,
    # 2770) and so the agent user can read what it writes. Nothing else is granted.
    group = "users";
    description = "Philly Masters restore drill";
  };

  systemd.services.philly-masters-replica-drill = {
    description = "Restore the Philly Masters replica from the bucket and check it";
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    after = [ "network-online.target" "sops-install-secrets.service" ];
    environment = {
      LITESTREAM_CONFIG = "${litestreamConfig}";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "pm-replica-drill";
      Group = "users";
      StateDirectory = "pm-replica-drill";
      StateDirectoryMode = "0750";
      UMask = "0027";
      EnvironmentFile = config.sops.secrets."philly-masters-litestream-restore-env".path;
      ExecStart = "${drill}/bin/philly-masters-replica-drill";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      # The nightly copies live in the agent's home tree; read-only is enough.
      ReadOnlyPaths = [ "/var/lib/hermes/backups/philly-masters" ];
    };
  };

  # After the nightly pull (03:20, the agent's scheduler) has had time to finish, so
  # the comparison is against tonight's copy. Persistent: a run missed while the
  # machine was down happens at the next boot rather than a day late.
  systemd.timers.philly-masters-replica-drill = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:50:00";
      Persistent = true;
    };
  };
}
