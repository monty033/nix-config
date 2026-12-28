# ser2net bridge image for the HA USB offload.
#
# Built here in nix-config rather than hand-edited on the NAS, so the running
# container digest is reproducible: a config change is a new image with a new
# digest, and TrueNAS holds no hand-edited state that can drift.
#
# One image carries ser2net plus two baked configs (zigbee 6638, zwave 6639).
# Both connections are enabled now that the sticks live on the NAS; their
# by-id paths were verified on the NAS: usb-0658_0200-if00 -> /dev/ttyACM0
# (Z-Wave) and usb-dresden_elektronik_ingenieurtechnik_GmbH_ConBee_II_DE2441689-if00
# -> /dev/ttyACM1 (Zigbee). The compose app runs two services from the same
# image, each selecting its config with `command`.
#
# The accepter binds to one address, never 0.0.0.0: the bridge hands out raw
# radio access (Z-Wave can drive locks), so `listenAddress` is the NAS LAN IP.
# Access to 6638/6639 is restricted to the HA VM (192.168.86.100) by the
# TrueNAS POSTINIT nftables script (a drop rule for any other source).
{ pkgs, lib }:
let
  mkConnectionYaml = { name, listenAddress, port, placeholder, baud ? "115200n81", enable ? "off" }:
    pkgs.writeText "ser2net-${name}.yaml" ''
      %YAML 1.1
      ---
      connection: &${name}
        accepter: tcp,${listenAddress},${toString port}
        enable: ${enable}
        options:
          kickolduser: true
          max-connections: 1
        connector: serialdev,/dev/serial/by-id/${placeholder},${baud},local,nobreak
    '';
  zigbeeYaml = mkConnectionYaml {
    name = "zigbee";
    listenAddress = "192.168.86.99";
    port = 6638;
    placeholder = "usb-dresden_elektronik_ingenieurtechnik_GmbH_ConBee_II_DE2441689-if00";
    enable = "on";
  };
  zwaveYaml = mkConnectionYaml {
    name = "zwave";
    listenAddress = "192.168.86.99";
    port = 6639;
    placeholder = "usb-0658_0200-if00";
    enable = "on";
  };
in
pkgs.dockerTools.buildLayeredImage {
  # No tag: buildLayeredImage names the image after the derivation hash, so
  # two different configs never share a tag. After `docker load` on the NAS,
  # imageRef is that derivation-hash tag (ser2net-bridge:<hash>) - docker load
  # gives an image ID but no RepoDigest, so a sha256: digest reference only
  # works once the image is pushed to a registry (the Forgejo registry) and
  # pulled from there.
  name = "ser2net-bridge";
  contents = [ pkgs.ser2net ];
  config = {
    # No Cmd on purpose: a compose service that forgets `command` must fail
    # loudly (ser2net with no -c exits), not silently run the other radio's
    # config.
    Entrypoint = [ "${pkgs.ser2net}/bin/ser2net" "-d" "-u" ];
  };
  extraCommands = ''
    mkdir -p etc/ser2net
    cp ${zigbeeYaml} etc/ser2net/ser2net-zigbee.yaml
    cp ${zwaveYaml} etc/ser2net/ser2net-zwave.yaml
  '';
}
