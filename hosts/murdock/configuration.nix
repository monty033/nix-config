# ThinkPad T15 Gen 2 Configuration
# Intel i7-1185G7 (Tiger Lake) @ 3.0GHz, 24GB RAM, Intel Iris Xe Graphics
# Intel-only graphics (no discrete GPU), LUKS encryption, mobile use

{ config, lib, pkgs, inputs, ... }:

let
  pkgs-unstable = import inputs.nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config = pkgs.config;
  };
  pkgs-elegoo-compat = import inputs.nixpkgs-elegoo-compat {
    system = pkgs.stdenv.hostPlatform.system;
    config = { allowUnfree = true; };
  };
in
{
  nixpkgs.overlays = [
    (final: prev: {
      orca-slicer = prev.symlinkJoin {
        name = "orca-slicer-wrapped";
        paths = [ prev.orca-slicer ];
        buildInputs = [ prev.makeWrapper ];
        postBuild = ''
          wrapProgram $out/bin/orca-slicer \
            --prefix LD_LIBRARY_PATH : "${pkgs-unstable.pango}/lib"
        '';
      };
    })
  ];

  imports = [
    # ./hardware-configuration.nix  # Not needed - disko manages filesystems
    ./disk-config.nix
    ./wifi.nix
    ../../users/patrick/hosts/murdock
    ../../users/lina/hosts/murdock
    ../../secrets
  ];

  # Reuse Hermes' encrypted OpenCode environment file for the client wrapper.
  # SOPS materializes a Murdock-local copy readable only by Patrick.
  sops.secrets."opencode-server-env" = {
    owner = "patrick";
    mode = "0400";
  };

  extra-services.desktop.enable = true;
  extra-services.tailscale = {
    enable = true;
    roaming = true;
  };
  extra-services.pbs-home-dirs.enable = true;
  # extra-services.auto-upgrade is enabled by default in hosts/common; gate heavy
  # periodic jobs on AC power so they don't drain the battery after waking up.
  systemd.services.nixos-upgrade.unitConfig.ConditionACPower = true;
  systemd.services.proxmox-backup-homes.unitConfig.ConditionACPower = true;
  systemd.services."btrfs-scrub--".unitConfig.ConditionACPower = true;
  extra-services.host-checkin = {
    enable = true;
    checkInInterval = "daily";
    pullStates = true;
    stateFileDestination = "/home/patrick/nix-config";
  };

  boot = {
    loader = {
      systemd-boot = {
        enable = true;
        configurationLimit = 10;
        # Prevent editing kernel params (e.g. init=/bin/sh) from the boot menu.
        editor = false;
      };
      efi.canTouchEfiVariables = true;
    };

    kernelParams = [
      "quiet"
      "splash"
      "mem_sleep_default=deep"
      "intel_pstate=active"
      "i915.enable_fbc=1"
      "i915.enable_psr=1"
      # Verified on murdock via: sudo btrfs inspect-internal map-swapfile -r /swap/swapfile
      "resume_offset=533760"
    ];

    initrd.availableKernelModules = [
      "xhci_pci"
      "nvme"
      "usb_storage"
      "sd_mod"
      "rtsx_pci_sdmmc"
    ];

    # NOTE: iwlwifi/iwlmvm are deliberately NOT force-loaded here. Loading them
    # in the initrd or eagerly at stage-2 races the linux-firmware store mount:
    # the AX201 firmware (iwlwifi-QuZ-a0-hr-b0-77.ucode) lives in /nix/store and
    # isn't reachable that early, so the request fails with ENOENT and the kernel
    # never retries → no wlan interface. Letting PCI probing auto-load the module
    # after userspace/firmware is up makes wifi come up reliably.
    kernelModules = [ "kvm-intel" ];
    initrd.kernelModules = [ "i915" ];

    resumeDevice = "/dev/mapper/cryptroot";

    extraModprobeConfig = ''
      options i915 enable_guc=3
      options bluetooth disable_ertm=1

      # Suspend/resume reliability (mirrors tesseract; AX201 uses iwlwifi/iwlmvm).
      # power_save off avoids WiFi firmware/driver hangs across S3/S4 resume.
      options iwlwifi power_save=0
      options iwlmvm power_scheme=1
      # Keep btusb autosuspend off; autosuspend has been implicated in flaky resume.
      options btusb enable_autosuspend=0
    '';
  };

  networking = {
    hostName = "murdock";
    networkmanager = {
      enable = true;
      wifi = {
        powersave = false; # Disabled for reliable resume (matches tesseract).
        scanRandMacAddress = true;
      };
      unmanaged = [ ];
    };

    useDHCP = lib.mkDefault true;
    wireless.enable = lib.mkDefault false;

    firewall = {
      enable = true;
    };
  };

  hardware = {
    enableRedistributableFirmware = true;
    cpu.intel.updateMicrocode = true;

    graphics = {
      enable = true;
      enable32Bit = true;
      extraPackages = with pkgs; [
        intel-media-driver   # LIBVA_DRIVER_NAME=iHD (recommended for Iris Xe)
      ];
    };

    bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings = {
        General = {
          Experimental = false;
        };
        Policy = {
          AutoEnable = true;
        };
      };
    };

    trackpoint = {
      enable = true;
      emulateWheel = true;
      sensitivity = 220;
      speed = 97;
    };
  };

  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 25;
    priority = 100;
  };

  # Offload builds to nix-fury. Applies to `nix build` / `nixos-rebuild`
  # commands run locally on murdock — including cross-host builds like
  # `nix build .#nixosConfigurations.hermes.config.system.toplevel` and
  # `nixos-rebuild switch --target-host hermes`.
  nix.buildMachines = [{
    hostName = "nix-fury";
    protocol = "ssh-ng";
    systems = [ "x86_64-linux" ];
    maxJobs = 8;
    speedFactor = 4;
    supportedFeatures = [ "big-parallel" "nixos-test" "kvm" ];
  }];
  nix.distributedBuilds = true;
  nix.settings.builders-use-substitutes = true;

  services = {

    power-profiles-daemon.enable = true;

    fstrim.enable = true;

    btrfs.autoScrub = {
      enable = true;
      interval = "monthly";
      fileSystems = [ "/" ];
    };

    btrbk.instances.btrbk = {
      onCalendar = "hourly";
      settings = {
        timestamp_format = "long";
        snapshot_preserve_min = "latest";
        snapshot_preserve = "48h 7d 4w 6m";

        volume."/" = {
          snapshot_dir = ".snapshots";
          subvolume = ".";
        };

        volume."/home" = {
          snapshot_dir = ".snapshots";
          subvolume = ".";
        };
      };
    };

    # Verified USB ID from `lsusb` on T15 Gen 2: Synaptics fingerprint 06cb:00bd.
    # Keep autosuspend disabled for the fingerprint reader only (Bluetooth uses
    # kernel autosuspend so the xHCI controller can enter deeper C-states).
    udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="06cb", ATTR{idProduct}=="00bd", TEST=="power/control", ATTR{power/control}="on"
      ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="06cb", ATTR{idProduct}=="00bd", TEST=="power/autosuspend", ATTR{power/autosuspend}="-1"
    '';

    thermald.enable = true;

    fwupd.enable = true;

    logind.settings.Login = {
      HandleLidSwitch = "suspend-then-hibernate";
      HandleLidSwitchDocked = "ignore";
      HandleLidSwitchExternalPower = "suspend";
    };
  };

  systemd.sleep.settings.Sleep = {
    HibernateDelaySec = "20min";
  };

  systemd.tmpfiles.rules = [
    "d /.snapshots 0755 root root -"
    "d /home/.snapshots 0755 root root -"
  ];

  # Pre-sleep hook stops fprintd and bluetooth cleanly before sleep; post-resume
  # recovery runs asynchronously in fix-bluetooth-fprintd-resume.service so
  # systemd-sleep does not block wake for 6-16s.
  environment.etc."systemd/system-sleep/fix-bluetooth-fprintd".source = pkgs.writeShellScript "fix-bluetooth-fprintd-pre" ''
    set -eu
    systemctl_bin="${pkgs.systemd}/bin/systemctl"

    case "$1" in
      pre)
        "$systemctl_bin" stop fprintd.service || true
        "$systemctl_bin" stop bluetooth.service || true
        ;;
    esac
  '';

  systemd.services.fix-bluetooth-fprintd-resume = {
    description = "Recover Bluetooth and Synaptics fingerprint reader after sleep";
    wantedBy = [
      "suspend.target"
      "hibernate.target"
      "hybrid-sleep.target"
      "suspend-then-hibernate.target"
    ];
    after = [
      "suspend.target"
      "hibernate.target"
      "hybrid-sleep.target"
      "suspend-then-hibernate.target"
    ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "30s";
      ExecStart = pkgs.writeShellScript "fix-bluetooth-fprintd-post" ''
        set -eu

        sleep_bin="${pkgs.coreutils}/bin/sleep"
        timeout_bin="${pkgs.coreutils}/bin/timeout"
        mktemp_bin="${pkgs.coreutils}/bin/mktemp"
        mkfifo_bin="${pkgs.coreutils}/bin/mkfifo"
        rm_bin="${pkgs.coreutils}/bin/rm"
        grep_bin="${pkgs.gnugrep}/bin/grep"
        systemctl_bin="${pkgs.systemd}/bin/systemctl"
        fprintd_verify_bin="${pkgs.fprintd}/bin/fprintd-verify"
        pkill_bin="${pkgs.procps}/bin/pkill"

        find_usb_device() {
          wanted_vendor="$1"
          wanted_product="$2"

          for dev in /sys/bus/usb/devices/*; do
            [ -f "$dev/idVendor" ] || continue

            read -r vendor < "$dev/idVendor" || continue
            read -r product < "$dev/idProduct" || continue

            [ "$vendor" = "$wanted_vendor" ] || continue
            [ "$product" = "$wanted_product" ] || continue

            printf '%s\n' "''${dev##*/}"
            return 0
          done

          return 1
        }

        set_usb_power_policy() {
          dev="$1"
          dev_path="/sys/bus/usb/devices/$dev"

          [ -d "$dev_path" ] || return 0
          [ -w "$dev_path/power/control" ] && printf 'on\n' > "$dev_path/power/control" || true
          [ -w "$dev_path/power/autosuspend" ] && printf '%s\n' '-1' > "$dev_path/power/autosuspend" || true
        }

        # Drop any daemon carrying a stale claim from before sleep.
        "$systemctl_bin" stop fprintd.service || true

        # Let the xHCI controller finish re-initialising before touching devices.
        "$sleep_bin" 2

        # Bring Bluetooth back immediately rather than waiting on fingerprint recovery.
        "$systemctl_bin" reset-failed bluetooth.service fprintd.service 2>/dev/null || true
        "$systemctl_bin" start bluetooth.service || true

        fingerprint_usb_device="$(find_usb_device 06cb 00bd || true)"

        if [ -n "$fingerprint_usb_device" ]; then
          fingerprint_path="/sys/bus/usb/devices/$fingerprint_usb_device"

          # Deauthorising and reauthorising tears down and reprobes the USB
          # interfaces, clearing Synaptics protocol error 789 after resume.
          if [ -w "$fingerprint_path/authorized" ]; then
            if ! printf '0\n' > "$fingerprint_path/authorized"; then
              printf 'fix-bluetooth-fprintd: failed to deauthorize %s\n' "$fingerprint_usb_device" >&2
            fi
            "$sleep_bin" 1

            if ! printf '1\n' > "$fingerprint_path/authorized"; then
              printf 'fix-bluetooth-fprintd: failed to reauthorize %s\n' "$fingerprint_usb_device" >&2
            fi
            "$sleep_bin" 1
          fi

          set_usb_power_policy "$fingerprint_usb_device"

          # Absorb the first post-resume open (which can fail with error 789)
          # and stop fprintd-verify as soon as "Verify started!" appears instead
          # of waiting for the full 2s timeout to expire.
          warmup_user="patrick"
          warmup_attempt=0
          warmup_ready=0
          warmup_fifo="$("$mktemp_bin" -u)"
          trap '"$rm_bin" -f "$warmup_fifo"' EXIT
          "$mkfifo_bin" "$warmup_fifo"

          while [ "$warmup_attempt" -lt 4 ]; do
            "$systemctl_bin" stop fprintd.service >/dev/null 2>&1 || true
            "$timeout_bin" 2 "$fprintd_verify_bin" "$warmup_user" >"$warmup_fifo" 2>&1 &
            verify_pid=$!

            if "$grep_bin" -m1 -q "Verify started!" <"$warmup_fifo"; then
              kill "$verify_pid" 2>/dev/null || true
              wait "$verify_pid" 2>/dev/null || true
              warmup_ready=1
              break
            fi

            wait "$verify_pid" 2>/dev/null || true
            warmup_attempt=$((warmup_attempt + 1))
            "$sleep_bin" 1
          done

          if [ "$warmup_ready" -eq 1 ]; then
            # KDE's pre-sleep greeter keeps a PAM conversation tied to the old
            # fprintd D-Bus name owner. Restart it only when warm-up succeeded.
            "$pkill_bin" -KILL -f '^/[^ ]*/libexec/kscreenlocker_greet( |$)' >/dev/null 2>&1 || true
          else
            "$systemctl_bin" stop fprintd.service >/dev/null 2>&1 || true
            printf 'fix-bluetooth-fprintd: fingerprint warm-up failed after %s attempts\n' "$warmup_attempt" >&2
          fi
        fi
      '';
    };
  };

  security.tpm2 = {
    enable = true;
    pkcs11.enable = true;
    tctiEnvironment.enable = true;
  };

  boot.initrd.systemd.enable = true;

  systemd.settings.Manager = {
    DefaultTimeoutStopSec = "10s";
    RuntimeWatchdogSec = "0";
    RebootWatchdogSec = "10min";
  };

  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableUserSlices = true;
  };

  services.xserver = {
    enable = true;
    videoDrivers = [ "modesetting" ];

    xkb = {
      layout = "us";
      variant = "";
    };
  };

  services.displayManager.sddm = {
    enable = true;
    autoNumlock = true;
    # Run the greeter on Wayland to match the Plasma Wayland session. On 26.05
    # a Wayland session started under an X11 greeter can hang after login
    # (wallpaper shows, plasmashell never finishes). Aligning both avoids that.
    wayland.enable = true;
  };

  # Pin the Plasma Wayland session explicitly ("plasma" is the Wayland session
  # on 26.05); plasmax11 stays selectable in SDDM as a manual fallback if a
  # boot hangs.
  services.displayManager.defaultSession = "plasma";

  # Auto-unlock KWallet with the login password so it can't block session
  # startup with a prompt (a known Plasma-6 post-login hang cause).
  security.pam.services.sddm.kwallet.enable = true;

  services.libinput = {
    enable = true;
    touchpad = {
      naturalScrolling = true;
      tapping = true;
      disableWhileTyping = true;
      accelProfile = "adaptive";
    };
  };

  services.desktopManager.plasma6.enable = true;

  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };

  programs.appimage = {
    enable = true;
    binfmt = true;
  };

  services.printing = {
    enable = true;
    browsing = true;
  };

  # Canon imageCLASS MF650C Series (192.168.20.40, guest network). The printer advertises
  # AirPrint 2.1 / IPP Everywhere, so the queue is expressed driverless
  # (`model = everywhere`) and no vendor UFR II driver is installed.
  hardware.printers = {
    ensurePrinters = [
      {
        name = "Canon_MF650C";
        location = "Home";
        description = "Canon imageCLASS MF650C Series";
        deviceUri = "ipp://192.168.20.40/ipp/print";
        model = "everywhere";
      }
    ];
    ensureDefaultPrinter = "Canon_MF650C";
  };

  # Queue creation queries the printer over IPP. Run asynchronously (Type=simple)
  # without blocking multi-user.target on network-online.target, and retry if
  # murdock boots offline or before Tailscale brings up the subnet route.
  systemd.services.ensure-printers = {
    after = [
      "cups.service"
      "tailscaled.service"
    ];
    unitConfig = {
      StartLimitBurst = 5;
      StartLimitIntervalSec = "5min";
    };
    serviceConfig = {
      Type = lib.mkForce "simple";
      RemainAfterExit = lib.mkForce false;
      TimeoutStartSec = "15s";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    publish = {
      enable = true;
      workstation = true;
      addresses = true;
    };
  };

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
    };
  };

  services.fprintd.enable = true;

  environment.systemPackages = with pkgs; [
    (ansible.overridePythonAttrs (old: {
      propagatedBuildInputs = (old.propagatedBuildInputs or []) ++ [
        python3Packages.docker
      ];
    }))
    terraform
    sshpass
    vlc
    jq

    # ThinkPad tools
    lm_sensors
    powertop
    acpi
    tpm2-tools

    # Intel GPU tools
    intel-gpu-tools
    libva-utils

    # 3D printing
    orca-slicer
    (pkgs-elegoo-compat.callPackage ../../packages/elegoo-slicer.nix {})
  ];

  fonts.packages = with pkgs; [
    source-han-sans
    noto-fonts
  ];

  environment.variables = {
    LIBVA_DRIVER_NAME = "iHD";
  };

  i18n = {
    defaultLocale = "en_US.UTF-8";
    extraLocaleSettings = {
      LC_ADDRESS = "en_US.UTF-8";
      LC_IDENTIFICATION = "en_US.UTF-8";
      LC_MEASUREMENT = "en_US.UTF-8";
      LC_MONETARY = "en_US.UTF-8";
      LC_NAME = "en_US.UTF-8";
      LC_NUMERIC = "en_US.UTF-8";
      LC_PAPER = "en_US.UTF-8";
      LC_TELEPHONE = "en_US.UTF-8";
      LC_TIME = "en_US.UTF-8";
    };
  };

  system.stateVersion = "25.11";
}
