{ config, pkgs, lib, ... }:

{
  options.extra-services.frigate.detector = {
    type = lib.mkOption {
      type = lib.types.enum [ "openvino" "cpu" "edgetpu" ];
      default = "cpu";
      description = "Frigate detector type.";
    };
    device = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Detector device; null renders no device line.";
    };
    # Frigate+ model id (the file name in /config/model_cache). Set it and the
    # edgetpu detector loads that model instead of its bundled MobileDet; the
    # model cache is a persistent volume, so the id only has to be downloaded
    # once. A cold cache needs network and PLUS_API_KEY in frigate-env at first
    # start, with no fallback to the bundled model, so keep model_cache backed up.
    plusModelId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Frigate+ model id for the edgetpu detector; null keeps the bundled model.";
    };
  };
  # Hardware video decoding is host-specific: set hwaccel (for example
  # preset-vaapi when an Intel iGPU or GVT-g vGPU is passed through) or leave
  # empty to decode in software.
  options.extra-services.frigate.hwaccel = lib.mkOption {
    type = lib.types.str;
    default = "";
    description = "Frigate hwaccel_args value; empty removes the line.";
  };
  # Both instances publish to the same broker, so each needs its own client id
  # or they disconnect each other in a loop.
  options.extra-services.frigate.mqttClientId = lib.mkOption {
    type = lib.types.str;
    description = "MQTT client id for this Frigate instance.";
  };
  # Firewall openings are scoped to this interface rather than opened globally,
  # so a second interface on the host (the camera-VLAN leg on the frigate VM)
  # accepts no connections. Defaults to the retired LXC's eth0.
  options.extra-services.frigate.networkInterface = lib.mkOption {
    type = lib.types.str;
    default = "eth0";
    description = "Interface the Frigate firewall openings apply to.";
  };

  config = {

    # OpenVINO is the only detector here that takes a device string, and the
    # template's model: block is an OpenVINO model path.
    assertions = [
      {
        assertion = config.extra-services.frigate.detector.type != "openvino"
          || config.extra-services.frigate.detector.device != null;
        message = "The openvino Frigate detector needs a device (for example GPU).";
      }
      {
        assertion = config.extra-services.frigate.detector.plusModelId == null
          || config.extra-services.frigate.detector.type == "edgetpu";
        message = "plusModelId is for the edgetpu Frigate detector only.";
      }
    ];

    systemd.tmpfiles.rules = [
      "d /mnt/media 0755 root root -"
      "d /var/lib/frigate/cache 0755 frigate frigate -"
      "d /var/lib/frigate/model_cache 0755 frigate frigate -"
      "d /media 0755 root root -"
      "L+ /media/frigate - - - - /var/lib/frigate"
      "d /run/frigate-snapshots 0755 root root -"
    ];

    extra-services.mount_media.enable = true;

    # Configure SOPS secrets for Frigate
    sops.secrets.frigate-env = {};

    # Go2RTC is now managed by the Frigate container

    # Enable Podman for running Frigate OCI container
    virtualisation.podman = {
      enable = true;
      # Required for containers to access host network
      defaultNetwork.settings.dns_enabled = true;
    };

    # Frigate NVR as OCI Container
    virtualisation.oci-containers = {
      backend = "podman";
      containers.frigate = {
        # 0.18 runs a one-way database migration on first start. The database is
        # /var/lib/frigate/frigate.db (WAL mode); take a consistent backup with
        # SQLite's online-backup API before the first boot of this generation.
        # Rolling back to 0.17.2 means stopping the container, restoring that
        # backup, and removing any stale -wal/-shm sidecars beside it.
        # Keep frigate-config.yml's version: key matching this image's config
        # version -- any 0.18.x reports 0.18-0.
        image = "ghcr.io/blakeblackshear/frigate:0.18.4";

        # Use host network mode for easier access to go2rtc
        extraOptions = [
          "--network=host"
          "--shm-size=256m"
          "--cap-add=CAP_PERFMON"  # Performance monitoring capability
          "--tmpfs=/tmp/cache:size=1G"  # Tmpfs for cache (reduces disk wear)
        ]
        # Only a host with the Intel GPU gets its render nodes and group IDs;
        # podman refuses to start a container whose --device path is missing.
        ++ lib.optionals config.hardware.intelGpu.enable [
          "--device=/dev/dri/renderD128:/dev/dri/renderD128"
          "--device=/dev/dri/card0:/dev/dri/card0"
          "--group-add=${toString config.hardware.intelGpu.renderGid}"
          "--group-add=${toString config.hardware.intelGpu.videoGid}"
        ]
        # Give the Coral Edge TPU to the container only on hosts configured
        # for Coral PCIe (hardware.coral.pcie.enable loads gasket and installs
        # the apex udev rule). Podman refuses a container whose --device path
        # is missing, so an unconfigured host must not get the flag. The node
        # is root:coral (MODE 0660); the container runs as root, which reaches
        # it by DAC override, so no group-add is needed today.
        ++ lib.optionals config.hardware.coral.pcie.enable [
          "--device=/dev/apex_0:/dev/apex_0"
        ];

        volumes = [
          "/var/lib/frigate:/var/lib/frigate"
          "/var/lib/frigate:/media/frigate"  # Backward compatibility for old database paths
          "/run/frigate-config:/config"
          "/var/lib/frigate/model_cache:/config/model_cache"
          "/etc/localtime:/etc/localtime:ro"  # Match host timezone
          "/run/frigate-snapshots:/run/frigate-snapshots:ro"  # Polled kiosk camera snapshots
        ];

        environment = {
          LIBVA_DRIVER_NAME = "iHD";
          FRIGATE_MQTT_PASSWORD = "\${FRIGATE_MQTT_PASSWORD}";
          FRIGATE_CAMERA_PASSWORD = "\${FRIGATE_CAMERA_PASSWORD}";
          FRIGATE_KIOSK_PASSWORD = "\${FRIGATE_KIOSK_PASSWORD}";
        };

        environmentFiles = [
          config.sops.secrets.frigate-env.path
        ];
      };
    };

    # Create runtime config directory and substitute secrets
    systemd.services.podman-frigate = {
      # Detector values for the config template (rendered like the secrets).
      environment.FRIGATE_DETECTOR_TYPE = config.extra-services.frigate.detector.type;
      environment.FRIGATE_HWACCEL = config.extra-services.frigate.hwaccel;
      environment.FRIGATE_MQTT_CLIENT_ID = config.extra-services.frigate.mqttClientId;
      environment.FRIGATE_DETECTOR_DEVICE =
        if config.extra-services.frigate.detector.device == null
        then ""
        else config.extra-services.frigate.detector.device;
      environment.FRIGATE_PLUS_MODEL_ID =
        if config.extra-services.frigate.detector.plusModelId == null
        then ""
        else config.extra-services.frigate.detector.plusModelId;
      preStart = ''
        # Create the runtime directories here as well. The tmpfiles-setup job
        # can be dropped when the boot transaction has an ordering cycle, and
        # podman then refuses to start on the missing snapshots bind source.
        mkdir -p /run/frigate-config /run/frigate-snapshots

        # Load environment variables without letting bash expand $ sequences
        # in the values (source/set -a would treat e.g. a literal "$4" in a
        # password as a positional parameter and silently truncate it)
        while IFS='=' read -r key value; do
          [ -z "$key" ] && continue
          case "$key" in \#*) continue ;; esac
          export "$key=$value"
        done < ${config.sops.secrets.frigate-env.path}

        # Escape sed metacharacters (\, /, &) in secret values so passwords
        # containing them don't corrupt or truncate the substitution
        escape_sed() {
          printf '%s' "$1" | ${pkgs.gnused}/bin/sed -e 's/[\/&\\]/\\&/g'
        }

        # Substitute environment variables in config
        ${pkgs.gnused}/bin/sed \
          -e "s/{FRIGATE_MQTT_PASSWORD}/$(escape_sed "$FRIGATE_MQTT_PASSWORD")/g" \
          -e "s/{FRIGATE_CAMERA_PASSWORD}/$(escape_sed "$FRIGATE_CAMERA_PASSWORD")/g" \
          -e "s/{FRIGATE_KIOSK_PASSWORD}/$(escape_sed "$FRIGATE_KIOSK_PASSWORD")/g" \
          -e "s/{FRIGATE_DETECTOR_TYPE}/$FRIGATE_DETECTOR_TYPE/g" \
          -e "s/{FRIGATE_MQTT_CLIENT_ID}/$(escape_sed "$FRIGATE_MQTT_CLIENT_ID")/g" \
          -e "s/{FRIGATE_DETECTOR_DEVICE}/$(escape_sed "$FRIGATE_DETECTOR_DEVICE")/g" \
          ${./frigate-config.yml} > /run/frigate-config/config.yml
        # A detector with no device (cpu) must not leave an empty device line.
        # Scoped to the detectors block so no other section is touched.
        ${pkgs.gnused}/bin/sed -i -e '/^detectors:/,/^[^ ]/{/^    device: $/d}' /run/frigate-config/config.yml
        # The template's model: block describes the OpenVINO model. A cpu or
        # edgetpu detector must use its own bundled tflite model and input size.
        if [ "$FRIGATE_DETECTOR_TYPE" != openvino ]; then
          ${pkgs.gnused}/bin/sed -i -e '/^model:/,/^[^ ]/{/^model:/d; /^  /d}' /run/frigate-config/config.yml
        fi
        # A Frigate+ model replaces the edgetpu detector's bundled model. The
        # id resolves through the persistent model_cache volume; Frigate
        # downloads it on first start using PLUS_API_KEY from frigate-env.
        if [ -n "$FRIGATE_PLUS_MODEL_ID" ]; then
          printf 'model:\n  path: plus://%s\n' "$FRIGATE_PLUS_MODEL_ID" >> /run/frigate-config/config.yml
        fi
        # hwaccel_args is host-specific; with no value the whole ffmpeg block is
        # removed (an empty ffmpeg: mapping parses as null and crashes Frigate's
        # ffmpeg path helper), which means software decoding.
        if [ -z "$FRIGATE_HWACCEL" ]; then
          ${pkgs.gnused}/bin/sed -i -e '/^ffmpeg:/,/^[^ ]/{/^ffmpeg:/d; /^  /d}' /run/frigate-config/config.yml
        else
          ${pkgs.gnused}/bin/sed -i -e "s|^  hwaccel_args: .*|  hwaccel_args: $(escape_sed "$FRIGATE_HWACCEL")|" /run/frigate-config/config.yml
        fi
      '';

      # Ensure network mounts and the bind mounts on them are available before
      # starting Frigate.
      requires = [
        "mnt-media.mount"
        "var-lib-frigate-recordings.mount"
        "var-lib-frigate-exports.mount"
      ];
      after = [
        "mnt-media.mount"
        "var-lib-frigate-recordings.mount"
        "var-lib-frigate-exports.mount"
      ];
    };

    # Poll the kitchen kiosk's snapshot endpoint and write it to a local file.
    # ffmpeg's image2/mjpeg demuxers can't reliably probe a fresh single-JPEG
    # HTTP response as a "stream" (no seeking, no re-fetch on loop), so we
    # fetch it ourselves and let frigate's ffmpeg read a local file instead,
    # which -loop 1 -f image2 handles natively.
    #
    # Keep this as one persistent service rather than a one-shot service driven
    # by a one-second timer. Five successful starts in systemd's default ten-
    # second window hit the start-rate limiter even when every fetch succeeds.
    systemd.services.frigate-kitchen-snapshot = {
      description = "Poll kitchen kiosk camera snapshot";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      startLimitIntervalSec = 10;
      startLimitBurst = 5;
      serviceConfig = {
        Type = "simple";
        Restart = "on-failure";
        RestartSec = "30s";
      };
      script = ''
        set -u

        while IFS='=' read -r key value; do
          [ -z "$key" ] && continue
          case "$key" in \#*) continue ;; esac
          export "$key=$value"
        done < ${config.sops.secrets.frigate-env.path}

        snapshot=/run/frigate-snapshots/kitchen.jpg
        temporary="$snapshot.tmp"
        mkdir -p /run/frigate-snapshots
        consecutive_failures=0

        # HTTP 200 is not a picture. A kiosk whose camera is unavailable answers
        # this request with its own HTML error page under a 200 status, so a
        # status-only check wrote a web page into the snapshot feed and starved
        # Frigate's decoder for ten hours without one warning. Require the JPEG
        # start-of-image marker before a good snapshot is replaced.
        is_jpeg() {
          [ "$(head -c 3 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "ffd8ff" ]
        }

        while :; do
          if ${pkgs.curl}/bin/curl \
            --fail --silent --show-error \
            --connect-timeout 3 --max-time 5 \
            "http://192.168.86.228:2323/?cmd=getCamshot&password=$FRIGATE_KIOSK_PASSWORD" \
            --output "$temporary" \
            && is_jpeg "$temporary" \
            && mv -f -- "$temporary" "$snapshot"; then
            if [ "$consecutive_failures" -gt 0 ]; then
              echo "Kitchen kiosk snapshot fetch recovered" >&2
            fi
            consecutive_failures=0
          else
            if [ -s "$temporary" ] && ! is_jpeg "$temporary" && [ "$consecutive_failures" -eq 0 ]; then
              echo "Kitchen kiosk snapshot response is not a JPEG; keeping the last good frame" >&2
            fi
            rm -f -- "$temporary"
            consecutive_failures=$((consecutive_failures + 1))
            echo "Kitchen kiosk snapshot fetch failed ($consecutive_failures consecutive failures)" >&2

            if [ "$consecutive_failures" -ge 5 ]; then
              rm -f -- "$snapshot"
              echo "Kitchen kiosk snapshot is stale; removed it so Frigate can surface input loss" >&2
              exit 1
            fi
          fi

          sleep 1
        done
      '';
    };

    # The container runs as root, but the tmpfiles rules that create its data
    # and model-cache directories name this user, and nothing declared it, so
    # tmpfiles failed with "Unknown user" and the container could not start.
    # The uid is pinned because dynamic allocation gave it the same id as
    # systemd-oom; 993 is free on both hosts, and existing data keeps its
    # current numeric ownership (the container does not depend on it).
    users.users.frigate = {
      isSystemUser = true;
      uid = 993;
      group = "frigate";
      home = "/var/lib/frigate";
      description = "Frigate NVR user";
    };
    users.groups.frigate = {};

    hardware.intelGpu = {
      enable = lib.mkDefault true;
      users = [ "frigate" ];
      videoAccess = true;
      videoProcessing = true;
    };

    # Keep the container's explicit device and group flags; the shared module
    # supplies the same host-specific numeric values declaratively.

    # Bind mount NFS recordings and exports to Frigate directories. _netdev
    # keeps these local bind mounts in the remote-fs transaction: their source
    # NFS mount waits for network-online.target, and ordering a local-fs mount
    # after that pulls local-fs.target into an ordering cycle with the network
    # targets, which makes systemd drop the tmpfiles-setup job at boot.
    fileSystems."/var/lib/frigate/recordings" = {
      device = "/mnt/media/frigate/recordings";
      fsType = "none";
      options = [ "bind" "_netdev" ];
    };

    fileSystems."/var/lib/frigate/exports" = {
      device = "/mnt/media/frigate/exports";
      fsType = "none";
      options = [ "bind" "_netdev" ];
    };


    # Mount tmpfs for cache (reduces SSD wear)
    fileSystems."/var/lib/frigate/cache" = {
      device = "tmpfs";
      fsType = "tmpfs";
      options = [ "size=1G" "mode=0755" ];
    };

    # Frigate container exposes port 5000 directly via --network=host

    # Open firewall ports for Frigate, on the LAN-facing interface only.
    networking.firewall.interfaces.${config.extra-services.frigate.networkInterface} = {
      allowedTCPPorts = [
        5000   # Web UI
        8554   # RTSP feeds
        8555   # WebRTC TCP
        1984   # Go2RTC API
        8971   # Additional Go2RTC port
      ];
      allowedUDPPorts = [
        8555   # WebRTC UDP
      ];
    };
  };
}
