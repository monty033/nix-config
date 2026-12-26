{ config, pkgs, modulesPath, inputs, outputs, ... }:

{
  disabledModules = [ "services/misc/paperless.nix" ];
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    "${inputs.nixpkgs-unstable}/nixos/modules/services/misc/paperless.nix"
  ];

  networking.hostName = "paperless-ngx";

  # Reduce build memory usage
  nix.settings = {
    max-jobs = 1;  # Limit parallel builds to reduce memory usage
    cores = 2;     # Limit cores per build
  };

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
    package = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.paperless-ngx;
    # All OCR languages, so the package is identical to the cached build.
    tesseractLanguages = null;
    address = "0.0.0.0";
    port = 28981;

    # Use NFS-mounted media directory (same as old instance)
    mediaDir = "/mnt/general/paperless-ngx/media";
    consumptionDir = "/mnt/general/paperless-ngx/consume";

    settings = {
      PAPERLESS_URL = "https://paperless.montycasa.net";
      PAPERLESS_OCR_LANGUAGE = "eng";
      PAPERLESS_TIME_ZONE = "America/New_York";

      # Use PostgreSQL database (via Unix socket)
      PAPERLESS_DBENGINE = "postgresql";
      PAPERLESS_DBHOST = "/run/postgresql";
      PAPERLESS_DBNAME = "paperless";
      PAPERLESS_DBUSER = "paperless";

      PAPERLESS_CONSUMER_POLLING_INTERVAL = 60;
      # Wait 30 seconds after detecting a file before processing
      # Helps with large files on NFS that take time to fully write
      PAPERLESS_CONSUMER_STABILITY_DELAY = 30;
      PAPERLESS_CONSUMER_DELETE_DUPLICATES = true;
      PAPERLESS_ARCHIVE_FILE_GENERATION = "always";

      # Native AI (Paperless 3.x) backed by the homelab Ollama server's gemma4.
      PAPERLESS_AI_ENABLED = true;
      PAPERLESS_AI_LLM_BACKEND = "ollama";
      PAPERLESS_AI_LLM_ENDPOINT = "http://192.168.86.113:11434";
      PAPERLESS_AI_LLM_MODEL = "gemma4:e4b";
      # Must equal num_ctx in hosts/ollama/configuration.nix (ollama-resident).
      # Any other value makes Ollama reload gemma4 and drops Hermes' 96K copy.
      PAPERLESS_AI_LLM_CONTEXT_SIZE = 98304;
      PAPERLESS_AI_LLM_REQUEST_TIMEOUT = 300;
      PAPERLESS_AI_LLM_ALLOW_INTERNAL_ENDPOINTS = true;
      PAPERLESS_AI_LLM_EXTRA_PARAMS = { temperature = 0.2; };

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

  # First v3 start re-hashes every document over NFS and rebuilds the search
  # index inside ExecStartPre. The default timeout would kill it in a loop.
  systemd.services.paperless-scheduler.serviceConfig.TimeoutStartSec = "infinity";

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
