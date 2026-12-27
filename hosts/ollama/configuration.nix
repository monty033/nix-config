{ config, pkgs, inputs, ... }:

let
  # nixpkgs-unstable imported with the same configuration S06 built against
  # (allowUnfree, cudaSupport, compute 6.1), so the Ollama derivation here is the
  # one S06 already built and cached rather than a second, differently-configured
  # CUDA build of the same package.
  pkgsU = import inputs.nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config = {
      allowUnfree = true;
      cudaSupport = true;
      cudaCapabilities = [ "6.1" ];
    };
  };

  # S06's mechanism: call the package file with an explicit CUDA set.
  # `ollama-cuda.override { cudaPackages = ...; }` cannot be used, because forcing
  # the default `ollama-cuda` evaluates the CUDA 13.4 stdenv, which asserts
  # `Requested CUDA capabilities which are too old for CUDA 13.4: ["6.1"]`.
  ollamaCuda = pkgsU.callPackage "${inputs.nixpkgs-unstable}/pkgs/by-name/ol/ollama/package.nix" {
    acceleration = "cuda";
    cudaPackages = pkgsU.cudaPackages_12_9;
  };

  hwDriftNotify = pkgs.callPackage ../../packages/hw-drift-notify.nix { };

  # The guest-side invariant: the userspace and kernel driver stay at the
  # pinned 580.196.11, the guest is attached to a Tesla P4, uname matches the
  # kernel modules of the booted generation (with the nvidia module loaded),
  # and Ollama's current-boot startup log names the CUDA library.
  p4DriftCheck = pkgs.writeShellApplication {
    name = "p4-drift-check";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      export P4_DRIVER_VERSION="${config.hardware.nvidia.package.version}"
      export NVIDIA_SMI="${pkgs.lib.getBin config.hardware.nvidia.package}/bin/nvidia-smi"
      export JOURNALCTL="${config.systemd.package}/bin/journalctl"
      export HW_DRIFT_NOTIFY="${hwDriftNotify}/bin/hw-drift-notify"
      export HW_DRIFT_HOST="${config.networking.hostName}"
      exec python3 ${./files/p4-drift-check.py}
    '';
  };
in

# The Ollama VM: the guest that serves Ollama on the Tesla P4 (Starlord, VM 124).
#
# Two things in here exist because of the card rather than the host. The first is
# `hardware.nvidia` pinned to 580.196.11: 580 is the last driver branch with
# Pascal, and the point release is S03's exact pin, so the guest's userspace and
# its kernel module cannot drift apart. The second is the Ollama package, built
# here against CUDA 12.9 with compute 6.1 in it, because CUDA 13 dropped Pascal
# and nixpkgs' default `ollama-cuda` is a CUDA 13.4 build.
{
  imports = [
    ./hardware-configuration.nix
    ./disk-config.nix
  ];

  networking.hostName = "ollama";

  system.stateVersion = "26.05";

  # OVMF boots systemd-boot from the ESP that disk-config.nix creates.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  services.openssh.enable = true;

  # Proxmox drives the guest through the agent (S106 passes --agent 1).
  services.qemuGuest.enable = true;

  # A real tailnet node, not an LXC: this is the one place the LXC host and this
  # one differ in the tailscale module's options.
  extra-services.tailscale.enable = true;
  extra-services.host-checkin.enable = true;

  # Rebuilds run on the builder, not in the VM; the CUDA closure is too large
  # for the guest's disk and RAM (bifrost and the nixbooks do the same).
  extra-services.auto-upgrade = {
    enable = true;
    buildHost = "root@nix-fury";
  };

  # Pin the kernel series the hand-pinned driver module is proven against
  # (S102: 6.18.60). Without it an auto-upgrade could move the kernel under
  # 580.196.11 and rebuild the module against an untested version.
  boot.kernelPackages = pkgs.linuxPackages_6_18;

  # ---------------------------------------------------------------- GPU ------
  #
  # Pascal needs the proprietary kernel module: the open module does not support
  # this generation at all, so `open = false` is a property of the card, not a
  # preference.
  hardware.nvidia = {
    open = false;
    # mkDriver rather than a nixpkgs branch: the locked 26.05 `legacy_580` is
    # 580.178.04, and S03/S05 pinned 580.196.11 for both halves of the driver.
    # The hash is S05's, taken from NVIDIA's 580.196.11 `.run` archive.
    package = config.boot.kernelPackages.nvidiaPackages.mkDriver {
      version = "580.196.11";
      sha256_64bit = "sha256-/8mehS0xzA0B0kajU3TI/xgDW0rbMo6tTNBu+HjaxX4=";
      useSettings = false;
      # nvidia-persistenced has no 580.196.11 tag upstream; the newest 580
      # series source is 580.196.07. It is the standalone daemon, not a
      # driver library, so it runs against the same 580 branch.
      usePersistenced = true;
      persistencedVersion = "580.196.07";
      persistencedSha256 = "sha256-s7nI5BlnUwwPVoDjdete6B2wjDcoVgDd0UK9aZBrk00=";
    };
    # VMs do not need the settings panel and the card has no outputs.
    nvidiaSettings = false;
    modesetting.enable = false;
    # Keep GPU state initialised between clients (S105), so a specialist
    # swapping in or a runner restart does not pay a full GPU init.
    nvidiaPersistenced = true;
    # The P4 is Pascal: there is no GPU System Processor, so the GSP firmware is
    # not loaded and the driver's default (on for >= 555) has to be turned off.
    # Otherwise the module asserts, because a hand-pinned mkDriver extracts no
    # firmware output.
    gsp.enable = false;
  };

  # Selects the driver above. No X server is enabled; this is how the NixOS
  # nvidia module gets its hardware.graphics packages and kernel module.
  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.graphics.enable = true;

  # The driver tarball is unfree and nixpkgs asks for explicit acceptance before
  # it will evaluate an NVIDIA package. Same licence as every other NVIDIA host.
  nixpkgs.config.nvidia.acceptLicense = true;

  # -------------------------------------------------------------- Ollama -----
  #
  # The package is `ollamaCuda` above: the S06 build, CUDA 12.9, compute 6.1.
  services.ollama = {
    enable = true;
    package = ollamaCuda;
    host = "0.0.0.0";
    openFirewall = true;
  };

  # The context window and keep-alive the LXC binds today (D2). 8192 matches
  # what 113 is served with; 5m lets a specialist unload after its last use.
  # One slot and one loaded model keep the 8 GB P4 / 8 GB VM from stacking KV
  # allocations or silently evicting the resident model.
  services.ollama.environmentVariables = {
    OLLAMA_CONTEXT_LENGTH = "8192";
    OLLAMA_KEEP_ALIVE = "5m";
    OLLAMA_NUM_PARALLEL = "1";
    OLLAMA_MAX_LOADED_MODELS = "1";
  };

  # The nvidia kernel module is auto-loaded asynchronously by udev at boot. On
  # VM 124's first GPU boot ollama.service started one second before it
  # (22:06:26 vs 22:06:27). That loses the GPU twice: the CUDA library is not
  # there yet, and the unit runs with DevicePolicy=closed whose DeviceAllow=
  # names systemd resolves against /proc/devices when the unit's cgroup is
  # realized (before ExecStartPre), so a late module can leave the device
  # filter incomplete. Load the modules before the unit and wait for their
  # device nodes; fail loudly if they never appear.
  systemd.services.ollama = {
    wants = [ "modprobe@nvidia.service" "modprobe@nvidia_uvm.service" ];
    after = [ "modprobe@nvidia.service" "modprobe@nvidia_uvm.service" ];
    serviceConfig.ExecStartPre = [
      (pkgs.writeShellScript "ollama-wait-for-nvidia" ''
        for _ in $(seq 1 30); do
          if [ -e /dev/nvidia0 ] && [ -e /dev/nvidiactl ] && [ -e /dev/nvidia-uvm ]; then
            exit 0
          fi
          sleep 1
        done
        echo "ollama-wait-for-nvidia: /dev/nvidia* not present after 30s" >&2
        exit 1
      '')
    ];
  };

  # Keep the resident model (Gemma 4 E4B at 96K context) loaded. Ollama
  # has no native "resident" model: keep-alive applies to whatever is loaded,
  # so every five minutes this preloads the resident model with keep_alive=-1
  # when nothing else is loaded. It never evicts an in-use specialist and does
  # nothing until the model is present. The explicit num_ctx keeps it ready at
  # 96K; the VM's global OLLAMA_CONTEXT_LENGTH stays 8192 for other clients.
  systemd.services.ollama-resident = {
    description = "Preload the resident Ollama model when idle";
    after = [ "ollama.service" ];
    wants = [ "ollama.service" ];
    serviceConfig.Type = "oneshot";
    path = with pkgs; [ curl jq ];
    script = ''
      # Fail closed: if /api/ps cannot be read or parsed, do nothing rather
      # than assume the card is idle and risk evicting a loaded specialist.
      ps=$(curl -fsS --max-time 10 http://127.0.0.1:11434/api/ps) || exit 0
      loaded=$(printf '%s' "$ps" | jq -r '.models | length') || exit 0
      if [ "$loaded" = "0" ] && curl -fsS --max-time 10 http://127.0.0.1:11434/api/tags \
           | jq -e '.models[]? | select(.name == "gemma4:e4b")' >/dev/null 2>&1; then
        curl -fsS --max-time 120 http://127.0.0.1:11434/api/generate \
          -H 'Content-Type: application/json' \
          -d '{"model":"gemma4:e4b","keep_alive":-1,"options":{"num_ctx":98304}}' >/dev/null
      fi
    '';
  };

  systemd.timers.ollama-resident = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
  };

  # S113: daily driver/kernel/CUDA drift check. On failure the script posts to
  # the shared notifier; a passing run sends nothing.
  systemd.services.p4-drift-check = {
    description = "Check Tesla P4 NVIDIA driver, kernel, and Ollama CUDA drift";
    after = [ "sops-install-secrets.service" ];
    wants = [ "sops-install-secrets.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${p4DriftCheck}/bin/p4-drift-check";
    };
  };

  systemd.timers.p4-drift-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  # S113: the notifier reads these root-only files; secret values never enter
  # the Nix store or a command line.
  sops.secrets."hw-drift-gotify-token" = {
    owner = "root";
    group = "root";
    mode = "0400";
  };
  sops.secrets."hermes-webhook-hw-drift" = {
    owner = "root";
    group = "root";
    mode = "0400";
  };

  environment.systemPackages = [ hwDriftNotify p4DriftCheck ];

  services.open-webui = {
    enable = true;
    port = 3000;
    host = "0.0.0.0";
    environment = {
      OLLAMA_BASE_URL = "http://127.0.0.1:11434";
    };
  };

  # 11434 is opened by services.ollama.openFirewall above; 3000 is ours.
  networking.firewall.allowedTCPPorts = [ 3000 ];

  # Addressing is static because a q35 NIC's name cannot be predicted the way
  # pm-vm-home's ens18 could, so the NIC is matched by MAC (VM_MAC: the same
  # value S106's `qm create` sets on the virtio NIC).
  networking.useDHCP = false;
  networking.useNetworkd = true;
  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = "BC:24:11:0F:5A:24";
    address = [ "192.168.86.113/24" ];
    routes = [ { Gateway = "192.168.86.1"; } ];
    networkConfig = {
      DHCP = "no";
      IPv6AcceptRA = false;
    };
  };
}
