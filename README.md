# nix-config

Personal NixOS homelab configuration managing 40 flake configurations across Proxmox LXC containers, servers, laptops, templates, development systems, and installation images. The primary package set tracks NixOS 26.05, with additional unstable and pinned inputs where required.

## Prerequisites

- Nix with flakes enabled
- `just` for common local and remote operations
- Python 3 for the guarded PR workflow and its tests
- SOPS and an age key for editing encrypted secrets
- SSH and Tailscale access for remote builds and deployments
- Forgejo credentials configured through Git's credential helper for PR submission

## Structure

- [`flake.nix`](flake.nix) — entry point; inputs include home-manager, disko, sops-nix, plasma-manager, and Hermes Agent
- [`flake.lock`](flake.lock) — pinned input revisions; commits to PRs that bump inputs should call out the source/timestamp of the new commit
- `hosts/`
  - [`nxc/`](hosts/nxc) — Proxmox LXC containers (Jellyfin, Nextcloud, Forgejo, Paperless-NGX, Ollama, etc.); new containers are provisioned with [nxc-scripts](https://github.com/monty033/nxc-scripts)
    - `nxc/common/` — shared modules for LXC containers
  - [`phillymasters/`](hosts/phillymasters) — the Philly Masters pool: its Incus container (`phillymasters`), the two machines it moves between (`pm-vm-home`, `pm-vm-cloud`), and the pool setup they share (`common`)
  - [`nixbooks/`](hosts/nixbooks) — laptop configurations (ali-book, emma-book, cora-book)
  - individual servers such as [bifrost](hosts/bifrost), [tesseract](hosts/tesseract), and [yondu](hosts/yondu)
  - [`rescue/`](hosts/rescue), [`dev/`](hosts/dev) — installation image and development configurations
  - [`common/`](hosts/common) — shared host modules
- [`modules/`](modules) — reusable NixOS modules (auto-upgrade, Tailscale, Caddy proxy, mount helpers, host check-in)
- [`users/`](users) — home-manager user configurations (patrick, lina)
- [`ansible/`](ansible) — bootstrap playbooks for non-NixOS infrastructure
- [`secrets/`](secrets) — sops-nix encrypted secrets
- [`packages/`](packages) — custom package definitions
- [`scripts/`](scripts) — operational tooling, including the guarded `nix-pr` workflow
- [`tests/`](tests) — unit tests for repository tooling
- [`AGENT.md`](AGENT.md) — repository-specific guidance for automation agents
- [`justfile`](justfile) — task runner for common workflows

See [`host-states.md`](host-states.md) for the latest recorded operational snapshot. The flake remains authoritative for configured hosts.

## OpenCode v2 on Hermes

Hermes runs the pinned OpenCode v2 package (`2.4.4`) on its Tailscale address,
port `4096`. On Murdock, run `opencode-hermes` to launch the pinned TUI against
`http://hermes.skink-galaxy.ts.net:4096`; browser access uses
`https://opencode.montycasa.net` through Caddy TLS to the Hermes Tailscale
upstream. The local-proxy boundary is operator-confirmed LAN/Tailscale-only;
it was not independently live-verified.

On Hermes itself, `opencode-hermes` is built in `environment.systemPackages`: it
reads the server password from the `opencode-server-env` secret and passes
`--server` at the depth this CLI requires, and it refuses verbs that take no
`--server` at all (`service`, `mcp`, `plugin`, `acp`, `debug`, …) rather than
letting them silently fall back to a private server.
`~/.config/opencode/service.json` is rewritten to `{"disabled":true}` by a
tmpfiles rule at every activation: pointed at the unit's address, the CLI's
managed service bound the same port and crash-looped the unit. That is a reset,
not a guarantee — `opencode service set …` rewrites the file until the next
activation, which is why the wrapper refuses that verb. Note that Hermes'
wrapper and Murdock's have the same name but different jobs — Murdock's connects
by MagicDNS from the laptop.

`opencode-server.service` declaratively loads OpenChamber Claude (`@openchamber/opencode-claude` 1.3.7) and Goal (`opencode-goal-plugin` 1.2.0) from pinned Nix packages via `OPENCODE_CONFIG_CONTENT`. The Goal package is also in Murdock's profile: OpenCode v2 advertises its remote TUI component, and the local matching package makes that component available without a runtime npm fetch. Claude's Agent SDK integration requires the Claude Code CLI on the Hermes service PATH; authentication remains the user's normal Claude CLI state. Review Goal's `verify-cmd` configuration before use: it runs a command to verify goal completion.

Three agents are declared in the same config, on top of the untouched built-ins:
`orchestrator` (Opus, primary) plans and verifies; `worker` (DeepSeek Flash,
subagent) implements one bounded change; `scout` (Haiku, subagent) answers
read-only questions. `default_agent` is `build`, the direct-working agent, so a
session a person starts by hand is not handed orchestration rules they did not
ask for; a client that names no agent gets it, which covers the laptop TUI, the
web UI and raw API calls. Switch an individual session to `orchestrator` when the
team should run it — a session that already has an agent keeps it. The tier
dispatcher always passes an agent and only accepts `build` or `plan`, so the team
cannot be started through it yet.

A session also stores its own model, and selecting an agent does not change that
model; the agent's `model` only decides the first request of a session that has
not picked one. The config therefore sets a root `model` as well
(`claude-code/claude-opus-5-5[1m]`, the only Opus 5.5 id the Claude plugin
publishes, so it has to match the catalog exactly). That root value governs every
session without an agent model of its own — including a hand-started `build`
session from the TUI, the web UI or a raw API call, which now runs Opus 5.5 [1m]
by default rather than whatever was newest. Without it a fresh session landed on
the newest available model, which is how the orchestrator spent a day running on
DeepSeek while doing the work itself.

Restrictions use the `permission` object, keyed by tool name. The orchestrator
has `edit = "deny"`, and that one rule removes every tool that writes a file
because `write`, `patch` and `apply_patch` each assert the `edit` action on
their own execution path; it also has `execute = "deny"`, `webfetch = "deny"` and
`websearch = "deny"`, `shell` denied with an allowlist of `git status *`,
`git diff *`, `git log *` and `git show *`, and a `task` map that denies
everything except `scout` and `worker`, so the delegation tool stays but its menu
is those two and a call naming anything else is refused; the worker has
`task = "deny"` and therefore no delegation tool at all, which means a worker does
its own discovery instead of passing it on; the scout has `edit`, `shell`,
`execute`, `task`, `question` and `websearch` denied, and `webfetch` scoped to one
URL prefix — `http://192.168.86.137:8080/search*` allowed, every other URL denied
— so it works through read, glob, grep, skill and one scoped fetch route: fetching
SearXNG's JSON API, the same service the gateway already searches through. That
instance is configured in this repo with `search.formats = [ "html" "json" ]`, so
the endpoint answers JSON rather than depending on a default. `websearch` is
denied because no provider this build ships can work headless here — a keyed
provider with no key it can use set hung and never returned, and the review
session that tried it had to be interrupted. Shell and execute are denied too,
so this fetch is the scout's only way off the host. A redirect is matched
against the same rules as the URL the agent passed, so an allowed prefix that
302s to a denied host comes back denied. The scope limits where a delegated
session can fetch, not what leaves the host: SearXNG forwards the query to
upstream engines itself, and the local file `read` can reach is
`/run/secrets/agent-env`, which holds API keys and tokens — so the scout is not
containment of what it reads or repeats.
The keyed
object is what 2.4.4 enforces: it normalises into an ordered rule list (visible
in `opencode debug config`), `"*"`
sorts first, and the last matching rule wins, so the named allows must sort after
it. Adding a `permissions` list next to the keyed object drops the list — verified
with `opencode debug config` on a config carrying both — so the two shapes are not
interchangeable and only one of them runs. `task` is the name 2.4.4 accepts for
the delegation key; the enforced rule and the refusal say `subagent`, so a future
version dropping the alias would silently stop applying it — re-check the refusal
after any OpenCode upgrade. Per-agent prompts go in `prompt`, which reaches the
model as the agent's system prompt; text under `instructions` does not reach it on
this provider — a scout asked whether its text mentioned SearXNG's address
answered no, and yes once the same text sat under `prompt`, and that run then
found and used the endpoint from its prompt alone. The orchestrator and worker
still use `instructions`, so their text is probably dropped too — treat the
orchestrator's and worker's prompts as unexercised until that is fixed, and
changing what they see is its own change, not done here.

These are tool restrictions, not a sandbox. The orchestrator is a planner: it has
no edit tools and no shell beyond reading git, and no Code Mode, so a worker is
the only agent it can hand work to that has hands, which turns delegation from
advice the model can ignore into the cheap way to make progress. It is a
deterrent, not a wall: `--output=<file>` on an allowed `git diff` writes a file, a
repository that sets `diff.external` runs that program, `git log -p` runs textconv
filters by default, and `git diff` runs them with `--textconv` or
`diff.textconv=true`. Worker keeps the full shell (it builds and tests), and the
shell can write a file, so "cannot edit" means the edit tool is absent, not that
the filesystem is safe. The open hole is the credential: the service puts
`OPENCODE_SERVER_PASSWORD` in the environment and in
`/run/secrets/opencode-server-env`, so the worker already has it and the
orchestrator can read that file even with its shell gone. The worker can spend
it — it calls this server's own API and opens a `build` session, which has the
edit tools — and the orchestrator can still ask the worker to do that: with Code
Mode denied and `webfetch` and `websearch` denied, the orchestrator has no route
to spend the credential itself, but delegation is a route, so this remains a
hole. Closing it means a credential an ordinary child cannot read. Code Mode's
`execute` also exposes `tools.automation.*`, which `permission.task` does not
cover, so `execute` is denied on the orchestrator and the scout; the worker keeps
it, and that surface has not been evaluated here. Denying `execute` also removes
the Goal plugin's `goal_*` tools, which are Code Mode tools in this config, so a
goal does not belong on an orchestrator session. Scout's `read`
is still a read; its `webfetch` is scoped to the SearXNG search prefix and its
`websearch` is denied because no provider is configured. Scoping the URL does not
stop the query from leaving: SearXNG forwards it upstream, and with `read` on the
runtime env still available, a delegated search is a way to put a value from that
file into a query string — the same credential hole named above, one hop longer,
which is why it is stated here rather than left implied by "the scout has search".

The service PATH adds `bash`, `git`, `ripgrep`, `jq` and `nodejs` on top of what
NixOS already provides (coreutils, findutils, grep, sed), because without them a
delegated task could not run a repo's own tests. `nodejs` covers `npm run
test`/`check` once dependencies are installed; a fresh `npm ci` that compiles a
native module would also need `python3`, `make` and a C compiler, which are not
here yet. It also brings `npm` and `npx`, which download and run packages, so it is
more capability, not less. PATH is convenience, not a boundary: all of it is
reachable by absolute path from `/run/current-system/sw/bin`, and what keeps an
agent from switching the host is that `hermes` has no root.

The SOPS EnvironmentFile secret `opencode-server-env` must contain a
non-empty `OPENCODE_SERVER_PASSWORD=...` assignment; keep its value out of Nix
and the store. Rotating it requires updating that secret; sops-nix restarts
`opencode-server.service` when the rendered file changes.
`scripts/update-opencode-v2.sh VERSION` previews the package version and hash
diff only; it does not edit files. For rollback, revert the package
version/hash change and rebuild/switch through the normal reviewed deployment
workflow; do not change proxy or firewall rules as part of an OpenCode rollback.

## NookBridge settings

NookBridge settings can be declared inline in Nix or supplied as a separate
JSON file. Both forms produce the same root-owned,
`/etc/nookbridge/settings.json` payload and restart `nookd` when the content
changes. Configure exactly one source:

```nix
extra-services.nookbridge = {
  enable = true;
  settingsFile = null;
  settings = {
    defaults = {
      read = true;
      edit = true;
      create = false;
      delete = false;
    };
    overrides = [
      { notebooks = [ "Financial" ]; delete = false; }
      { notes = [ "private/**" ]; edit = false; }
    ];
  };
};
```

For a separate declarative JSON file, leave `settings` as `null` and set
`settingsFile` to a Nix path:

```nix
extra-services.nookbridge = {
  settings = null;
  settingsFile = ./nookbridge/settings.json;
};
```

The JSON file uses version `1` with `defaults` and `overrides` fields. It is
copied into the Nix store and installed as `root:root` mode `0640`; it is not a
runtime-editable file. Keep settings limited to non-secret permission policy:
Nix-store copies are readable to local users according to normal store
permissions. `nookd` validates either form fail-closed before it constructs the
Notesnook runtime. CLI-managed, non-Nix installations continue
to use their separate user settings file through `nookctl settings edit`.

## Common Commands

```bash
just nrs                     # switch the local running system
just nrs-r HOST              # switch a remote running system
just nrsb-r HOST             # build remotely, then switch the target
just nfc                     # run nix flake check
just secrets                 # edit sops-encrypted secrets
just rescue-build            # build rescue ISO
just ap HOST                 # run ansible playbook against a host
```

The `nrs`, `nrs-r`, and `nrsb-r` commands modify running systems. Verify the target host and rollback access before a production switch. Pull-request submission and deployment are separate operations: `scripts/nix-pr submit` does not build, switch, merge, or deploy a system.

## Guarded PR workflow

The repository-local `scripts/nix-pr` wrapper owns branch safety, validation receipts, commit-message checks, and verified Forgejo PR submission. It does not edit Nix, deploy systems, merge PRs, or depend on an LLM.

Start a new task from a clean checkout, then stage and validate one logical change group:

```bash
scripts/nix-pr start <slug>
# edit normally
git add <intended-files>
scripts/nix-pr check [--second-review-file /path/to/review.txt]
scripts/nix-pr commit --message-file /path/to/commit-message.txt
scripts/nix-pr submit --dry-run
scripts/nix-pr submit
```

Use `scripts/nix-pr status` as the first troubleshooting command. Use `--host NAME` for a shared Nix change when the affected host cannot be inferred from its path, or `--all-hosts` when every flake configuration must be built. Production Nix and systemd changes require a saved independent read-only review of the exact staged diff, passed through `--second-review-file`; documentation-only changes do not. Use the configured review route unless the task explicitly names another reviewer. If the required reviewer is unavailable, stop rather than silently substituting another model. The wrapper verifies the review artifact and records its digest; model selection belongs to the workflow guidance, not the wrapper.

Validation receipts are stored outside the repository under the user's XDG state directory. Run the test suite with:

```bash
python3 -m unittest discover -s tests -p 'test_*.py' -v
```

Commit messages must use imperative mood, omit trailing punctuation, and contain no `Co-Authored-By` or AI attribution. They must use this Markdown format so the PR description and future `git log` history remain useful:

```markdown
<scope>: <imperative summary>

## Summary

What changed and what result it provides.

## Why this matters

The problem, root cause, constraints, or design decision.

## Verification

- Exact parse, evaluation, build, test, or runtime checks

## Deployment / Post-merge checklist

Only when relevant: rebuilds, restarts, migrations, rollback steps, or
subscriber/user follow-up.
```

`## Summary` and `## Verification` must be populated. Substantive changes must provide at least 350 body characters. The wrapper validates this format before committing and again before submission.

## License

MIT — see [LICENSE](LICENSE).

## Acknowledgments

- [Sascha Koenig YouTube Playlist](https://www.youtube.com/playlist?list=PLCQqUlIAw2cCuc3gRV9jIBGHeekVyBUnC)
- [Sascha Koenig Repository](https://code.m3ta.dev/m3tam3re/nixcfg)
