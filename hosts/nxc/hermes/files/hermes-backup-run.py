#!/usr/bin/env python3
"""Run the nightly Hermes restic backup and record how it went.

The backup used to run as a Hermes cron job: the agent opened a turn, ran the
script and reported the result into a chat thread. That made the one job which
protects everything else depend on the agent being healthy, so a dead gateway
stopped the backup and stopped the report of it. This runs from a systemd timer
instead. The failure alert is not duplicated here: hermes-host-watchdog reads the
record this script writes and pages the owner, so there is one alerting path and
the bot credential stays in exactly one place.

The record is /var/lib/hermes/.hermes/state/hermes-backup.json:
  ok, exit_code, started, finished, duration_seconds, snapshot, error

`error` names the cause of a failed run so the alert says more than the exit
code. A run that is stopped before it finishes still writes a record: the unit's
own timeout arrives as SIGTERM, and a killed process that records nothing would
only surface a day later as a stale backup.

Flags: --command to point at another script (used for tests), --state to
relocate the record, --tail-lines to change how much output is kept.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import signal
import subprocess
import sys
from collections import deque

BACKUP_SCRIPT = "/var/lib/hermes/backups/restic/run-backup.sh"
STATE = "/var/lib/hermes/.hermes/state/hermes-backup.json"
SNAPSHOT_ID = re.compile(r"snapshot ([0-9a-f]{8,64}) saved")
# A line naming a cause, and a line that only tells the reader what to do about
# it. restic ends a lock failure with "the `unlock` command can be used to remove
# stale locks", so the last error-shaped line is often advice rather than the
# reason, and an alert that quotes it says nothing about what went wrong.
CAUSE_LINE = re.compile(r"(?i)(\bfatal\b|\bunable to\b|\balready locked\b|\bcannot\b|"
                        r"\bcould not\b|\bdenied\b|\brefused\b|\bno such file\b|"
                        r"\bfailure\b|\bfailed\b|\berror\b)")
HINT_LINE = re.compile(r"(?i)(can be used to|you may want to|make sure that no other)")
# Advice that opens the line is advice whatever it mentions: "hint: if this error
# persists, run unlock" names an error yet explains nothing about this failure.
ADVICE_START = re.compile(r"(?i)^\s*(hint|note|tip|suggestion)\b")
ERROR_LIMIT = 400
SIGTERM_EXIT = 143


class Interrupted(Exception):
    """Raised from the signal handler so a stop still writes a record."""


def now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def run(command: str, tail_lines: int) -> tuple[int, list[str], str | None]:
    """Run the backup, echoing output to the journal.

    Returns the exit code, the tail of the output and the snapshot id. The
    snapshot is scanned over every line rather than the tail: the retention pass
    that follows it prints a table long enough to push the id out of the window.
    """
    tail: deque[str] = deque(maxlen=tail_lines)
    snapshot = None
    proc = subprocess.Popen(
        [command],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",   # a filename outside UTF-8 must not kill the run
        bufsize=1,
    )
    assert proc.stdout is not None
    try:
        for line in proc.stdout:
            line = line.rstrip("\n")
            print(line, flush=True)
            tail.append(line)
            match = SNAPSHOT_ID.search(line)
            if match:
                snapshot = match.group(1)
    except Interrupted:
        proc.kill()
        proc.wait()
        tail.append("terminated: signal 15 (unit timeout or stop)")
        return SIGTERM_EXIT, list(tail), snapshot
    return proc.wait(), list(tail), snapshot


def describe_failure(tail: list[str]) -> str | None:
    """The line that names the cause, or the least useless line there is.

    The tail is the end of the output, so the cause sits near the bottom: taking
    the first line returns whatever landed in the window, which for a multi-step
    script is usually a progress banner.

    The order matters. A line that opens with "Fatal:" is the strongest signal
    restic gives, so it wins wherever it appears. Otherwise a line carrying cause
    words is preferred, but not one that opens with advice: "hint: if this error
    persists, run unlock" contains "error" and explains nothing. Advice trailing
    a real cause ("error: index corrupt, you may want to run repair index") is
    still a cause line. If every line is advice, the last one is returned, since
    a hint about what to do is at least a starting point.
    """
    body = [line.strip() for line in tail
            if line.strip() and not line.strip().startswith("===")]
    if not body:
        return None

    fatal = [line for line in body if line.lower().startswith("fatal:")]
    if fatal:
        return fatal[-1][:ERROR_LIMIT]

    causes = [line for line in body
              if CAUSE_LINE.search(line) and not ADVICE_START.search(line)
              and not HINT_LINE.search(line)]
    if causes:
        return causes[-1][:ERROR_LIMIT]

    # A cause line that also carries advice, now that no cleaner one exists.
    causes = [line for line in body
              if CAUSE_LINE.search(line) and not ADVICE_START.search(line)]
    if causes:
        return causes[-1][:ERROR_LIMIT]

    plain = [line for line in body
             if not ADVICE_START.search(line) and not HINT_LINE.search(line)]
    return (plain or body)[-1][:ERROR_LIMIT]


def write_state(path: str, record: dict) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(record, handle, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", default=BACKUP_SCRIPT)
    parser.add_argument("--state", default=STATE)
    parser.add_argument("--tail-lines", type=int, default=15)
    args = parser.parse_args()

    def on_term(signum, frame):  # noqa: ARG001 - signature fixed by signal
        raise Interrupted()

    signal.signal(signal.SIGTERM, on_term)

    started = now()
    print(f"=== Hermes backup {started.isoformat(timespec='seconds')} ===", flush=True)
    print(f"Running: {args.command}", flush=True)

    rc = SIGTERM_EXIT
    tail: list[str] = []
    snapshot = None
    try:
        if os.path.isfile(args.command) and os.access(args.command, os.X_OK):
            try:
                rc, tail, snapshot = run(args.command, args.tail_lines)
            except OSError as exc:
                # Covers a failed exec and a failed write to our own stdout.
                rc, tail = 126, [f"backup run could not start or report: {exc}"]
        else:
            rc, tail = 127, [f"backup script not executable: {args.command}"]
            print(tail[0], file=sys.stderr, flush=True)
    except Interrupted:
        # The handler can also fire outside run()'s read loop: during Popen, or
        # on the wait for a child that already closed its output. The record has
        # to be written in every one of those windows, because a run that dies
        # without a record only surfaces as a stale backup a day later.
        rc = SIGTERM_EXIT
        tail = tail + ["terminated: signal 15 (unit timeout or stop)"]
    finally:
        # From here on the process should end normally on a signal rather than
        # raise inside the record write.
        signal.signal(signal.SIGTERM, signal.SIG_DFL)

    finished = now()
    record = {
        "started": started.isoformat(timespec="seconds"),
        "finished": finished.isoformat(timespec="seconds"),
        "duration_seconds": round((finished - started).total_seconds(), 1),
        "exit_code": rc,
        "ok": rc == 0,
        "snapshot": snapshot,
        "error": None if rc == 0 else describe_failure(tail),
        "command": args.command,
    }
    try:
        write_state(args.state, record)
    except OSError as exc:
        # A run that cannot record itself is invisible to the watchdog, so this
        # is reported ahead of the backup's own code and fails the unit.
        print(f"could not write backup record {args.state}: {exc}", file=sys.stderr)
        return rc or 3

    print(f"=== finished in {record['duration_seconds']}s with exit {rc} ===",
          flush=True)
    return rc


if __name__ == "__main__":
    sys.exit(main())
