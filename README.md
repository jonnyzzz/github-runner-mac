# github-runner-mac

Your Apple Silicon Mac as GitHub Actions macOS runners. Every job gets a brand-new macOS
VM, which is deleted when the job ends; no job code ever runs on the Mac itself.
**Runner Octopus** 🐙, a menu bar app written in [Blood](https://blood-lang.org), is the
runner: launch it and your repositories' macOS jobs come here, quit it and they go back
to GitHub's Macs.

What it is for:

- **macOS CI on your own Mac.** While the app runs, it points the macOS jobs of the
  repositories you chose at this Mac; when it stops, they fall back to GitHub's `macos-15`.
  A workflow needs one line for that ([Use it from a workflow](#use-it-from-a-workflow)).
- **Signing and notarizing macOS apps** (planned). Your Developer ID and notary keys stay
  in this Mac's keychain and never enter a VM; the app signs what a job built, after you
  approve it ([Signing and notarization](#signing-and-notarization-planned)).
- **Only your runs.** Jobs run only for the GitHub users you allow, and external PRs only
  after you approve them ([Who can use the runner](#who-can-use-the-runner)).
- **Several repositories** share up to two VMs at a time, Apple's limit per Mac.

<p align="center">
  <img src="docs/runner-octopus.png" width="439" alt="Runner Octopus menu: runner on with 4 repositories and 2 VMs, macOS jobs of 4 repositories come here (MACOS_RUNNER), a redvig build running for 12 minutes, Recent builds, VM image, Stop runner, Settings, Open journal, Start at login">
</p>

## Quick start

You need an Apple Silicon Mac, [Tart](https://github.com/openai/tart), and the GitHub
CLI logged in (`gh auth login`); the app uses gh's token, so it never asks for one.

1. **Install Tart and softnet**, once, in Terminal (they need Homebrew and `sudo`; the
   app's menu shows ⚠️ with the command when one is missing):

   ```bash
   brew tap openai/tools && brew trust --formula openai/tools/softnet; brew install openai/tools/tart
   # Again after each `brew upgrade softnet`: softnet keeps job VMs off your LAN and VPN.
   sudo chown root "$(readlink -f "$(command -v softnet)")" && sudo chmod u+s "$(readlink -f "$(command -v softnet)")"
   ```

2. **Clone this repository and install the app** from the latest release ([Install](#install)).
   The app uses the checkout for its logs and for the scripts it pipes into VMs.
3. **VM image > Update image** in its menu builds the VM image: it downloads the macOS 15
   base image (~25 GB) the first time, installs the latest Actions runner and turns SSH off.
4. **VM image > Check a fresh VM** clones the image as a job would get it and checks it
   from inside: macOS, the runner, internet, disk space, SSH off, what the VM can reach,
   and the guard (below).
5. **Settings…** picks the VMs, the repositories and the users:

   <p align="center">
     <img src="docs/settings.png" width="480" alt="Runner Octopus Settings: 1 or 2 VMs, CPU, memory, disk, network, the repositories to serve, the allowed users">
   </p>

   - **Virtual machines:** 1 or 2 at a time, with one CPU, memory and disk setting for
     all, and the network (softnet or NAT).
   - **Repositories:** your GitHub repositories as checkboxes, or any `owner/name`.
   - **Allowed users:** whose runs may use this Mac.

   **Save** writes `~/Library/Application Support/Runner Octopus/settings.json`; the
   runner picks it up once its running jobs are done.
6. **Change `runs-on`** in your workflows, as below.

The token needs admin rights on each repository: classic `repo` scope, or fine-grained
"Administration: write", "Actions: read", "Commit statuses: write" and "Variables: write".
No secrets live in this repository.

## Use it from a workflow

Let the job run here while the runner is on, and on GitHub's Macs otherwise:

```yaml
jobs:
  build:
    runs-on: ${{ fromJSON(vars.MACOS_RUNNER || '"macos-15"') }}
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
      - run: sw_vers
```

While the runner is on, the app sets the repository variable `MACOS_RUNNER` to
`["self-hosted","macOS","ARM64","tart"]` in every repository it serves. When you stop the
runner, quit the app, or save new settings, it removes the variable, and new jobs go to
GitHub's `macos-15` again. It never changes a `MACOS_RUNNER` that someone else set, and the
menu shows how many repositories send their jobs here. Jobs that were already queued for
this Mac when it stopped wait for it to come back. If the Mac loses power or the app
crashes, the variable stays set, so new macOS jobs also queue for this Mac until the app
starts again, removes the variables of repositories it no longer serves, and serves the rest.

Why the variable: GitHub always gives a job that asks for one of its own labels, such as
`macos-15`, to its own Macs, even when a self-hosted runner with that label is online and
idle (tested on run 52937834819).

To always use this Mac, name its labels: `runs-on: [self-hosted, macOS, ARM64, tart]`. A
job must ask for the `tart` label, and all its labels must be among
`self-hosted, macOS, ARM64, tart`. In a matrix, put the label list in the matrix value, for
example `runner: [self-hosted, macOS, ARM64, tart]` with `runs-on: ${{ matrix.runner }}`.

The VM is `ghcr.io/cirruslabs/macos-sequoia-base`: **macOS 15**, like GitHub's `macos-15`
fallback (why not macOS 27: see
[Known differences](#known-differences-from-github-hosted-macos-runners)), with Apple Silicon,
4 CPUs, 16 GB and a 120 GB disk (about 85 GB free) by default; Homebrew,
git, gh, jq, Python and the Xcode **Command Line Tools**, but **no Xcode.app** (see
[Known differences](#known-differences-from-github-hosted-macos-runners)).

## Signing and notarization (planned)

Not built yet. The design, so that a job never holds a key:

- **The keys stay on the host.** The Developer ID identity is in this Mac's keychain, and
  the notarization credentials are a `xcrun notarytool store-credentials` profile there.
  Nothing secret is passed to a VM, so job code cannot steal it.
- **The host signs what a job built.** A job leaves its `.app`, `.pkg` or `.dmg` in the VM
  and waits. The app copies it out, signs it (`codesign --options runtime --timestamp`),
  notarizes and staples it, and puts the result back into the VM for the job to upload.
- **You approve every signature.** The risk left is a job getting arbitrary code signed
  under your name, so each request asks you first: the repository, run, tag or commit,
  who started it, the file names and their SHA-256. Nothing is signed without a click,
  and an unanswered request times out.

## How it works

**The app is the runner.** Start *Runner Octopus* and the runner runs; quit it and the
runner stops. There is no service to install and no LaunchAgent: the app starts its
dispatcher as its own child process, and "Start at login" is an ordinary login item.

```
        GitHub (your repositories)                            this Mac (host)
  ┌──────────────────────────────────┐                  ┌─────────────────────────────────────────┐
  │ job: runs-on MACOS_RUNNER        │  poll: queued    │ Runner Octopus.app (menu bar)           │
  │   = [self-hosted, macOS, ARM64,  │  jobs, by job ID │  └ runner-octopus --serve  (dispatcher) │
  │      tart] while the app is on   │◄─────────────────┤     for each allowed queued job, if a   │
  │ run by you, or an external PR    │  single-use      │     VM slot is free (1 or 2):           │
  │ you approved                     │  runner config   │     └ runner-octopus --slot N REPO      │
  └──────────────▲───────────────────┘◄─────────────────┤        1. JIT config (one job only)     │
                 │ exactly one job                      │        2. tart clone golden → ghr-job-… │
  ┌──────────────┴───────────────────────────┐          │        3. tart run (headless)           │
  │ VM ghr-job-1-…  (macOS 15 guest)         │◄─────────┤        4. install + verify the guard    │
  │   the Actions runner lives only here     │          │        5. tart exec: runner, one job    │
  │   guard hook re-checks the run first     │          │        6. record the build, delete VM   │
  │   job steps run HERE, never on the host  │          │ golden VM gh-runner-golden: only cloned │
  └──────────────────────────────────────────┘          └─────────────────────────────────────────┘
```

The Actions runner is installed only in the golden VM image. The host never has one, so it
cannot run a job even by mistake: every job gets a fresh copy-on-write clone of the golden
VM, which is deleted when the job ends.

## Who can use the runner

Only runs triggered by the allowed users run here. External PRs run only after you
approve them. Four layers enforce this:

1. **GitHub's approval gate.** Each time it starts, the dispatcher sets each
   repository's fork-PR policy to *Require approval for all external contributors*. Until approved, a run sits
   in `action_required` and is never queued.
2. **The dispatcher** starts a VM only for a queued job that asks for `tart`, of a run that
   - was triggered (`triggering_actor`) by one of the allowed users, or
   - is a fork `pull_request` in a repository where the dispatcher has **verified** that
     "queued" means "approved by you". The policy is `all_external_contributors`, and
     everyone with write access is an allowed user. This is re-checked every 10
     minutes. Otherwise, fork PRs are not served.

   It never serves events that run privileged code on behalf of others
   (`pull_request_target`, `workflow_run`, `issue_comment`, …).
3. **The guard in the VM.** A single-use runner can be handed *any* queued job of its
   repository, so `guest/job-started-hook.sh` runs as the runner's job-started hook before
   the first step and re-checks the run. Before starting the runner, the slot verifies
   the hook's SHA-256 inside the VM and refuses to start on a mismatch. A refused job is
   *killed*: the runner processes die and the VM powers off, because a failing hook alone
   would still let `if: always()` steps run.
4. **The VM is disposable.** Even an allowed job can't change the golden image or the host.

Approve an external PR in its *Checks* tab or on the run page ("Approve and run").

## Security model

| Concern | What is done |
|---|---|
| Job code on the host | Never, and it can't: the Actions runner exists only in the VM image. The host runs only the app and `tart`; the scripts in `guest/` are piped into VMs and run there. Even the app is built and UI-tested in VMs. |
| Leftovers between jobs | Each job gets a fresh APFS clone of the golden VM, deleted afterwards. The VM namespace (`ghr-job-*`) is swept on start. |
| Runner credentials | Single-use JIT config. It reaches the guest over stdin and goes into `ACTIONS_RUNNER_INPUT_JITCONFIG` (not argv). Leftover registrations are deleted, including offline ones after a crash. |
| Signing keys | Never in a VM. Signing is planned on the host, with your approval for each request (see [Signing and notarization](#signing-and-notarization-planned)). |
| Repository variables | The app writes only `MACOS_RUNNER`, only in the repositories chosen in Settings, and removes only a value it set itself. |
| Host token | gh's, read at runtime. Used by the dispatcher (Blood's HTTP client, TLS by AWS-LC) and `gh`. Never passed to a VM, never logged. `logs/` is `chmod 700`. |
| Jobs lost mid-way | *Stop now* stops the runner inside the VM first, so GitHub shows the job as cancelled at once. If a VM dies outright, no runner is left to report, so the dispatcher cancels the workflow run and posts a commit status saying why (GitHub itself frees that job only after its own timeout). |
| macOS permissions | None beyond a login item: no LaunchAgent, no background item, no Keychain or screen access of its own. |
| VM ↔ VM / host | No shared folders, clipboard, audio or USB. SSH and Screen Sharing are disabled in the golden image, so one VM can't log into another with the image's `admin/admin`. Network: see below. |
| Runaway jobs | A VM ends after 10 minutes without a job and after 4 hours in all (constants in `apps/tray/slot.blood`); every `tart exec`/`stop` is bounded, and deletion is verified. |
| Golden image updates | *Update image* refreshes a *staging* clone (runner tarball checked against GitHub's SHA-256), validates it, and only then replaces the golden VM. |

The design was audited by Codex (OpenAI). Its findings were fixed in `32e218e` and
`ffdd4b8`, among them a hook that had been installed empty. *Check a fresh VM* now
covers the guard.

**Network: softnet (the default).** With NAT (Settings > Network), a job VM can reach whatever the
host can: services on the host (`192.168.64.1`), your LAN, and your **Tailscale/VPN
networks** (verified: the tailnet's DNS `100.100.100.100` answers from a job VM). The VM also
inherits the host's DNS search domain. Softnet limits VMs to the internet. It
blocks the private ranges, plus `SOFTNET_BLOCK` (default: Tailscale's `100.64.0.0/10` and
link-local). *Check a fresh VM* logs what a VM can reach. Softnet runs as root through its
setuid bit, which needs a one-time setup, repeated after every `brew upgrade softnet`:

```bash
sudo chown root "$(readlink -f "$(command -v softnet)")"
sudo chmod u+s  "$(readlink -f "$(command -v softnet)")"
```

In softnet mode, the dispatcher (its menu shows ⚠️ with the command) and the VM image
tasks refuse to start without it, and the check fails if a VM can reach Tailscale. On this Mac, a job VM
reaches the internet but not `192.168.64.1` or `100.100.100.100`.

## Runner Octopus (menu bar app)

<img src="apps/tray/icon/octopus.svg" width="48" align="left" alt="blood octopus">

A blood-red octopus in the menu bar, with a status dot in its corner. The dot has one
half per VM slot, or is whole with 1 VM:

| Dot segment | Meaning |
|---|---|
| green | that slot is building |
| gray | idle |
| red | idle, and the last build failed |
| hollow ring (whole dot) | the runner is off |

The menu shows:

- the runner's state, or ⚠️ and what to fix when it can't run;
- how many repositories send their macOS jobs here (`MACOS_RUNNER`);
- each **running build**: click it to open the job on GitHub;
- **Recent builds** (a submenu): click one to open its run;
- **VM image** (a submenu): the image size, the last check, *Check a fresh VM*, *Update
  image*, *Rebuild from the base image*;
- **Stop runner** / **Start runner**, **Start at login**, **Settings…**, **Open journal**,
  **Open logs folder**, **Quit**.

**Stopping or quitting with jobs running** asks first: *finish them* (no new jobs start;
the runner stops, or the app quits, once they are done) or *end them now*: the runner
inside each VM is stopped first, so it reports its job to GitHub as cancelled right away,
and then the VM is deleted. The app
remembers whether the runner was on: the next launch starts it again.

**Journal.** `logs/journal.log` records what the dispatcher did: the jobs it saw (by ID),
the VMs it started and deleted, the results, and the runs it cancelled. Each job's runner
output is in `logs/<vm>.runner.log`, and the build history in `logs/history.jsonl`.

### Install

```bash
mkdir -p /tmp/ro && cd /tmp/ro
curl -fsSLO https://github.com/jonnyzzz/github-runner-mac/releases/latest/download/runner-octopus.zip
curl -fsSLO https://github.com/jonnyzzz/github-runner-mac/releases/latest/download/runner-octopus.zip.sha256
shasum -a 256 -c runner-octopus.zip.sha256 && ditto -x -k runner-octopus.zip /tmp/ro
cd - && bin/install-app.sh "/tmp/ro/Runner Octopus.app"   # → ~/Applications, and starts it
```

The app finds this checkout (for `logs/` and the scripts in `guest/` that it pipes into
VMs) through the path `install-app.sh` saves.

### Inside the app

| File | What |
|---|---|
| `apps/tray/main.blood` | Menu bar icon, menu, dialogs, login item: AppKit through Blood's `pkg/objc` |
| `apps/tray/serve.blood` | The dispatcher (`runner-octopus --serve`) |
| `apps/tray/slot.blood` | One job (`runner-octopus --slot`): JIT config, clone, boot, guard, runner in the VM, history, cleanup |
| `apps/tray/github.blood` | GitHub REST client and the run and job filters (`pkg/http`, `tls.awslc`) |
| `apps/tray/control.blood` | How the app starts, drains and stops the dispatcher |
| `apps/tray/menu.blood` | What the menu and the status icon show (`runner-octopus --menu`, `--badge`) |
| `apps/tray/image.blood` | The VM image submenu (`runner-octopus --image update\|rebuild\|check`) |
| `apps/tray/settings.blood`, `settings_window.blood` | Settings and their window (Blood's `pkg/ui`) |

All packages come from the Blood project (anomalyco). The app and the dispatcher share
a few files in `logs/`: `serve.pid` and `serve.lock` (the running dispatcher), `drain`
(finish the jobs, then exit), `stop` (end them now), `serve.error` (why it can't run) and
`slot-N.*` (each slot's state, job link and stop request).

**Builds and releases.** The app is built only in a VM: the *tray app* workflow builds it
on this repository's own runner, runs its tests, and opens its menu in the VM as a UI test
(including the dispatcher's start, which reports that the CI VM has no Tart). It also
seeds a demo state (`apps/tray/demo/`) and takes the screenshots above. To release, push
a tag `vX.Y.Z`: the *release* workflow builds and tests the app in a fresh VM, and a
second job, also in a fresh VM and the only one with write access, verifies the zip's
SHA-256 and publishes it.

For development, `bin/dev-vm.sh start` boots a persistent dev VM with Blood, and
`bin/dev-vm.sh run 'apps/tray/build.sh'` builds the app there.

## Operations

| Task | How |
|---|---|
| What is it doing | The menu; *Open journal*; `runner-octopus --menu` prints the menu |
| Change repositories, users or VMs | Settings… (applied once running jobs finish) |
| Update the golden image (new runner) | VM image > Update image. It keeps the image's macOS: only *Rebuild from the base image* takes a new `BASE_IMAGE` (and a new disk size) |
| Which macOS do jobs get | VM image submenu: "Each job gets a fresh clone of macOS …", learned by every update, rebuild and check |
| Check the VM lifecycle and the guard | VM image > Check a fresh VM (steps in the journal, details in `logs/image.log`) |
| Check the repositories' approval policy | The journal: the dispatcher sets it on start, and logs which repositories it verified ("Fork PRs served") |

**If your image is macOS 27, rebuild it.** Between the macOS 27 switch (commit `d9b1c91`) and
v0.3.0, `main` built job images from macOS 27, whose local-name lookups stall 35 s (see
[Known differences](#known-differences-from-github-hosted-macos-runners)). *Update image* keeps
such an image on macOS 27. Use *VM image > Rebuild from the base image…* to go to macOS 15.
The menu warns when jobs get macOS 27, and *Check a fresh VM* fails on it.

At most 2 macOS VMs can run on one Mac, and that includes a running dev VM, which the
dispatcher counts.

## Known differences from GitHub-hosted macOS runners

- No Xcode.app, only the Command Line Tools. Add Xcode with a `macos-runner:<os>` or
  `macos-<os>-xcode:N` base image (much larger), or install it in `guest/refresh-guest.sh`.
- **Jobs run macOS 15, not macOS 27.** On macOS 27, from about a minute after boot, every
  lookup of a *local* name (the machine's hostname, a reverse lookup of `127.0.0.1`) by a
  binary built for macOS 27, which is all of Homebrew's, waits 35 s: macOS's Local Network
  Privacy holds it for a consent dialog that nobody in a VM can answer. Its log says
  `Local network access to query(...) policy 'pending'`. It happens on any network, and
  `/etc/hosts`, other DNS servers, a daemon, Terminal or SSH do not help; only root is
  exempt, and Apple offers no switch for it (tested 2026-12-31). It broke redvig's tests:
  Python's `HTTPServer` calls `socket.getfqdn()` when it starts.
- macOS 15 has a smaller one: looking up its own `<name>.local` waited 5 s for an mDNS
  answer. `guest/refresh-guest.sh` writes the name into `/etc/hosts`, so it takes 0.01 s.
  *Check a fresh VM* waits until the VM has been up for 90 s, then times such a lookup and
  fails at 5 s.
- The base image has only ~7 GB free. The disk setting (default 120 GB) grows the golden disk.
  `guest/refresh-guest.sh` grows the APFS container to fill it, and *Check a fresh VM*
  fails below 30 GB free. A full disk shows up as odd test failures: servers that "did not
  start", or empty downloads.
- The user is `admin`, with `/Users/runner` as a symlink to `/Users/admin`.

## Repository layout

| Path | What |
|---|---|
| `apps/tray/` | Runner Octopus (Blood): the app, its dispatcher, Settings, icon, `demo/` (screenshot state, VM only) |
| `guest/refresh-guest.sh` | Refreshes the golden VM, inside its staging clone |
| `guest/check-guest.sh` | *Check a fresh VM*, inside the fresh clone |
| `guest/job-started-hook.sh` | The guard inside each job VM |
| `bin/install-app.sh` | Install a built app into ~/Applications and start it |
| `bin/dev-vm.sh` | Persistent dev VM, used to build the app (development only) |
| `docs/` | The README screenshots, from the *tray app* workflow |
| `.github/workflows/` | `selftest.yml` (the runner), `tray.yml` (build + UI test of the app), `release.yml` |

On first start, the app imports its settings from a `config.env` in the checkout, if one
is there (what the shell scripts used before; git-ignored).

Built with [Tart](https://github.com/openai/tart) (FSL-1.1-ALv2: internal use is fine) and
[Cirrus Labs' macOS images](https://github.com/cirruslabs/macos-image-templates).
