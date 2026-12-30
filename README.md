# github-runner-mac

Ephemeral, VM-isolated GitHub Actions runners on an Apple Silicon Mac, with a
blood-octopus menu bar app to watch and control them.

- **Every job runs in a brand-new macOS VM** cloned from a golden snapshot. The VM is
  deleted when the job ends. No job code ever runs on the host.
- **Only your own runs, or external PRs you approved,** can reach the Mac.
- **Several repositories** share up to two VMs at a time, Apple's limit per Mac.
- **Runner Octopus** 🐙, a menu bar app written in [Blood](https://blood-lang.org), shows
  what the runner is doing and the recent builds, and turns the runner and its
  start-at-login on and off.

<p align="center">
  <img src="docs/runner-octopus.png" width="439" alt="Runner Octopus: the menu bar octopus with a half-green, half-gray dot, and its menu: runner on, 2 VMs, a redvig build running for 12 minutes, Stop runner, Start at login, Open logs folder, and the recent builds">
</p>

```
        GitHub (GITHUB_REPOS)                                 this Mac (host)
  ┌──────────────────────────────────┐  poll queued jobs  ┌────────────────────────────────────────┐
  │ job: runs-on [self-hosted,       │◄───────────────────┤ bin/dispatcher.sh   (launchd agent)    │
  │      macOS, tart]                │  generate-jitconfig│   for each allowed queued job,         │
  │ triggered by ALLOWED_ACTORS, or  │◄───────────────────┤   if a slot is free (max 2 VMs):       │
  │ an approved fork PR              │                    │   └ bin/run-once.sh SLOT REPO          │
  └──────────────▲───────────────────┘                    │       1. JIT config (single-use runner)│
                 │ exactly one job                        │       2. tart clone golden → ghr-job-… │
  ┌──────────────┴───────────────────────────┐            │       3. tart run --no-graphics        │
  │ VM ghr-job-1-…  (macOS 15 guest)         │◄───────────┤       4. install + verify guard hook   │
  │   job-started hook: re-checks the run,   │            │       5. tart exec: runner, one job    │
  │   kills + powers off the VM if refused   │            │       6. record build, delete VM       │
  │   job steps run HERE only                │            │ golden VM "gh-runner-golden": never    │
  └──────────────────────────────────────────┘            │ runs jobs, only cloned (APFS CoW)      │
                                                          │ Runner Octopus.app: menu bar, ctl.sh   │
                                                          └────────────────────────────────────────┘
```

## Use it from a workflow

```yaml
jobs:
  build:
    runs-on: [self-hosted, macOS, ARM64, tart]
    steps:
      - uses: actions/checkout@v7        # v7 also supports SHA-256 repositories
        with:
          persist-credentials: false
      - run: sw_vers
```

A job must ask for the `tart` label (`REQUIRED_LABEL`), and all its labels must be in
`RUNNER_LABELS`. In a matrix, put the label list in the matrix value, for example
`runner: [self-hosted, macOS, ARM64, tart]` with `runs-on: ${{ matrix.runner }}`.

The VM is `ghcr.io/cirruslabs/macos-sequoia-base`: **macOS 15**, like GitHub's `macos-15`.
It has Apple Silicon, 4 CPUs, 16 GB and a 120 GB disk with about 85 GB free; Homebrew, git,
gh, jq, Python and the Xcode **Command Line Tools**, but **no Xcode.app** (see *Known
differences*).

## Setup

```bash
cp config.env.example config.env     # GITHUB_REPOS, ALLOWED_ACTORS, RUNNER_COUNT …
bin/setup-host.sh                    # installs tart, pulls the image (~40 GB), builds the golden VM
# once (and after each softnet upgrade): softnet keeps VMs off your LAN/Tailscale
sudo chown root "$(readlink -f "$(command -v softnet)")" && sudo chmod u+s "$(readlink -f "$(command -v softnet)")"
bin/smoke-test.sh                    # clone → boot → checks inside the guest → delete (no GitHub)
bin/test-guard.sh                    # the in-VM guard allows/denies correctly, denial powers off
bin/protect-repos.sh                 # require approval for every external contributor's PR
bin/install-service.sh               # run the dispatcher under launchd (-u to uninstall)
```

`config.env` is git-ignored, and no secrets live in this repository. The GitHub token
comes from `gh auth token` at runtime, or from `GITHUB_TOKEN` in `config.env`. It needs
admin rights on each repository: classic `repo` scope, or fine-grained "Administration:
write" plus "Actions: read".

To serve another repository, add it to `GITHUB_REPOS`, run `bin/protect-repos.sh`, restart
the service, and switch its macOS jobs to the labels above.

## Who can use the runner

Only runs triggered by `ALLOWED_ACTORS` run here. External PRs run only after you
approve them. Four layers enforce this:

1. **GitHub's approval gate.** `bin/protect-repos.sh` sets each repository's fork-PR
   policy to *Require approval for all external contributors*. Until approved, a run sits
   in `action_required` and is never queued.
2. **The dispatcher** starts a VM only for a queued job that asks for `tart`, of a run that
   - was triggered (`triggering_actor`) by someone in `ALLOWED_ACTORS`, or
   - is a fork `pull_request` in a repository where the dispatcher has **verified** that
     "queued" means "approved by you". The policy is `all_external_contributors`, and
     everyone with write access is in `ALLOWED_ACTORS`. This is re-checked every 10
     minutes. Otherwise, fork PRs are not served.

   It never serves events that run privileged code on behalf of others
   (`pull_request_target`, `workflow_run`, `issue_comment`, …).
3. **The guard in the VM.** A single-use runner can be handed *any* queued job of its
   repository, so `guest/job-started-hook.sh` runs as the runner's job-started hook before
   the first step and re-checks the run. Before starting the runner, `run-once.sh` verifies
   the hook's SHA-256 inside the VM and refuses to start on a mismatch. A refused job is
   *killed*: the runner processes die and the VM powers off, because a failing hook alone
   would still let `if: always()` steps run.
4. **The VM is disposable.** Even an allowed job can't change the golden image or the host.

Approve an external PR in its *Checks* tab or on the run page ("Approve and run").

## Security model

| Concern | What is done |
|---|---|
| Job code on the host | Never. Jobs run in Tart VMs. The host runs only `bin/`, `tart`, `gh` and the tray app. Even the tray app is built and UI-tested in VMs. |
| Leftovers between jobs | Each job gets a fresh APFS clone of the golden VM, deleted afterwards. The VM namespace (`ghr-job-*`) is swept on start. |
| Runner credentials | Single-use JIT config. It reaches the guest over stdin and goes into `ACTIONS_RUNNER_INPUT_JITCONFIG` (not argv). Leftover registrations are deleted, including offline ones after a crash. |
| Host token | Used only by `gh` child processes. Never exported to the VM. `GH_DEBUG` is unset, so HTTP bodies are never logged. `logs/` is `chmod 700`. |
| VM ↔ VM / host | No shared folders, clipboard, audio or USB. SSH and Screen Sharing are disabled in the golden image, so one VM can't log into another with the image's `admin/admin`. Network: see below. |
| Runaway jobs | `IDLE_TIMEOUT` with no job, `JOB_TIMEOUT` overall, bounded `tart exec`/`stop`, and verified deletion. |
| Golden image updates | `bin/prepare-golden.sh` refreshes a *staging* clone (runner tarball checked against GitHub's SHA-256), validates it, and only then replaces the golden VM. |

The design was audited by Codex (OpenAI). Its findings were fixed in `32e218e` and
`ffdd4b8`, among them a hook that had been installed empty. `bin/test-guard.sh` now
covers the guard.

**Network: softnet (the default).** With `NET_MODE=nat`, a job VM can reach whatever the
host can: services on the host (`192.168.64.1`), your LAN, and your **Tailscale/VPN
networks** (verified: the tailnet's DNS `100.100.100.100` answers from a job VM). The VM also
inherits the host's DNS search domain. `NET_MODE=softnet` limits VMs to the internet. It
blocks the private ranges, plus `SOFTNET_BLOCK` (default: Tailscale's `100.64.0.0/10` and
link-local). `bin/smoke-test.sh` prints what a VM can reach. Softnet runs as root through its
setuid bit, which needs a one-time setup, repeated after every `brew upgrade softnet`:

```bash
sudo chown root "$(readlink -f "$(command -v softnet)")"
sudo chmod u+s  "$(readlink -f "$(command -v softnet)")"
```

In softnet mode, the dispatcher and `bin/smoke-test.sh` refuse to start without it, and
the smoke test fails if a VM can reach the host or Tailscale. On this Mac, a job VM
reaches the internet but not `192.168.64.1` or `100.100.100.100`.

## Runner Octopus (menu bar app)

<img src="apps/tray/icon/octopus.svg" width="48" align="left" alt="blood octopus">

A blood-red octopus in the menu bar, with a status dot in its corner. The dot has one
half per runner, or is whole with `RUNNER_COUNT=1`:

| Dot segment | Meaning |
|---|---|
| green | that runner is building |
| gray | idle |
| red | idle, and the last build failed |
| hollow ring (whole dot) | the runner service is off |

The menu shows the runner's state, the VM count and size (`RUNNER_COUNT`, `VM_CPU`,
`VM_MEMORY_MB`, `VM_DISK_GB`, `NET_MODE` in `config.env`) and each running job. It also
lists the last builds, which open the run on GitHub when you click them. From the menu
you can **start and stop the runner** and turn **Start at login** on and off (on by
default).

The app is written in Blood and calls AppKit through the Objective-C runtime
(`apps/tray/main.blood`). It holds no logic. Each time the menu opens, it renders what
`bin/ctl.sh menu` prints, and each click runs `bin/ctl.sh do TAG`. You can use `ctl.sh`
directly:

```bash
bin/ctl.sh status        # service and busy slots
bin/ctl.sh history 20    # recent builds (logs/history.jsonl)
bin/ctl.sh service on|off
bin/ctl.sh login on|off|status
```

**Build and install.** The app is built only in a VM: the *tray app* workflow builds it
on this repository's own runner and opens its menu in the VM as a UI test. It also
seeds a demo state (`apps/tray/demo/`) and takes the screenshot above, cropped to the
app's own windows. To install the latest release:

```bash
mkdir -p /tmp/ro && cd /tmp/ro
curl -fsSLO https://github.com/jonnyzzz/github-runner-mac/releases/latest/download/runner-octopus.zip
curl -fsSLO https://github.com/jonnyzzz/github-runner-mac/releases/latest/download/runner-octopus.zip.sha256
shasum -a 256 -c runner-octopus.zip.sha256 && ditto -x -k runner-octopus.zip /tmp/ro
cd - && bin/ctl.sh install-tray "/tmp/ro/Runner Octopus.app"   # → ~/Applications, starts at login
```

**Releases.** Push a tag `vX.Y.Z`. The *release* workflow builds and UI-tests the app on
this repository's own runner (a fresh VM, through the *tray app* workflow). A second
job, also in a fresh VM and the only one with write access, verifies the zip's SHA-256
and publishes the zip, its checksum and the menu screenshot as a GitHub release.

For local development, `bin/dev-vm.sh start` boots a persistent dev VM with Blood
installed and the repository shared read-only. `bin/dev-vm.sh run 'apps/tray/build.sh'`
builds the app there.

## Operations

| Task | Command |
|---|---|
| Service status / logs | `bin/ctl.sh status`, `logs/dispatcher.log`, `logs/<vm>.runner.log` |
| Restart after a config change | `bin/ctl.sh restart`: waits for running jobs, starts no new ones meanwhile (`launchctl kickstart -k` would kill them) |
| Update the golden image (new runner) | `bin/prepare-golden.sh` (`--rebuild` re-pulls the base image) |
| Check the VM lifecycle | `bin/smoke-test.sh`, `bin/test-guard.sh` |
| Check the repositories' approval policy | `bin/protect-repos.sh --check` |

The dispatcher is a LaunchAgent, so macOS lists it under System Settings > General >
Login Items > *Allow in the Background* (as a script by an unknown developer).
Switching it off there stops the runner at once and kills running jobs, like
`bin/ctl.sh service off`.

At most 2 macOS VMs can run on one Mac, and that includes a running dev VM, which the
dispatcher counts.

## Known differences from GitHub-hosted macOS runners

- No Xcode.app, only the Command Line Tools. Add Xcode with a `macos-runner:<os>` or
  `macos-<os>-xcode:N` base image (much larger), or install it in `guest/refresh-guest.sh`.
- **Why macOS 15 and not 27.** On the macOS 27 image, Homebrew's tools are built for
  macOS 27. In a VM, every lookup of a *local* name from such a binary stalls for 35 s:
  the machine's hostname, or a reverse lookup of `127.0.0.1`. Internet names resolve
  normally, and binaries built for older macOS (system Python, Node) are not affected. It
  broke redvig's tests: Python's `HTTPServer` calls `socket.getfqdn()` when it starts. The
  same suite passes on macOS 15 (31/31), whose Homebrew bottles are built for macOS 15.
- The base image has only ~7 GB free. `VM_DISK_GB` (default 120) grows the golden disk.
  `guest/refresh-guest.sh` grows the APFS container to fill it, and `bin/smoke-test.sh`
  fails below 30 GB free. A full disk shows up as odd test failures: servers that "did not
  start", or empty downloads.
- The user is `admin`, with `/Users/runner` as a symlink to `/Users/admin`.

## Repository layout

| Path | What |
|---|---|
| `bin/dispatcher.sh` | Service: polls repositories, starts job VMs |
| `bin/run-once.sh` | One job: JIT config, clone, boot, guard, runner, history, cleanup |
| `bin/prepare-golden.sh`, `guest/refresh-guest.sh` | Build or refresh the golden VM (the guest part runs inside it) |
| `guest/job-started-hook.sh` | The guard inside each job VM |
| `bin/ctl.sh` | Status, history, service and login control, the tray app's menu |
| `bin/protect-repos.sh` | Require approval for external contributors' PRs |
| `bin/smoke-test.sh`, `bin/test-guard.sh` | VM lifecycle and guard tests (no GitHub) |
| `bin/dev-vm.sh` | Persistent dev VM, used to build the tray app |
| `apps/tray/` | Runner Octopus (Blood), its icon, and `demo/` (screenshot state, VM only) |
| `docs/` | The README screenshot, from the *tray app* workflow |
| `.github/workflows/` | `selftest.yml` (the runner), `tray.yml` (build + UI test of the app), `release.yml` |

Built with [Tart](https://github.com/openai/tart) (FSL-1.1-ALv2: internal use is fine) and
[Cirrus Labs' macOS images](https://github.com/cirruslabs/macos-image-templates).
