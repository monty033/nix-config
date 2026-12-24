#!/usr/bin/env python3
"""S113: guest-side Tesla P4 / NVIDIA driver / Ollama CUDA drift check."""

import json
import os
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path


def run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return subprocess.CompletedProcess(cmd, 127, "", str(exc))


def nvidia_query(nvidia_smi, field):
    result = run([nvidia_smi, "--query-gpu=" + field, "--format=csv,noheader"])
    if result.returncode != 0:
        return "unavailable"
    lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    return lines[0] if lines else "unavailable"


def main():
    expected_driver = os.environ.get("P4_EXPECTED") or os.environ["P4_DRIVER_VERSION"]
    expected_gpu = "Tesla P4"
    nvidia_smi = os.environ["NVIDIA_SMI"]
    journalctl = os.environ["JOURNALCTL"]
    host = os.environ["HW_DRIFT_HOST"]
    notify = os.environ["HW_DRIFT_NOTIFY"]

    driver_found = nvidia_query(nvidia_smi, "driver_version")
    gpu_found = nvidia_query(nvidia_smi, "name")
    kernel_found = os.uname().release

    kernels_dir = Path("/run/booted-system/kernel-modules/lib/modules")
    try:
        kernel_list = sorted(
            entry.name for entry in kernels_dir.iterdir() if entry.is_dir()
        )
    except OSError:
        kernel_list = []
    if len(kernel_list) == 1:
        kernel_expected = kernel_list[0]
    elif kernel_list:
        kernel_expected = ",".join(kernel_list)
    else:
        kernel_expected = "unavailable"

    try:
        modules = Path("/proc/modules").read_text(encoding="utf-8").splitlines()
        nvidia_module_found = (
            "loaded"
            if any(line.split() and line.split()[0] == "nvidia" for line in modules)
            else "absent"
        )
    except OSError:
        nvidia_module_found = "unreadable"

    log_result = run(
        [journalctl, "-b", "-u", "ollama.service", "--no-pager", "-o", "cat"]
    )
    if log_result.returncode == 0 and "library=CUDA" in log_result.stdout:
        ollama_cuda_found = "library=CUDA"
    else:
        ollama_cuda_found = "absent"

    expected = {
        "driver_version": expected_driver,
        "gpu_name": expected_gpu,
        "kernel_release": kernel_expected,
        "nvidia_module": "loaded",
        "ollama_startup": "library=CUDA",
    }
    found = {
        "driver_version": driver_found,
        "gpu_name": gpu_found,
        "kernel_release": kernel_found,
        "nvidia_module": nvidia_module_found,
        "ollama_startup": ollama_cuda_found,
    }
    checks = {
        "driver_version": driver_found == expected_driver,
        "gpu_name": gpu_found == expected_gpu,
        "kernel_release": (
            kernel_expected != "unavailable" and kernel_found == kernel_expected
        ),
        "nvidia_module": nvidia_module_found == "loaded",
        "ollama_startup": ollama_cuda_found == "library=CUDA",
    }
    failed = [name for name, ok in checks.items() if not ok]

    if not failed:
        print("p4-drift-check: ok", flush=True)
        return 0

    payload = {
        "source": "ollama-vm/driver",
        "host": host,
        "failed_checks": failed,
        "expected": expected,
        "found": found,
        "kernel_list": kernel_list,
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    print(
        "p4-drift-check: drift in " + ", ".join(failed),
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
                f"p4-drift-check: hw-drift-notify exited {result.returncode}",
                file=sys.stderr,
                flush=True,
            )
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(
            f"p4-drift-check: could not run hw-drift-notify: {exc}",
            file=sys.stderr,
            flush=True,
        )
    return 1


if __name__ == "__main__":
    sys.exit(main())
