{ lib, config, pkgs, inputs, outputs, ... }:

with lib; let
  cfg = config.extra-services.pbs-home-dirs;
  pbsRepository = "192.168.86.123:8007:pbs";
  pbsHost = "192.168.86.123";

  # Read shared exclusion list
  exclusionsFile = ../scripts/backup-exclusions.txt;
  exclusionsList = lib.splitString "\n" (builtins.readFile exclusionsFile);
  # Filter out empty lines and comments
  exclusions = lib.filter (line: line != "" && !(lib.hasPrefix "#" line)) exclusionsList;
  pxarExcludeFile = pkgs.writeText "home-pxarexclude" (lib.concatStringsSep "\n" exclusions + "\n");
in {
  options.extra-services.pbs-home-dirs.enable = mkEnableOption "enable pbc-home-dirs config";

  config = mkIf cfg.enable {

    # sops secrets configuration
    sops = {
      # defaultSopsFile = ../secrets/secrets.yaml;
      secrets = {
        "pbs-password" = {};
        "pbs-fingerprint" = {};
      };
    };

    # Install Proxmox Backup Client and utility scripts
    environment.systemPackages = with pkgs; [
      proxmox-backup-client

      # Utility scripts
      (writeScriptBin "pbs-backup-homes-now" ''
        #!${pkgs.bash}/bin/bash
        echo "Starting Proxmox home directories backup..."
        sudo systemctl start proxmox-backup-homes.service
        echo "Backup started. Check logs: journalctl -u proxmox-backup-homes.service -f"
      '')

      (writeScriptBin "pbs-status" ''
        #!${pkgs.bash}/bin/bash
        echo "=== Proxmox Backup Homes Service Status ==="
        systemctl status proxmox-backup-homes.service
        echo
        echo "=== Proxmox Backup Homes Timer Status ==="
        systemctl status proxmox-backup-homes.timer
        echo
        echo "=== Recent Backup Logs ==="
        if [ -f /var/log/proxmox-backup-homes.log ]; then
            tail -20 /var/log/proxmox-backup-homes.log
        else
            echo "No backup log found yet"
        fi
      '')

      (writeScriptBin "pbs-list-backups" ''
        #!${pkgs.bash}/bin/bash

        # Note: This script needs to run as root to access SOPS secrets
        if [ "$EUID" -ne 0 ]; then
          echo "This script needs to run as root to access secrets"
          echo "Run: sudo pbs-list-backups"
          exit 1
        fi

        export PBS_REPOSITORY="${pbsRepository}"
        export PBS_PASSWORD="$(cat ${config.sops.secrets.pbs-password.path})"
        export PBS_FINGERPRINT="$(cat ${config.sops.secrets.pbs-fingerprint.path})"

        proxmox-backup-client list --repository "$PBS_REPOSITORY"
      '')

      (writeScriptBin "pbs-debug" ''
        #!${pkgs.bash}/bin/bash

        # Note: This script needs to run as root to access SOPS secrets
        if [ "$EUID" -ne 0 ]; then
          echo "This script needs to run as root to access secrets"
          echo "Run: sudo pbs-debug"
          exit 1
        fi

        echo "=== PBS Debug Information ==="
        echo "Password file exists: $(test -f ${config.sops.secrets.pbs-password.path} && echo "YES" || echo "NO")"
        echo "Fingerprint file exists: $(test -f ${config.sops.secrets.pbs-fingerprint.path} && echo "YES" || echo "NO")"
        echo "Password file readable: $(test -r ${config.sops.secrets.pbs-password.path} && echo "YES" || echo "NO")"
        echo "Fingerprint: $(cat ${config.sops.secrets.pbs-fingerprint.path})"
        echo
        echo "Testing different repository formats:"

        PBS_PASSWORD="$(cat ${config.sops.secrets.pbs-password.path})"
        PBS_FINGERPRINT="$(cat ${config.sops.secrets.pbs-fingerprint.path})"

        # Test different formats
        for repo in "root@pam@192.168.86.123:pbs" "root@192.168.86.123:pbs" "192.168.86.123:pbs"; do
          echo "Testing: $repo"

          # Set environment variables for this specific test
          export PBS_REPOSITORY="$repo"
          export PBS_PASSWORD="$PBS_PASSWORD"
          export PBS_FINGERPRINT="$PBS_FINGERPRINT"

          if timeout 10 proxmox-backup-client list --repository "$repo" >/dev/null 2>&1; then
            echo "  ✓ SUCCESS: $repo works!"
          else
            echo "  ✗ FAILED: $repo"
            # Show the actual error for debugging
            echo "    Error: $(proxmox-backup-client list --repository "$repo" 2>&1 | head -1)"
          fi
        done
      '')
    ];

    # Timer for home directories backup - daily with catch-up on boot
    systemd.timers.proxmox-backup-homes = {
      description = "Daily Proxmox home directories backup";
      wantedBy = [ "timers.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      timerConfig = {
        OnCalendar = "daily";  # Run once per day
        Persistent = true;     # If the system was off during a scheduled run, execute on next boot
        RandomizedDelaySec = "30m";  # Add 0-30min random delay to spread load across multiple machines
      };
    };

    # Log rotation for backup logs
    services.logrotate.settings.proxmox-backup-homes = {
      files = "/var/log/proxmox-backup-homes.log";
      frequency = "weekly";
      rotate = 4;
      compress = true;
      delaycompress = true;
      missingok = true;
      notifempty = true;
    };

    # Create Backup of all Home directories
    systemd.services.proxmox-backup-homes = {
      description = "Proxmox Backup Home Directories";
      wants = [ "network-online.target" "sops-install-secrets.service" ];
      after = [ "network-online.target" "sops-install-secrets.service" ];
      requires = [ "network-online.target" ];  # Fail if network not available
      # Prevent service from running during nixos-rebuild switch
      restartIfChanged = false;
      # Limit retry attempts to avoid infinite loops
      unitConfig = {
        StartLimitBurst = 3;
        StartLimitIntervalSec = "1h";
      };
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Restart = "on-failure";
        RestartSec = "5min";
        TimeoutStartSec = "2h";
        ExecStart = "${pkgs.writeShellScript "proxmox-backup-homes" ''
          set -euo pipefail  # Exit on any error, undefined variable, or pipe failure

          # Ensure we have access to ALL required utilities including proxmox-backup-client
          export PATH="${pkgs.coreutils}/bin:${pkgs.iputils}/bin:${pkgs.openssh}/bin:${pkgs.proxmox-backup-client}/bin:$PATH"

          # Set environment variables for authentication (using same format as working pbs-list-backups)
          export PBS_REPOSITORY="${pbsRepository}"
          export PBS_PASSWORD="$(cat ${config.sops.secrets.pbs-password.path})"
          export PBS_FINGERPRINT="$(cat ${config.sops.secrets.pbs-fingerprint.path})"

          # Backup configuration
          BACKUP_ID="$(cat /etc/hostname)"
          LOG_FILE="/var/log/proxmox-backup-homes.log"

          touch "$LOG_FILE"

          log_message() {
              echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"
          }

          log_message "Starting home directories backup"
          log_message "Repository: $PBS_REPOSITORY"
          log_message "Backup ID: $BACKUP_ID"
          log_message "Debug - PBS_FINGERPRINT: $PBS_FINGERPRINT"

          # Debug: Check if proxmox-backup-client is available
          log_message "Debug - proxmox-backup-client location: $(command -v proxmox-backup-client || echo 'NOT FOUND')"
          log_message "Debug - PATH: $PATH"

          # Check connectivity - extract just the IP address
          PBS_HOST="${pbsHost}"
          log_message "Testing connectivity to $PBS_HOST"
          if ! ping -c 1 -W 5 "$PBS_HOST" > /dev/null 2>&1; then
              log_message "ERROR: PBS server $PBS_HOST not reachable"
              exit 1
          fi
          log_message "Connectivity test passed"

          # Test authentication first
          log_message "Testing PBS authentication"
          log_message "Debug - Running: proxmox-backup-client list --repository $PBS_REPOSITORY"

          # Test authentication with proper error handling under set -e
          log_message "Running authentication test..."
          AUTH_OUT="$(mktemp)"
          trap 'rm -f "$AUTH_OUT"' EXIT
          if proxmox-backup-client list --repository "$PBS_REPOSITORY" > "$AUTH_OUT" 2>&1; then
              log_message "Authentication test passed"
              BACKUP_COUNT=$(wc -l < "$AUTH_OUT")
              log_message "Available backups found: $BACKUP_COUNT lines"
          else
              AUTH_EXIT_CODE=$?
              log_message "ERROR: PBS authentication failed with exit code $AUTH_EXIT_CODE"
              log_message "Error output:"
              tee -a "$LOG_FILE" < "$AUTH_OUT"
              log_message "Repository used: $PBS_REPOSITORY"
              log_message "Fingerprint: $PBS_FINGERPRINT"
              exit 1
          fi

          # Create .pxarexclude file in /home with exclusion patterns
          log_message "Creating exclusion file /home/.pxarexclude"
          install -m 0644 "${pxarExcludeFile}" /home/.pxarexclude
          log_message "Exclusion file created with ${toString (builtins.length exclusions)} patterns"

          # Backup home directories
          log_message "Starting backup operation"
          if proxmox-backup-client backup \
              --repository "$PBS_REPOSITORY" \
              --backup-id "$BACKUP_ID" \
              --backup-time $(date +%s) \
              home.pxar:/home \
              2>&1 | tee -a "$LOG_FILE"; then
              log_message "Home directories backup completed successfully"
          else
              BACKUP_EXIT_CODE=$?
              log_message "ERROR: Home directories backup failed with exit code $BACKUP_EXIT_CODE"
              exit $BACKUP_EXIT_CODE
          fi
        ''}";
      };
    };


  };
}
