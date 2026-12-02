# microsandbox workspaces

An [Orca](https://orca.dev) plugin that runs each workspace in its own
[microsandbox](https://github.com/superradcompany/microsandbox) microVM.
Create a workspace, pick **microsandbox (microVM)**, and Orca gets a fresh Linux
VM with the repository checked out, Docker inside, and Claude Code signed in.
Delete the workspace and the VM goes with it — your commits don't.

## About microsandbox

[microsandbox](https://github.com/superradcompany/microsandbox) (Apache-2.0)
runs OCI container images as lightweight virtual machines on
[libkrun](https://github.com/containers/libkrun): each sandbox has its own Linux
kernel instead of sharing the host's, but starts in seconds and is managed like a
container (`msb create`, `msb exec`, `msb stop`). It runs on macOS (Apple
Silicon) and on Linux with KVM, and adds per-sandbox network rules and host-side
secrets. It is still labelled beta.

## What you get

- **Isolation.** One microVM per workspace with its own kernel, disk and Docker
  Engine. Nothing runs on your Mac except `msb`. The VM never sees your checkout:
  it gets only the committed history (no untracked files such as `.env`, no
  `.git/config`, no stash), and credentials in an `https` remote URL are removed.
- **No Docker on the host.** The workspace image is built inside a temporary
  microVM and loaded into microsandbox.
- **Deny-by-default network.** The VM reaches only the hosts on an allowlist:
  a built-in list, plus the hosts you add on your machine (Setup, step 3). A
  repository cannot widen it.
- **The Claude token never enters the VM.** microsandbox holds it on the host and
  substitutes it only into requests to `api.anthropic.com`; the VM sees a
  placeholder.
- **Nothing lost on delete.** Before removing a VM, every branch and any
  uncommitted work (except git-ignored files) is copied into your local
  repository under `refs/orca-rescue/<sandbox>/`.

## Setup

Requires macOS on Apple Silicon (or Linux with KVM), Orca 1.4.246 or newer, and
a Claude subscription.

**1. Install microsandbox** and check the host:

```sh
brew install superradcompany/tap/microsandbox
msb doctor
```

`git` and `jq` must be on the PATH as well (both ship with current macOS).

**2. Store a Claude token** for the workspaces. Create a long-lived token in a
terminal (it opens a browser):

```sh
claude setup-token
```

Then save it — the input is hidden, paste the token and press Enter:

```sh
mkdir -p ~/.config/microsandbox-workspaces && chmod 700 ~/.config/microsandbox-workspaces
(umask 077; read -rs t && printf '%s\n' "$t" > ~/.config/microsandbox-workspaces/claude-token)
```

To rotate it, overwrite the file. Running workspaces pick it up on their next
start.

**3. Allow the hosts your projects need.** A workspace can reach only these
hosts (HTTPS, port 443), plus DNS:

| For | Hosts |
|---|---|
| Claude Code | `api.anthropic.com`, `claude.ai`, `downloads.claude.ai`, `console.anthropic.com`, `statsig.anthropic.com`, `storage.googleapis.com` |
| GitHub | `github.com`, `api.github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com` |
| Docker Hub | `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`, `production.cloudfront.docker.com`, `*.r2.cloudflarestorage.com` |
| Ubuntu packages | `archive.ubuntu.com`, `security.ubuntu.com`, `ports.ubuntu.com` |
| npm, PyPI, Go | `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`, `proxy.golang.org`, `sum.golang.org` |

Anything else is blocked: your Git server if it isn't GitHub, private package
registries, other container registries (`ghcr.io`, `quay.io`, ...), Maven,
crates.io, RubyGems, internal APIs. Add the hosts you need in
`~/.config/microsandbox-workspaces/settings.json`. Hosts at the top level apply
to every project. Hosts under `projects` apply to one repository, keyed by its
absolute path (as `pwd -P` prints it in the repository):

```json
{
  "allowNetwork": ["ghcr.io", "pkg-containers.githubusercontent.com"],
  "projects": {
    "/Users/me/src/my-project": {
      "allowNetwork": ["gitlab.example.com", "registry.example.com:5000", "198.51.100.0/24"]
    }
  }
}
```

An entry is a host (port 443), `host:port`, or a CIDR. Here `my-project` can
reach the built-in hosts, `ghcr.io` and `pkg-containers.githubusercontent.com`
(top level), and its own three entries. Every other project gets the built-in
hosts plus the top-level two. The rules are fixed when a workspace is created: after a change, create a new
workspace. A blocked request fails with `403` and `network_policy_denied`
(HTTP) or a connection error.

This file is on your machine on purpose: a repository's own settings file
cannot add hosts.

**4. Install the plugin** in Orca — from the plugin directory, or:

```sh
orca plugin install https://github.com/hijiri-sec/microsandbox-workspaces
```

Orca shows the recipe's commands for review before you enable it.

**5. Create a workspace** and choose **microsandbox (microVM)** under *Run on*.
The first one builds the workspace image, which takes a few minutes; later ones
start in seconds.

## Settings (optional)

Every key in the table below can be set at three levels. For each key the
highest level that sets it wins; keys it doesn't set come from the level below:

| Level | Where | Applies to | Use it for |
|---|---|---|---|
| 1. Global | Top level of `~/.config/microsandbox-workspaces/settings.json` | Every workspace on your machine | Your defaults: VM size, hosts all your projects need |
| 2. Repository | `.microsandbox-workspace.json` in the repository root | Everyone who uses the repository | What the project needs: `postCreate`, `env`, a bigger VM |
| 3. Project override | `projects."<repository path>"` in `settings.json` | One repository, on your machine only | Your exceptions for that repository |

Two exceptions:

- `allowNetwork` and `dnsRebindProtection` weaken the sandbox, so they count
  only in `settings.json` (levels 1 and 3). In a repository's file they are
  ignored, with a warning.
- `allowNetwork` lists add up instead of replacing each other: a workspace gets
  the built-in hosts, the global hosts, and its project's hosts.

Example. With this `settings.json`:

```json
{
  "cpus": 2,
  "memory": "4G",
  "allowNetwork": ["ghcr.io"],
  "projects": {
    "/Users/me/src/big-app": { "memory": "16G", "allowNetwork": ["gitlab.example.com"] }
  }
}
```

and this `.microsandbox-workspace.json` in `big-app`:

```json
{
  "cpus": 4,
  "env": { "NODE_ENV": "development" },
  "postCreate": "npm ci"
}
```

a `big-app` workspace gets 4 CPUs (repository), 16G memory (project override),
the `env` and `postCreate` (repository), and reaches the built-in hosts plus
`ghcr.io` and `gitlab.example.com`. A workspace for any other repository without
its own file gets 2 CPUs, 4G memory, and the built-in hosts plus `ghcr.io`.

Keys no level sets take the defaults in the table.

| Key | Default | Meaning |
|---|---|---|
| `cpus`, `memory` | `4`, `8G` | VM size |
| `rootDisk`, `dockerDisk` | `32G`, `30G` | Size of the VM's disk and of Docker's disk |
| `allowNetwork` | `[]` | Host file only. Hosts the VM may reach besides the built-in list (Setup, step 3) |
| `dnsRebindProtection` | `true` | Host file only. Set `false` if an allowed host resolves to a private address (e.g. over VPN) |
| `env` | `{}` | Environment variables for the workspace (not for secrets) |
| `postCreate` | — | Shell command run once in the new checkout, inside the VM |
| `image` | built-in | Your own OCI image instead of the built-in one. It needs a user `agent` (uid 1000) with `git`, `jq` and Claude Code |
| `portForwards` | `[]` | `[{localPort, remoteHost, remotePort, label?}]` shown in Orca's Ports panel |
| `relayGraceSeconds` | `10800` | How long Orca keeps a detached session alive (0, or 60–604800) |

A malformed file, an unknown key or a wrong value type stops the create with a
message naming the problem.

## How it works

1. **Create.** The recipe makes a bare copy of your repository's committed refs
   (branches, tags, `origin/*`, the commit Orca pinned) on your machine, mounts
   it read-only into a new microVM, clones it inside the VM, then deletes the
   copy. The clone is the workspace (Orca's `provisioned-root` mode): no copy
   over a slow file share, and no git credentials needed to create.
2. **Connect.** Orca connects over SSH through microsandbox's own host-side SSH
   server — no SSH daemon in the VM and no open port. The VM's host key is added
   to `~/.ssh/known_hosts`, where Orca's connection check looks for it.
3. **Set up.** Your git name and email are copied in, Claude Code's folder-trust
   prompt is pre-approved (so an agent Orca starts doesn't wait on a keypress),
   then `postCreate` runs.
4. **Sleep and wake.** Suspend stops the VM; resume starts it again with files,
   Docker data and the checkout intact.
5. **Delete.** Work is copied back (see above), then the VM is removed. Restore a
   rescued branch with
   `git branch <name> refs/orca-rescue/<sandbox>/<branch>`.

Files on your machine: `~/.config/microsandbox-workspaces/` holds the token,
`settings.json`, and the SSH key the plugin uses to reach its VMs. The workspace
image is `microsandbox-workspaces/base:<hash>-<yyyymm>` in `msb image ls`; its
build cache is the msb volume `microsandbox-workspaces-build-cache`.

The image is rebuilt with current packages and the current Claude Code when the
plugin's Dockerfile changes and on the first create of each month. Older images
are removed once no workspace uses them. Running workspaces keep their image.

## Limits

- microsandbox is beta.
- Network rules are fixed when a workspace is created; a new `allowNetwork`
  entry applies to new workspaces only.
- The allowlist limits where traffic goes, not what it carries. Code in the VM
  can still send data out through allowed services: DNS lookups (any resolver),
  GitHub, `storage.googleapis.com` and Cloudflare R2 accept uploads from anyone
  with an account. Treat the VM as able to leak what is inside it.
- Pushing from inside a VM needs credentials there; the plugin does not provide
  any. Commit inside, and push from the host after the rescue, or set up a
  credential yourself.
- Containers built inside the VM can reach only the allowlisted hosts too.

## License

[MIT](LICENSE)
