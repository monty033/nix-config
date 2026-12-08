{ config, lib, pkgs, inputs, ... }:
with lib; let
  cfg = config.extra-services.nookbridge;
  nookbridge = pkgs.callPackage ../packages/nookbridge.nix { inherit inputs; };
  serviceConfig = builtins.fromJSON (builtins.readFile ./nookbridge/service.json);
  settingsSpec = import ./nookbridge/settings.nix { inherit lib; };
  credentialPath = config.sops.secrets."nookbridge-db-key".path;
  settingsPath = "/etc/nookbridge/settings.json";
  settingsContent =
    if cfg.settings != null
    then settingsSpec.renderSettings cfg.settings
    else if cfg.settingsFile != null then builtins.readFile cfg.settingsFile else "";
  settingsSource =
    if cfg.settings != null
    then pkgs.writeText "nookbridge-settings.json" settingsContent
    else cfg.settingsFile;
  provisionCommand = pkgs.writeShellScriptBin "nookbridge-provision" ''
    set -eu
    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-provision: must be run as root' >&2
      exit 77
    fi

    # The transient unit takes the exclusive state lock in /var/lib/nookbridge,
    # so the daemon must not hold it. Mirror the upstream systemd wrapper:
    # suspend nookd while we own the state, restore its prior active state on
    # every exit path, and activate it after a successful provision that found
    # it inactive.
    was_active=no
    if ${pkgs.systemd}/bin/systemctl is-active --quiet nookd; then
      was_active=yes
    fi
    restore() {
      rc=$?
      trap - EXIT
      restore_failed=no
      if [ "$was_active" = yes ] || [ "$rc" -eq 0 ]; then
        if ! ${pkgs.systemd}/bin/systemctl start nookd; then
          restore_failed=yes
          ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-provision: failed to restore nookd.service' >&2 || true
        fi
      fi
      # A real command failure keeps its own status; a failed restore must not
      # be reported as success.
      if [ "$restore_failed" = yes ] && [ "$rc" -eq 0 ]; then
        exit 1
      fi
      exit "$rc"
    }
    trap restore EXIT
    if [ "$was_active" = yes ]; then
      ${pkgs.systemd}/bin/systemctl stop nookd
    fi

    ${pkgs.systemd}/bin/systemd-run \
      --quiet --wait --collect --pty \
      --unit=nookbridge-provision.service \
      --uid=nookbridge \
      --gid=nookbridge-clients \
      --property=WorkingDirectory=/var/lib/nookbridge \
      --property=Environment=HOME=/var/lib/nookbridge \
      --property=Environment=PATH=${pkgs.coreutils}/bin \
      --setenv=NOOKBRIDGE_ENABLE_LIVE_AUTH=1 \
      --property=LoadCredential=nookbridge-db-key:${credentialPath} \
      --property=ProtectSystem=strict \
      --property=ProtectHome=yes \
      --property=PrivateTmp=yes \
      --property=PrivateDevices=yes \
      --property=NoNewPrivileges=yes \
      --property=RestrictAddressFamilies='AF_UNIX AF_INET AF_INET6' \
      --property=RestrictNamespaces=yes \
      --property=ProtectKernelTunables=yes \
      --property=ProtectKernelModules=yes \
      --property=ProtectControlGroups=yes \
      --property=LockPersonality=yes \
      --property=RestrictRealtime=yes \
      --property=RestrictSUIDSGID=yes \
      --property=CapabilityBoundingSet= \
      --property=AmbientCapabilities= \
      --property=SystemCallArchitectures=native \
      --property=ReadWritePaths=/var/lib/nookbridge \
      --property=UMask=0077 \
      --property=TimeoutStartSec=10min \
      --property=RuntimeMaxSec=10min \
      ${nookbridge}/bin/nookbridge-provision-cli
  '';
  syncCommand = pkgs.writeShellScriptBin "nookbridge-sync" ''
    set -eu
    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-sync: must be run as root' >&2
      exit 77
    fi

    # Fetch-only sync owns the exclusive state lock, so the daemon is suspended
    # for the transient unit and restored to its prior state on every exit path.
    # A sync that fails still restores the daemon, and the sync exit status is
    # preserved unchanged.
    was_active=no
    if ${pkgs.systemd}/bin/systemctl is-active --quiet nookd; then
      was_active=yes
    fi
    restore() {
      rc=$?
      trap - EXIT
      restore_failed=no
      if [ "$was_active" = yes ]; then
        if ! ${pkgs.systemd}/bin/systemctl start nookd; then
          restore_failed=yes
          ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-sync: failed to restore nookd.service' >&2 || true
        fi
      fi
      if [ "$restore_failed" = yes ] && [ "$rc" -eq 0 ]; then
        exit 1
      fi
      exit "$rc"
    }
    trap restore EXIT
    if [ "$was_active" = yes ]; then
      ${pkgs.systemd}/bin/systemctl stop nookd
    fi

    ${pkgs.systemd}/bin/systemd-run \
      --quiet --wait --collect --pty \
      --unit=nookbridge-sync.service \
      --uid=nookbridge \
      --gid=nookbridge-clients \
      --property=WorkingDirectory=/var/lib/nookbridge \
      --property=Environment=HOME=/var/lib/nookbridge \
      --property=Environment=PATH=${pkgs.coreutils}/bin \
      --setenv=NOOKBRIDGE_ENABLE_LIVE_SYNC=1 \
      --setenv=NOOKBRIDGE_STATE_DIR=/var/lib/nookbridge \
      --property=LoadCredential=nookbridge-db-key:${credentialPath} \
      --property=ProtectSystem=strict \
      --property=ProtectHome=yes \
      --property=PrivateTmp=yes \
      --property=PrivateDevices=yes \
      --property=NoNewPrivileges=yes \
      --property=RestrictAddressFamilies='AF_UNIX AF_INET AF_INET6' \
      --property=RestrictNamespaces=yes \
      --property=ProtectKernelTunables=yes \
      --property=ProtectKernelModules=yes \
      --property=ProtectControlGroups=yes \
      --property=LockPersonality=yes \
      --property=RestrictRealtime=yes \
      --property=RestrictSUIDSGID=yes \
      --property=CapabilityBoundingSet= \
      --property=AmbientCapabilities= \
      --property=SystemCallArchitectures=native \
      --property=ReadWritePaths=/var/lib/nookbridge \
      --property=UMask=0077 \
      --property=TimeoutStartSec=10min \
      --property=RuntimeMaxSec=10min \
      ${nookbridge}/bin/nookbridge-sync-cli
  '';
  recoveryCommand = pkgs.writeShellScriptBin "nookbridge-recovery" ''
    set -eu
    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-recovery: must be run as root' >&2
      exit 77
    fi

    # Bundle recovery owns the exclusive state lock. Suspend nookd while the
    # transient unit runs, then restore its prior active state on every exit
    # path. Recovery runs as the service account so fresh files are created
    # with the ownership nookd expects; it does not need socket access.
    was_active=no
    if ${pkgs.systemd}/bin/systemctl is-active --quiet nookd; then
      was_active=yes
    fi
    action=""
    for arg in "$@"; do
      case "$arg" in
        inspect|reinitialize|rollback)
          action="$arg"
          break
          ;;
      esac
    done
    restore() {
      rc=$?
      trap - EXIT
      restore_failed=no
      # A fresh reinitialize is safe to start when it succeeds. A successful
      # rollback may intentionally restore a corrupt bundle, so when nookd was
      # inactive it intentionally remains stopped; an active daemon is always
      # restored and checked.
      if [ "$was_active" = yes ] || { [ "$rc" -eq 0 ] && [ "$action" = reinitialize ]; }; then
        if ! ${pkgs.systemd}/bin/systemctl start nookd \
          || ! ${pkgs.coreutils}/bin/timeout 30s sh -c '
            while ! ${pkgs.systemd}/bin/systemctl is-active --quiet nookd; do
              sleep 0.1
            done
          '; then
          restore_failed=yes
          ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-recovery: failed to restore nookd.service' >&2
        fi
      fi
      if [ "$restore_failed" = yes ] && [ "$rc" -eq 0 ]; then
        exit 1
      fi
      exit "$rc"
    }
    trap restore EXIT
    if [ "$was_active" = yes ]; then
      ${pkgs.systemd}/bin/systemctl stop nookd
      if ! ${pkgs.coreutils}/bin/timeout 30s sh -c 'while test "$(${pkgs.systemd}/bin/systemctl show -p MainPID --value nookd)" != 0 || test -e /var/lib/nookbridge/nookbridge.lock; do sleep 0.1; done'; then
        ${pkgs.coreutils}/bin/printf '%s\n' 'nookbridge-recovery: timed out waiting for nookd.service to release its state lock' >&2
        exit 1
      fi
    fi

    ${pkgs.systemd}/bin/systemd-run \
      --quiet --wait --collect --pipe \
      --unit=nookbridge-recovery-$$.service \
      --uid=nookbridge \
      --gid=nookbridge \
      --property=WorkingDirectory=/var/lib/nookbridge \
      --property=Environment=HOME=/var/lib/nookbridge \
      --property=Environment=PATH=${pkgs.coreutils}/bin \
      --setenv=NOOKBRIDGE_STATE_DIR=/var/lib/nookbridge \
      --property=LoadCredential=nookbridge-db-key:${credentialPath} \
      --property=ProtectSystem=strict \
      --property=ProtectHome=yes \
      --property=PrivateTmp=yes \
      --property=PrivateDevices=yes \
      --property=NoNewPrivileges=yes \
      --property=RestrictAddressFamilies='AF_UNIX AF_INET AF_INET6' \
      --property=RestrictNamespaces=yes \
      --property=ProtectKernelTunables=yes \
      --property=ProtectKernelModules=yes \
      --property=ProtectControlGroups=yes \
      --property=LockPersonality=yes \
      --property=RestrictRealtime=yes \
      --property=RestrictSUIDSGID=yes \
      --property=CapabilityBoundingSet= \
      --property=AmbientCapabilities= \
      --property=SystemCallArchitectures=native \
      --property=ReadWritePaths=/var/lib/nookbridge \
      --property=UMask=0077 \
      --property=TimeoutStartSec=10min \
      --property=RuntimeMaxSec=10min \
      ${nookbridge}/bin/nookctl recover-local-state bundle "$@"
  '';

  # Operator access is a human capability, not an agent one. setpriv drops to
  # nookop, which holds the operator group; root is required, so a compromised
  # agent cannot use this. nookop also holds nookbridge-clients because the
  # socket nodes are owned by that group — the operator/listener separation is
  # the authorizer's group check, not the file mode.
  operatorCommand = pkgs.writeShellScriptBin "nookbridge-as-operator" ''
    set -eu
    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      ${pkgs.coreutils}/bin/printf '%s\n' \
        'nookbridge-as-operator: must be run as root (sudo)' >&2
      exit 77
    fi
    exec ${pkgs.util-linux}/bin/setpriv \
      --reuid=nookop --regid=nookop --init-groups -- \
      ${nookbridge}/bin/nookctl "$@"
  '';
in {
  options.extra-services.nookbridge = {
    enable = mkEnableOption "NookBridge read-write Unix-socket service with settings-gated delete";

    settings = mkOption {
      type = types.nullOr settingsSpec.settingsType;
      default = null;
      description = ''
        Inline NookBridge settings rendered to the service JSON file. Set
        `settingsFile = null` when using this source. The schema is closed to
        the daemon's version-1 defaults and override fields.
      '';
    };

    settingsFile = mkOption {
      type = types.nullOr types.path;
      default = ./nookbridge/settings.json;
      description = ''
        Declarative JSON settings file copied to /etc/nookbridge/settings.json.
        Set this to null when using inline `settings`. The file is still
        validated fail-closed by nookd before runtime construction.
      '';
    };
  };

  config = mkIf cfg.enable {
    environment.systemPackages = [
      nookbridge
      provisionCommand
      syncCommand
      recoveryCommand
      operatorCommand
    ];

    users.groups.nookbridge = {};
    users.groups.nookbridge-clients = {};
    users.groups.nookbridge-operators = {};
    users.users.nookbridge = {
      isSystemUser = true;
      group = "nookbridge";
      home = "/var/lib/nookbridge";
      createHome = false;
      shell = "${pkgs.shadow}/bin/nologin";
      extraGroups = [ "nookbridge-clients" ];
    };

    # The operator surface gets exactly one identity, and it is not the one any
    # agent runtime runs under. It holds `nookbridge-clients` because the socket
    # nodes are owned by that group (the daemon runs with UMask 0007), and
    # `nookbridge-operators` because admission to the operator listener is a
    # separate check. The separation that matters is the one below: no process
    # the agent spawns holds `nookbridge-operators`.
    users.groups.nookop = {};
    users.users.nookop = {
      isSystemUser = true;
      group = "nookop";
      home = "/var/lib/nookbridge-operator";
      createHome = false;
      shell = "${pkgs.shadow}/bin/nologin";
      extraGroups = [ "nookbridge-clients" "nookbridge-operators" ];
    };

    # The source secret is root-readable only. systemd reads it as the
    # manager, then presents a private copy through $CREDENTIALS_DIRECTORY;
    # the daemon never receives the sops-nix path or a credential in argv/env.
    sops.secrets."nookbridge-db-key" = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "nookd.service" ];
    };

    environment.etc."nookbridge/service.json" = {
      source = ./nookbridge/service.json;
      mode = "0644";
    };

    environment.etc."nookbridge/settings.json" = {
      source = settingsSource;
      user = "root";
      group = "root";
      mode = "0640";
    };

    systemd.services.nookd = {
      description = "NookBridge read-write Unix-socket service with settings-gated delete";
      wantedBy = [ "multi-user.target" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      restartTriggers = [
        nookbridge
        (builtins.readFile ./nookbridge/service.json)
        settingsContent
      ];
      serviceConfig = {
        Type = "simple";
        User = "nookbridge";
        Group = "nookbridge-clients";
        WorkingDirectory = "/var/lib/nookbridge";
        Environment = "HOME=/var/lib/nookbridge";
        # The source credential is intentionally root-only. systemd's
        # LoadCredential= reads it as the manager and presents the daemon's
        # private copy; checking credentialPath here would run as nookbridge
        # and reject the correctly protected 0400 source file.
        ExecStartPre = [
          "${pkgs.coreutils}/bin/test -r /etc/nookbridge/service.json"
        ];
        ExecStart = "${nookbridge}/bin/nookd --config /etc/nookbridge/service.json";
        LoadCredential = [
          "nookbridge-db-key:${credentialPath}"
          "nookbridge-settings:${settingsPath}"
        ];
        StateDirectory = "nookbridge";
        # 0700 matches what the daemon enforces: ensureStateDir chmods the
        # state dir to 0700 on every open, `nookctl doctor` requires exactly
        # 0700, and the upstream installer unit sets StateDirectoryMode=0700.
        # A group-traversable state dir only makes start-up modes oscillate
        # between systemd's value and the daemon's. Clients use
        # /run/nookbridge, whose 0750 mode is unchanged.
        StateDirectoryMode = "0700";
        RuntimeDirectory = "nookbridge";
        RuntimeDirectoryMode = "0750";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
        RestrictNamespaces = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        SystemCallArchitectures = "native";
        ReadWritePaths = [ "/var/lib/nookbridge" "/run/nookbridge" ];
        # Keep the socket private from other users while allowing the
        # nookbridge-clients group to connect.
        UMask = "0007";
        Restart = "on-failure";
        RestartSec = "5s";
        TimeoutStopSec = "15s";
        # The projection worker is a second V8 heap inside this service. 4G
        # matches the upstream installer's staging ceiling until #337 sizes the
        # worker's resourceLimits. Until then, reaching it OOM-kills and restarts
        # the whole service rather than failing one worker heap; that bound is
        # the safer replacement for today's unbounded daemon.
        MemoryAccounting = true;
        MemoryMax = "4G";
      };
    };

    assertions = [
      {
        assertion = serviceConfig.stateDir == "/var/lib/nookbridge";
        message = "NookBridge stateDir is fixed to /var/lib/nookbridge";
      }
      {
        assertion = serviceConfig.socketPath == "/run/nookbridge/nookbridge.sock";
        message = "NookBridge socketPath is fixed to /run/nookbridge/nookbridge.sock";
      }
      {
        assertion = serviceConfig.socketGroup == "nookbridge-clients";
        message = "NookBridge socketGroup is fixed to nookbridge-clients";
      }
      {
        assertion = serviceConfig.backend == "systemd-credential";
        message = "NookBridge backend is fixed to systemd-credential";
      }
      {
        assertion = serviceConfig.credentialName == "nookbridge-db-key";
        message = "NookBridge credentialName is fixed to nookbridge-db-key";
      }
      {
        assertion = serviceConfig.settingsBackend == "nix";
        message = "NookBridge settingsBackend is fixed to nix";
      }
      {
        assertion = settingsSpec.sourceSelectionValid cfg.settings cfg.settingsFile;
        message = "Configure exactly one of extra-services.nookbridge.settings or settingsFile";
      }
      {
        assertion = serviceConfig.readPolicy == [ "notes.search" "notes.status" "notes.list_notebooks" "notes.get" "notes.path_diagnostic" "notes.create" "notes.append" "notes.update" "notes.delete" "notes.sync" ];
        message = "NookBridge readPolicy is fixed to the read-write-with-bounded-delete MCP RPC methods";
      }
    ] ++ map (message: {
      assertion = false;
      inherit message;
    }) (settingsSpec.inlineSettingsErrors cfg.settings);
  };
}
