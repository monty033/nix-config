{ config, pkgs, modulesPath, inputs, outputs, ... }:

{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
  ];

  networking.hostName = "paperless-ngx";

  # Reduce build memory usage
  nix.settings = {
    max-jobs = 1;  # Limit parallel builds to reduce memory usage
    cores = 2;     # Limit cores per build
  };

  # Disable tests for memory-intensive packages to prevent OOM during build
  nixpkgs.overlays = [
    (final: prev: {
      # Disable tests for paperless-ngx itself
      paperless-ngx = prev.paperless-ngx.overrideAttrs (old: {
        doCheck = false;
        doInstallCheck = false;
        dontCheck = true;
      });

      # Disable tests for ocrmypdf dependency
      pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
        (pyfinal: pyprev: {
          ocrmypdf = pyprev.ocrmypdf.overridePythonAttrs (old: {
            doCheck = false;
            doInstallCheck = false;
            dontCheck = true;
            # Preserve the override method for paperless-ngx to use
            passthru = (old.passthru or {}) // {
              override = args: (pyprev.ocrmypdf.override args).overridePythonAttrs (_: {
                doCheck = false;
                doInstallCheck = false;
                dontCheck = true;
              });
            };
          });
        })
      ];
    })
  ];

  services.openssh.enable = true;

  # Enable PostgreSQL for paperless database
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "paperless" ];
    ensureUsers = [{
      name = "paperless";
      ensureDBOwnership = true;
    }];
  };

  extra-services.tailscale = {
    enable = true;
    lxc = true;
  };
  extra-services.host-checkin.enable = true;
  extra-services.mount_general.enable = true;

  # Paperless-ngx service
  services.paperless = {
    enable = true;
    address = "0.0.0.0";
    port = 28981;

    # Use NFS-mounted media directory (same as old instance)
    mediaDir = "/mnt/general/paperless-ngx/media";
    consumptionDir = "/mnt/general/paperless-ngx/consume";

    settings = {
      PAPERLESS_URL = "https://paperless.montycasa.net";
      PAPERLESS_OCR_LANGUAGE = "eng";
      PAPERLESS_OCR_LANGUAGES = "eng";
      PAPERLESS_TIME_ZONE = "America/New_York";

      # Use PostgreSQL database (via Unix socket)
      PAPERLESS_DBHOST = "/run/postgresql";
      PAPERLESS_DBNAME = "paperless";
      PAPERLESS_DBUSER = "paperless";

      # Enable consumption directory polling
      PAPERLESS_CONSUMER_POLLING = 60;

      # Wait 30 seconds after detecting a file before processing
      # Helps with large files on NFS that take time to fully write
      PAPERLESS_CONSUMER_INOTIFY_DELAY = 30;

      # Use scratch directory on same filesystem as media/consume to avoid
      # PrivateTmp isolation issues with temp files
      PAPERLESS_SCRATCH_DIR = "/mnt/general/paperless-ngx/scratch";

      # Store files in dated folders (added date) with created-date-prefixed title filenames
      PAPERLESS_FILENAME_FORMAT = "{{ added_year }}-{{ added_month }}-{{ added_day }}/{{ created_year }}-{{ created_month }}-{{ created_day }}_{{ title }}";

    };
  };

  # Create necessary directories
  systemd.tmpfiles.rules = [
    "d /mnt/general 0750 paperless paperless -"
    "d /mnt/general/paperless-ngx/scratch 0750 paperless paperless -"
  ];

  # Paperless services require the NFS mount before starting.
  # Without this they race against the mount on boot and fail with NAMESPACE errors.
  systemd.services.paperless-scheduler.requires = [ "mnt-general.mount" ];
  systemd.services.paperless-scheduler.after = [ "mnt-general.mount" ];
  systemd.services.paperless-task-queue.requires = [ "mnt-general.mount" ];
  systemd.services.paperless-task-queue.after = [ "mnt-general.mount" ];
  systemd.services.paperless-consumer.requires = [ "mnt-general.mount" ];
  systemd.services.paperless-consumer.after = [ "mnt-general.mount" ];
  systemd.services.paperless-web.requires = [ "mnt-general.mount" ];
  systemd.services.paperless-web.after = [ "mnt-general.mount" ];

  # Allow paperless services to write to the scratch directory on NFS
  # (ProtectSystem=strict makes everything read-only except ReadWritePaths)
  systemd.services.paperless-scheduler.serviceConfig.ReadWritePaths = [ "/mnt/general/paperless-ngx/scratch" ];
  systemd.services.paperless-task-queue.serviceConfig.ReadWritePaths = [ "/mnt/general/paperless-ngx/scratch" ];
  systemd.services.paperless-consumer.serviceConfig.ReadWritePaths = [ "/mnt/general/paperless-ngx/scratch" ];
  systemd.services.paperless-web.serviceConfig.ReadWritePaths = [ "/mnt/general/paperless-ngx/scratch" ];

  # Open firewall ports
  networking.firewall.allowedTCPPorts = [
    28981  # Paperless-ngx web UI
  ];

  system.stateVersion = "25.11";
}
