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
  Engine. Nothing runs on your Mac except `msb`.
- **No Docker on the host.** The workspace image is built inside a temporary
  microVM and loaded into microsandbox.
- **Deny-by-default network.** The VM reaches only an allowlist: Anthropic,
  GitHub, Docker Hub, Ubuntu, npm, PyPI and the Go module proxy, plus whatever
  your project adds.
- **The Claude token never enters the VM.** microsandbox holds it on the host and
  substitutes it only into requests to `api.anthropic.com`; the VM sees a
  placeholder.
- **Nothing lost on delete.** Before removing a VM, every branch and any
  uncommitted work is copied into your local repository under
  `refs/orca-rescue/<sandbox>/`.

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

**3. Install the plugin** in Orca — from the plugin directory, or:

```sh
orca plugin install https://github.com/hijiri-sec/microsandbox-workspaces
```

Orca shows the recipe's commands for review before you enable it.

**4. Create a workspace** and choose **microsandbox (microVM)** under *Run on*.
The first one builds the workspace image, which takes a few minutes; later ones
start in seconds.

## Project settings (optional)

Put a `.microsandbox-workspace.json` in the repository root to change the
defaults for that project:

```json
{
  "cpus": 4,
  "memory": "8G",
  "allowNetwork": ["gitlab.example.com", "registry.example.com:5000"],
  "env": { "NODE_ENV": "development" },
  "postCreate": "npm ci"
}
```

| Key | Default | Meaning |
|---|---|---|
| `cpus`, `memory` | `4`, `8G` | VM size |
| `rootDisk`, `dockerDisk` | `32G`, `30G` | Size of the VM's disk and of Docker's disk |
| `allowNetwork` | `[]` | Extra hosts the VM may reach: `host` (port 443), `host:port`, or a CIDR |
| `env` | `{}` | Environment variables for the workspace (not for secrets) |
| `secrets` | `{}` | `{"NAME": ["host", ...]}`: host-side secrets, see below |
| `postCreate` | — | Shell command run once in the new checkout |
| `image` | built-in | Your own OCI image instead of the built-in one. It needs a user `agent` (uid 1000) with `git`, `jq` and Claude Code |
| `portForwards` | `[]` | `[{localPort, remoteHost, remotePort, label?}]` shown in Orca's Ports panel |
| `dnsRebindProtection` | `true` | Set `false` if an allowed host resolves to a private address (e.g. over VPN) |
| `relayGraceSeconds` | `10800` | How long Orca keeps a detached session alive (0, or 60–604800) |

### Project secrets

A secret works like the Claude token: the VM gets the variable `NAME` with a
placeholder in it, and microsandbox puts in the real value only in HTTPS
requests to the listed hosts. It replaces the placeholder in request headers,
and also inside `Authorization: Basic` credentials, so `docker login` works.
The repository names the secret and its hosts. The value stays on your machine:

```json
{
  "allowNetwork": ["registry.example.com"],
  "env": { "REGISTRY_USER": "robot$ci" },
  "secrets": { "REGISTRY_PASSWORD": ["registry.example.com"] }
}
```

```sh
mkdir -p ~/.config/microsandbox-workspaces/secrets
(umask 077; read -rs v && printf '%s\n' "$v" > ~/.config/microsandbox-workspaces/secrets/REGISTRY_PASSWORD)
```

Then, in the workspace:

```sh
printf '%s' "$REGISTRY_PASSWORD" | docker login registry.example.com -u "$REGISTRY_USER" --password-stdin
```

- A secret host must also be reachable, so put it in `allowNetwork` too.
- Create fails if a listed secret has no file. Like the Claude token, the value
  is read again at every start, so overwrite the file to rotate it.
- The file name is the variable name, and all projects share the directory.
- What the server sends back is not protected. A registry returns a
  short-lived bearer token for the real password, and the VM can see that
  token.
- Substitution needs HTTPS on port 443 (microsandbox intercepts TLS for those
  hosts). A plain-HTTP registry gets the placeholder.

## How it works

1. **Create.** The recipe boots a microVM, mounts your local checkout read-only,
   clones it inside the VM and checks out the workspace branch at the commit Orca
   pinned. That clone is the workspace (Orca's `provisioned-root` mode): no copy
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

Files on your machine: `~/.config/microsandbox-workspaces/` holds the token and
the SSH key the plugin uses to reach its VMs. The workspace image is
`microsandbox-workspaces/base:<hash>` in `msb image ls`; its build cache is the
msb volume `microsandbox-workspaces-build-cache`.

## Limits

- microsandbox is beta.
- Network rules are fixed when a workspace is created; a new `allowNetwork`
  entry applies to new workspaces only.
- Pushing from inside a VM needs credentials there; the plugin does not provide
  any. Commit inside, and push from the host after the rescue, or set up a
  credential yourself.
- Containers built inside the VM can reach only the allowlisted hosts too.

## License

[MIT](LICENSE)
