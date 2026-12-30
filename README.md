# github-runner-mac

Ephemeral, VM-isolated GitHub Actions runners on an Apple Silicon Mac.

**Every job runs in a brand-new macOS VM cloned from a golden snapshot, and the VM is
deleted when the job ends.** No job code ever runs on the host. The host only runs
the orchestration in `bin/` (bash, `tart`, `gh`).

```
        GitHub (repos in GITHUB_REPOS)                       this Mac (host)
  ┌──────────────────────────────────┐  poll queued jobs  ┌────────────────────────────────────────┐
  │ job: runs-on [self-hosted,       │◄───────────────────┤ bin/dispatcher.sh   (launchd agent)    │
  │      macOS, tart]                │  generate-jitconfig│   for each matching queued job,        │
  │ triggered by ALLOWED_ACTORS, or  │◄───────────────────┤   if a slot is free (max 2):           │
  │ an approved fork PR              │                    │   └ bin/run-once.sh SLOT REPO          │
  └──────────────▲───────────────────┘                    │       1. JIT config (single-use runner)│
                 │ exactly one job                        │       2. tart clone golden → tart-N-…  │
  ┌──────────────┴───────────────────────────┐            │       3. tart run --no-graphics        │
  │ VM tart-1-20261230-…  (macOS 27 guest)   │◄───────────┤       4. tart exec: run.sh --jitconfig │
  │   job-started hook: re-checks the actor  │            │       5. tart stop + tart delete       │
  │   job steps run HERE only                │            │ golden VM "gh-runner-golden": never    │
  └──────────────────────────────────────────┘            │ runs jobs, only cloned (APFS CoW)      │
                                                          └────────────────────────────────────────┘
```

## Design (research notes)

| Concern | Choice | Why |
|---|---|---|
| Hypervisor | [Tart](https://github.com/openai/tart) v2.43 (`brew install openai/tools/tart`) | Native Virtualization.framework, OCI images, APFS copy-on-write `tart clone`, `tart exec` via a guest agent (no SSH keys/passwords on the host side). Formerly cirruslabs/tart, now under OpenAI. License FSL-1.1-ALv2: internal CI use is permitted, but you may not offer it as a competing commercial product. |
| Image | `ghcr.io/cirruslabs/macos-golden-gate-base:latest` (macOS 27, same as the host) | From Cirrus Labs' [packer templates](https://github.com/cirruslabs/macos-image-templates): auto-login `admin`, Homebrew, `gh`, the Actions runner in `~/actions-runner`, `tart-guest-agent`, and a `/Users/runner` symlink. Alternatives: `macos-tahoe-base`, `macos-runner:<os>` (several Xcodes, much larger), `macos-<os>-xcode:N`. |
| "Fresh from snapshot" | `tart clone golden → per-job VM`, deleted afterwards | The clone is an APFS clonefile: it takes seconds and uses almost no extra disk. Nothing a job writes survives it. |
| Runner registration | [JIT config](https://docs.github.com/en/rest/actions/self-hosted-runners) (`POST /repos/{repo}/actions/runners/generate-jitconfig`) | A single-use runner. No long-lived registration token goes into the VM. The config reaches the guest over stdin, so it never shows up in the host's `ps`. |
| Several repos, 2 VMs | Demand-driven dispatcher | A personal account can't own runners and a JIT runner serves one repo, so a pre-warmed pool can't cover several repos. The dispatcher polls the repos (every `POLL_INTERVAL` s) and starts a VM only for a queued job it is allowed to serve. A VM that gets no job within `IDLE_TIMEOUT` is destroyed. |
| Parallelism | `RUNNER_COUNT` = 1 or 2 | The macOS EULA and Virtualization.framework both cap a host at **2** concurrent macOS VMs. |
| Host exposure | No `--dir` shares, no clipboard, audio or USB; optional `NET_MODE=softnet` | With `softnet` the VM gets internet only and can't reach the host or the LAN. |
| Supervision | One launchd LaunchAgent, `KeepAlive` | VMs need the user's GUI session. On start, the dispatcher deletes leftover job VMs. |

Similar projects: [Tartelet](https://github.com/framna-dk/tartelet) (GUI app),
[Graftery](https://github.com/diranged/graftery), [sand](https://github.com/khoi/sand),
[Orchard](https://github.com/openai/orchard) (fleets). This repo is deliberately a few
shell scripts with no extra daemon to trust.

## Who can use the runner

Only runs triggered by `ALLOWED_ACTORS` run here. External PRs run only after a maintainer approves them. Three layers enforce this:

1. **GitHub gate:** `bin/protect-repos.sh` sets each repo's fork-PR policy to *Require approval
   for all external contributors*. An unapproved run stays in `action_required` and is never
   queued, so no runner can pick it up.
2. **Dispatcher:** it boots a VM only for queued runs whose `triggering_actor` is in
   `ALLOWED_ACTORS`, or for fork `pull_request` runs (which, given layer 1, a maintainer approved).
   It ignores `pull_request_target`, `issue_comment` and similar runs triggered by others.
3. **In-VM guard:** a JIT runner can be handed *any* queued job of its repo that matches its
   labels. `guest/job-started-hook.sh` runs as the runner's `ACTIONS_RUNNER_HOOK_JOB_STARTED`
   hook before the first step, and fails any job that layer 2 would not have allowed.

Run `bin/protect-repos.sh --check` to show the policy. Approve PRs in the PR's *Checks* tab
or the run page (“Approve and run”).

## Setup

```bash
cp config.env.example config.env     # GITHUB_REPOS, ALLOWED_ACTORS, RUNNER_COUNT …
bin/setup-host.sh                    # installs tart, pulls the image (~30 GB), builds the golden VM
bin/smoke-test.sh                    # clone → boot → run commands in the guest → delete (no GitHub)
bin/protect-repos.sh                 # require approval for external fork PRs
bin/install-service.sh               # run the dispatcher under launchd
bin/install-service.sh -u            # uninstall
```

`config.env` is git-ignored, and no secrets live in this repo. The token comes from
`gh auth token` at runtime, or from `GITHUB_TOKEN` in `config.env`. It needs admin on each repo:
classic `repo` scope, or fine-grained "Administration: write" plus "Actions: read".

Use it from a workflow:

```yaml
jobs:
  build:
    runs-on: [self-hosted, macOS, tart]
    steps:
      - uses: actions/checkout@v4
      - run: sw_vers
```

Every `runs-on` label of the job must be among `RUNNER_LABELS`. Jobs that use
`macos-latest` keep running on GitHub-hosted runners.

## Updating the golden image

```bash
bin/prepare-golden.sh            # boot the golden VM once, update the Actions runner inside it
bin/prepare-golden.sh --rebuild  # re-pull BASE_IMAGE (e.g. monthly) and rebuild the golden VM
```

To bake in more tools (Xcode, SDKs), add them to `guest/refresh-guest.sh`. It runs inside the
golden VM, so the image stays reproducible. Stop the service while the golden VM is being
changed (`bin/install-service.sh -u`).

## Security notes

- The repos are public. A trusted run can still execute third-party actions and dependencies.
  They run in a throwaway VM, but they share your network and see whatever secrets the
  workflow passes them.
- The guest credentials are the image defaults, `admin`/`admin`. With `NET_MODE=nat` the VM sits
  on a host-only NAT subnet (192.168.64.0/24) and can reach the host's listening services.
  Use `softnet` to block that; it needs a one-time privileged setup (`brew info openai/tools/softnet`,
  https://tart.run/faq/).
- Optionally shorten the DHCP lease when creating many VMs:
  `sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist bootpd -dict DHCPLeaseTimeSecs -int 600`

## Logs

`logs/dispatcher.log` (service), `logs/<vm>.tart.log` (hypervisor), `logs/<vm>.runner.log` (runner output from the guest).
