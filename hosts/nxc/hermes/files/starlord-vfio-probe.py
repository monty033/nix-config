#!/usr/bin/env python3
"""S113: hermes-side read-only probe that Starlord keeps the P4 on vfio-pci."""

import json
import os
import shlex
import subprocess
import sys
from datetime import datetime, timezone

DEFAULT_BDF = "01:00.0"
VMID = "124"

REMOTE_SCRIPT = r"""
bdf="$1"
printf 'bdf_match=%s\n' "$(lspci -nn -d 10de: 2>/dev/null | awk '{print $1}' | paste -sd, -)"
printf 'lspci_driver=%s\n' "$(lspci -k -s "$bdf" 2>/dev/null | awk -F': ' '/Kernel driver in use:/{print $2; exit}')"
printf 'loaded_modules=%s\n' "$(lsmod 2>/dev/null | awk '$1=="nvidia"||$1=="nouveau"{print $1}' | paste -sd, -)"
printf 'nvidia_packages=%s\n' "$(dpkg -l 2>/dev/null | awk '/nvidia-(driver|kernel|smi)/{print $2}' | paste -sd, -)"
printf 'nvidia_sources=%s\n' "$(grep -RIl --include='*.list' --include='*.sources' -i nvidia /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null | paste -sd, -)"
printf 'hostpci0=%s\n' "$(qm config 124 2>/dev/null | awk -F': ' '$1=="hostpci0"{print $2; exit}')"
printf 'kernel_list=%s\n' "$(ls -1 /lib/modules 2>/dev/null | paste -sd, -)"
""".lstrip()


def parse_fields(output):
    fields = {}
    for line in output.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key] = value
    return fields


def main():
    ssh = os.environ["SSH"]
    notify = os.environ["HW_DRIFT_NOTIFY"]
    expected_bdf = os.environ.get("P4_BDF_EXPECTED") or DEFAULT_BDF

    ssh_ok = True
    output = ""
    try:
        result = subprocess.run(
            [
                ssh,
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=10",
                "-o",
                "StrictHostKeyChecking=yes",
                "root@starlord",
                "bash -s -- " + shlex.quote(expected_bdf),
            ],
            input=REMOTE_SCRIPT,
            capture_output=True,
            text=True,
            timeout=40,
        )
        output = result.stdout
        ssh_ok = result.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        ssh_ok = False

    fields = parse_fields(output) if ssh_ok else {}
    bdf_match = fields.get("bdf_match", "")
    vfio_driver = fields.get("lspci_driver", "")
    loaded_modules = fields.get("loaded_modules", "")
    nvidia_packages = fields.get("nvidia_packages", "")
    nvidia_sources = fields.get("nvidia_sources", "")
    hostpci0 = fields.get("hostpci0", "")
    kernel_list = [
        item for item in fields.get("kernel_list", "").split(",") if item
    ]

    expected = {
        "p4_bdf": expected_bdf,
        "vfio_driver": "vfio-pci",
        "host_nvidia_modules": "none",
        "nvidia_driver_packages": "none",
        "nvidia_apt_sources": "none",
        "vm_hostpci0": f"contains {DEFAULT_BDF}",
    }
    found = {
        "p4_bdf": bdf_match or "unavailable",
        "vfio_driver": vfio_driver or "unavailable",
        "host_nvidia_modules": loaded_modules or "none",
        "nvidia_driver_packages": nvidia_packages or "none",
        "nvidia_apt_sources": nvidia_sources or "none",
        "vm_hostpci0": hostpci0 or "absent",
    }

    if not ssh_ok:
        failed = ["starlord_ssh"]
    else:
        checks = {
            "vfio_binding": vfio_driver == "vfio-pci",
            "host_nvidia_modules": loaded_modules == "",
            "nvidia_driver_packages": nvidia_packages == "",
            "nvidia_apt_sources": nvidia_sources == "",
            "vm_hostpci0": DEFAULT_BDF in hostpci0,
        }
        failed = [name for name, ok in checks.items() if not ok]

    if not failed:
        print("starlord-vfio-probe: ok", flush=True)
        return 0

    payload = {
        "source": "starlord/vfio",
        "host": "starlord",
        "failed_checks": failed,
        "expected": expected,
        "found": found,
        "kernel_list": kernel_list,
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    print(
        "starlord-vfio-probe: drift in " + ", ".join(failed),
        file=sys.stderr,
        flush=True,
    )
    try:
        result = subprocess.run(
            [notify],
            input=json.dumps(payload),
            text=True,
            timeout=90,
        )
        if result.returncode != 0:
            print(
                f"starlord-vfio-probe: hw-drift-notify exited {result.returncode}",
                file=sys.stderr,
                flush=True,
            )
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(
            f"starlord-vfio-probe: could not run hw-drift-notify: {exc}",
            file=sys.stderr,
            flush=True,
        )
    return 1


if __name__ == "__main__":
    sys.exit(main())
