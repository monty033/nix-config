# ser2net bridge app for TrueNAS SCALE (custom app, docker-compose).
#
# Template for a later phase - nothing in this repo renders it yet. Two
# services from one image: each radio gets its own process so a wedged
# Z-Wave bridge can be restarted without dropping ZHA's socket. Both use the
# host network (the NAS LAN IP) and reach the sticks through the /dev bind
# mount plus cgroup rules for ttyACM (166) and ttyUSB (188) - no `devices:`
# entries, which would pin a major:minor at container-create time and defeat
# by-id re-resolution after a stick re-enumerates.
#
# Deployed through the TrueNAS API (app.create with a custom-compose config).
# The project name is set by the app name at create time, so there is no
# top-level `name:` key.
{ imageRef }:
''
services:
  ser2net-zigbee:
    image: ${imageRef}
    container_name: ser2net-zigbee
    command: ["-c", "/etc/ser2net/ser2net-zigbee.yaml"]
    network_mode: host
    restart: unless-stopped
    read_only: true
    tmpfs:
      - /run
      - /var/lock
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    device_cgroup_rules:
      - "c 166:* rmw"
      - "c 188:* rmw"
    volumes:
      - /dev:/dev:ro
  ser2net-zwave:
    image: ${imageRef}
    container_name: ser2net-zwave
    command: ["-c", "/etc/ser2net/ser2net-zwave.yaml"]
    network_mode: host
    restart: unless-stopped
    read_only: true
    tmpfs:
      - /run
      - /var/lock
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    device_cgroup_rules:
      - "c 166:* rmw"
      - "c 188:* rmw"
    volumes:
      - /dev:/dev:ro
''
