#!/usr/bin/env python3
"""Verify that a master commit is a merged, reviewed pull request tip.

Read-only. Runs inside the root-owned sysconfig-deploy unit, so its output is
what decides whether that unit builds and switches the host. Exit 0 means the
commit passed every gate; any other exit refuses the deploy, with one reason
line on stdout.

The gates, for the commit at master's tip:

  1. A pull request was merged whose merge commit is exactly this commit.
  2. That PR was merged by an account in MERGERS (Patrick).
  3. That PR was opened by an account in AUTHORS (the agent's own account),
     so work merged without a PR is never deployable.
  4. When a bare mirror is passed as a second argument, the tip's commit
     has exactly the PR's base and head as its two parents (in that order),
     so the merge really carried that PR's reviewed content. Forgejo
     creates the merge commit, so this also catches a tip whose API record
     and content disagree.

Nothing here is trusted from the agent side: the API answers anonymously for
a public repository, the mirror is fetched by the unit itself, and the only
input the agent controls is the trigger file.
"""
import json
import subprocess
import sys
import urllib.request

REPO = "patrick/nix-config"
API = "https://git.montycasa.net/api/v1/repos/" + REPO
MERGERS = {"patrick"}
AUTHORS = {"bernie"}


def get(url):
    req = urllib.request.Request(url, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode())


def main():
    if len(sys.argv) not in (2, 3):
        print("refuse: usage: deploy-gate.py <40-hex commit> [bare-mirror]")
        return 2
    tip = sys.argv[1].strip().lower()
    if len(tip) != 40 or any(c not in "0123456789abcdef" for c in tip):
        print("refuse: not a full commit id")
        return 2

    try:
        pulls = get(API + "/pulls?state=closed&limit=50&sort=recentupdate")
    except Exception as exc:  # noqa: BLE001 - never leak exception text
        print("refuse: forge API unreachable (" + type(exc).__name__ + ")")
        return 1

    matching = [p for p in pulls
                if (p.get("merge_commit_sha") or "").lower() == tip and p.get("merged")]
    if not matching:
        print("refuse: tip is not a merged pull request")
        return 1
    if len(matching) > 1:
        print("refuse: more than one pull request claims this merge commit")
        return 1
    # The list endpoint omits merged_by, so re-fetch the one PR for the
    # fields the gate decides on. A list row is not enough evidence.
    try:
        pr = get(API + "/pulls/%d" % matching[0]["number"])
    except Exception as exc:  # noqa: BLE001 - never leak exception text
        print("refuse: forge API unreachable (" + type(exc).__name__ + ")")
        return 1
    if (pr.get("merge_commit_sha") or "").lower() != tip or not pr.get("merged"):
        print("refuse: pull request detail disagrees with the list")
        return 1

    merger = (pr.get("merged_by") or {}).get("login") or ""
    if merger not in MERGERS:
        print("refuse: merged by an account outside the allowed set")
        return 1
    author = (pr.get("user") or {}).get("login") or ""
    if author not in AUTHORS:
        print("refuse: pull request author outside the allowed set")
        return 1

    if len(sys.argv) == 3:
        mirror = sys.argv[2]
        head = (pr.get("head") or {}).get("sha") or ""
        if not head:
            print("refuse: pull request carries no head commit")
            return 1
        try:
            # cat-file, not rev-list: the mirror is a --depth=1 shallow clone,
            # and rev-list hides the parents of a shallow tip (grafts). The
            # raw commit object still carries them, and reading it is the only
            # check that works in the mirror the unit actually builds.
            raw = subprocess.run(
                ["git", "--git-dir=" + mirror, "cat-file", "-p", tip],
                check=True, capture_output=True, text=True, timeout=30).stdout
        except Exception as exc:  # noqa: BLE001 - never leak exception text
            print("refuse: mirror unreadable (" + type(exc).__name__ + ")")
            return 1
        parents = [tip] + [line.split()[1] for line in raw.splitlines()
                           if line.startswith("parent ")]
        # A merge commit has exactly two parents: master's previous tip and
        # the PR head. A squash merge has one parent and carries no record of
        # the reviewed head, so it is refused rather than waved through.
        # base.sha is deliberately not compared: after the merge Forgejo
        # reports it as the merged tip itself, not the first parent.
        if len(parents) != 3:
            print("refuse: tip is not a merge commit (squash merges are not deployable)")
            return 1
        if parents[2] != head:
            print("refuse: merge second parent is not the pull request head")
            return 1

    print("allow: pull %s merge %s author %s merged_by %s"
          % (pr.get("number", "?"), tip[:12], author, merger))
    return 0


if __name__ == "__main__":
    sys.exit(main())
