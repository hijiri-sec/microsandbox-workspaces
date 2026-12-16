# microsandbox workspaces

This [Orca](https://orca.dev) plugin runs each workspace in its own
[microsandbox](https://github.com/superradcompany/microsandbox) microVM.
Create a workspace and select **microsandbox (microVM)**. Orca then gets a new
Linux VM. The VM has the repository checkout, Docker, and a signed-in Claude
Code. When you delete the workspace, the plugin deletes the VM. Your commits
stay.

## About microsandbox

[microsandbox](https://github.com/superradcompany/microsandbox) (Apache-2.0)
runs OCI container images as small virtual machines on
[libkrun](https://github.com/containers/libkrun). Each sandbox has its own Linux
kernel and does not share the kernel of the host. A sandbox starts in seconds.
You manage it like a container (`msb create`, `msb exec`, `msb stop`).
microsandbox runs on macOS (Apple Silicon) and on Linux with KVM. It adds
network rules for each sandbox and keeps secrets on the host. It is a beta
release.

## What you get

- **Isolation.** Each workspace has one microVM with its own kernel, disk and
  Docker Engine. Only `msb` runs on your Mac. The VM does not see your checkout.
  It gets only the committed history: no untracked files such as `.env`, no
  `.git/config`, no stash. The plugin removes credentials from an `https`
  remote URL.
- **No Docker on the host.** A temporary microVM builds the workspace image.
  The plugin then loads the image into microsandbox.
- **Deny-by-default network.** The VM can reach only the hosts on an
  allowlist. The allowlist is a built-in list plus the hosts that you add on
  your machine (Setup, step 4). A repository cannot add hosts.
- **Tokens stay out of the VM.** microsandbox keeps the Claude token and the
  optional Git tokens on the host. It puts each token only into requests to
  its own hosts (`api.anthropic.com`, or the Git server of the token). The VM
  sees placeholders. To do this, microsandbox decrypts the HTTPS traffic to
  these hosts with its own CA. The VM trusts this CA, but containers in the VM
  do not. Thus HTTPS to all other allowed hosts is not decrypted, and
  `docker build` can download packages.
- **No lost work on delete.** Before the plugin removes a VM, it copies every
  branch and all uncommitted work into your local repository. The copies go
  under `refs/orca-rescue/<sandbox>/`. The plugin does not copy git-ignored
  files.

## Setup

You need:

- macOS on Apple Silicon, or Linux with KVM.
- Orca 1.4.246 or newer.
- A Claude subscription.

**1. Install microsandbox.** Then examine the host:

```sh
brew install superradcompany/tap/microsandbox
msb doctor
```

Make sure that `git` and `jq` are on the PATH. Current macOS includes both.

**2. Store a Claude token for the workspaces.** Create a long-lived token in a
terminal. The command opens a browser:

```sh
claude setup-token
```

Save the token with the commands below. The input does not show on the
screen. Paste the token and push Enter:

```sh
mkdir -p ~/.config/microsandbox-workspaces && chmod 700 ~/.config/microsandbox-workspaces
(umask 077; read -rs t && printf '%s\n' "$t" > ~/.config/microsandbox-workspaces/claude-token)
```

To change the token, write the new token into the file. Running workspaces
use the new token when they start the next time.

**3. Optional: store Git tokens.** Without a token, the VM cannot fetch from
a private repository or push. The environment check of Orca then reports that
it cannot reach `origin`, or that a dry-run push failed. With a token, `git
fetch` and `git push` to that Git server work in the VM. The VM gets only a
placeholder: microsandbox puts the real token into requests to that server.

Use one token for each Git server:

| Server | File in `~/.config/microsandbox-workspaces/` | Token | User name that git sends |
|---|---|---|---|
| GitHub | `github-token` | Fine-grained personal access token with *Contents: Read and write* | `x-access-token` |
| Other server, for example GitLab | `git-tokens/<host>`, for example `git-tokens/gitlab.example.com` | Personal access token with `read_repository` and `write_repository` | `oauth2` |

For GitHub, give the token access only to the repositories that you work on
(*Settings → Developer settings → Fine-grained tokens*). For GitLab, create
the token under *User settings → Access tokens*.

Save a token the same way as the Claude token:

```sh
(umask 077; read -rs t && printf '%s\n' "$t" > ~/.config/microsandbox-workspaces/github-token)
mkdir -p ~/.config/microsandbox-workspaces/git-tokens
(umask 077; read -rs t && printf '%s\n' "$t" > ~/.config/microsandbox-workspaces/git-tokens/gitlab.example.com)
```

The host of a token file goes on the allowlist automatically. You do not add
it in step 4.

Code in the VM can use a token for all actions that its permissions allow.
It cannot read the token. Thus keep the permissions small.

A token applies to workspaces that you create after you save it. If you
delete the file, workspaces that were created with that token do not start.
Remote URLs in the form `git@<host>:` work too: in the VM, git uses HTTPS for
them. A server that needs a user name other than `oauth2` is not supported.

**4. Allow the hosts that your projects need.** A workspace can reach only
these hosts (HTTPS, port 443), plus DNS:

| For | Hosts |
|---|---|
| Claude Code | `api.anthropic.com`, `claude.ai`, `downloads.claude.ai`, `console.anthropic.com`, `statsig.anthropic.com`, `storage.googleapis.com` |
| GitHub | `github.com`, `api.github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `raw.githubusercontent.com` |
| Docker Hub | `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`, `production.cloudfront.docker.com`, `*.r2.cloudflarestorage.com` |
| Ubuntu packages | `archive.ubuntu.com`, `security.ubuntu.com`, `ports.ubuntu.com` |
| npm, PyPI, Go | `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org`, `proxy.golang.org`, `sum.golang.org` |

The VM cannot reach other hosts. Examples:

- Your Git server, if it is not GitHub.
- Private package registries.
- Other container registries (`ghcr.io`, `quay.io`, ...).
- Maven, crates.io and RubyGems.
- Internal APIs.

Add the hosts that you need to `~/.config/microsandbox-workspaces/settings.json`:

- Hosts at the top level apply to all projects.
- Hosts under `projects` apply to one repository. The key is the absolute path
  of the repository, as `pwd -P` prints it in the repository.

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

An entry is a host (port 443), a `host:port`, or a CIDR. In this example,
`my-project` can reach these hosts:

- The built-in hosts.
- The two top-level hosts: `ghcr.io` and `pkg-containers.githubusercontent.com`.
- Its own three entries.

All other projects can reach the built-in hosts and the two top-level hosts.

The plugin sets the network rules when it creates a workspace. After you
change the hosts, create a new workspace. When the VM sends a request to a
blocked host, the request fails. An HTTP request gets `403` with
`network_policy_denied`. Other connections get a connection error.

This file is on your machine because a repository must not add hosts. The
settings file of a repository cannot add hosts.

**5. Install the plugin in Orca.** Use the plugin directory, or this command:

```sh
orca plugin install https://github.com/hijiri-sec/microsandbox-workspaces
```

Before you enable the plugin, Orca shows the commands of the recipe for your
review.

**6. Create a workspace.** Under *Run on*, select **microsandbox (microVM)**.
The first workspace builds the workspace image. This takes a few minutes.
After that, a workspace starts in seconds.

## Settings (optional)

You can set each key in the table below at three levels. For each key, the
highest level that sets the key wins. A key that a level does not set comes
from the level below:

| Level | Where | Applies to | Use it for |
|---|---|---|---|
| 1. Global | Top level of `~/.config/microsandbox-workspaces/settings.json` | All workspaces on your machine | Your defaults: VM size, hosts that all your projects need |
| 2. Repository | `.microsandbox-workspace.json` in the repository root | All users of the repository | What the project needs: `postCreate`, `env`, a larger VM |
| 3. Project override | `projects."<repository path>"` in `settings.json` | One repository, only on your machine | Your exceptions for that repository |

There are two exceptions:

- `allowNetwork`, `dnsRebindProtection`, `kubeconfig` and `secrets` make the
  sandbox less safe. Thus only `settings.json` can set them (levels 1 and 3). The
  plugin ignores them in the file of a repository and shows a warning.
- The `allowNetwork` lists of the levels add up. A level does not replace the
  list of a lower level. A workspace gets the built-in hosts, the global hosts,
  and the hosts of its project. `secrets` adds up in the same way. For a name
  that is at both levels, the project override wins.

Example. This is the `settings.json`:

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

This is the `.microsandbox-workspace.json` in `big-app`:

```json
{
  "cpus": 4,
  "env": { "NODE_ENV": "development" },
  "postCreate": "npm ci"
}
```

A `big-app` workspace gets these settings:

- 4 CPUs (repository).
- 16G memory (project override).
- The `env` and the `postCreate` (repository).
- The built-in hosts, plus `ghcr.io` and `gitlab.example.com`.

A workspace for a different repository without its own file gets 2 CPUs, 4G
memory, and the built-in hosts plus `ghcr.io`.

A key that no level sets gets the default value from this table:

| Key | Default | Meaning |
|---|---|---|
| `cpus`, `memory` | `4`, `8G` | The size of the VM |
| `rootDisk`, `dockerDisk` | `32G`, `30G` | The size of the VM disk and of the Docker disk |
| `allowNetwork` | `[]` | Only in `settings.json`. Hosts that the VM can reach in addition to the built-in list (Setup, step 4) |
| `dnsRebindProtection` | `true` | Only in `settings.json`. Set it to `false` if an allowed host has a private address, for example over a VPN |
| `env` | `{}` | Environment variables for the workspace. Do not put secrets here |
| `postCreate` | none | A shell command. It runs one time in the new checkout, in the VM |
| `image` | built-in | Your own OCI image, to use in place of the built-in image. The image needs a user `agent` (uid 1000) with `git`, `jq` and Claude Code |
| `dockerfile` | none | A Dockerfile that adds tools to the built-in image. See [Project tools](#project-tools). `image` wins over `dockerfile` |
| `kubeconfig` | none | Only in `settings.json`. A kubeconfig file that the VM gets as `~/.kube/config`. See [Kubernetes access](#kubernetes-access) |
| `secrets` | `{}` | Only in `settings.json`. `{"NAME": ["host", ...]}`: secrets that the VM can use only toward these hosts. See [Secrets](#secrets) |
| `portForwards` | `[]` | `[{localPort, remoteHost, remotePort, label?}]`. Orca shows them in its Ports panel |
| `relayGraceSeconds` | `10800` | How long Orca keeps a detached session alive: 0, or 60 to 604800 |

The create stops if a file has incorrect JSON, an unknown key, or a value of
the wrong type. The message names the problem.

### Project tools

The built-in image has no language tools. To add tools for a project, write
a Dockerfile and set its path in `dockerfile`. Start the Dockerfile with these
two lines:

```dockerfile
ARG BASE
FROM ${BASE}
```

`BASE` is the built-in image. The plugin builds your image one time, in its
builder VM. Workspaces then start from it in seconds. The plugin builds the
image again when the Dockerfile changes, and when the built-in image changes
(each month).

Obey these rules:

- Download the arm64 build of each tool. The VM is arm64.
- Do not use `COPY` or `ADD` with local files. The build gets only the
  Dockerfile.
- Switch back to `USER agent` at the end.

The builder VM has full network access. Thus the downloads in the Dockerfile
need no `allowNetwork` entry.

Where to keep the Dockerfile:

- In the repository: set a path relative to the repository root in
  `.microsandbox-workspace.json`, for example `"dockerfile": ".microsandbox/Dockerfile"`.
  The path must stay in the repository.
- On your machine: set an absolute path or a path that starts with `~/` in
  `settings.json`. Use this for a repository that you do not want to change.

The first workspace after a change builds the image. This takes some minutes.

### Kubernetes access

To use `kubectl` in the VM, set `kubeconfig` in `settings.json` to a
kubeconfig file on your machine:

```json
{
  "projects": {
    "/Users/me/src/my-project": {
      "kubeconfig": "~/kubeconfig/dev-cluster",
      "allowNetwork": ["192.0.2.10:6443"]
    }
  }
}
```

Do not give the VM an admin or production kubeconfig. Code in the VM can read
the file and use its credential. Use a kubeconfig with one context for a
development cluster, with RBAC rights for one namespace only.

The plugin copies the file to `~/.kube/config` in the VM. It copies it again
at each resume, so a renewed credential gets into the VM. Put `kubectl` into
the image with a [Dockerfile](#project-tools).

Add the API server of the cluster to `allowNetwork` as `host:port`. The VM
sends its traffic through your machine. Thus a cluster that your machine
reaches over a VPN works too. If the host name of the API server has a
private address, also set `dnsRebindProtection` to `false`.

### Secrets

A secret works like the Claude token. The VM gets the variable `NAME` with a
placeholder in it. microsandbox replaces the placeholder with the real value
only in HTTPS requests to the hosts of the secret. It replaces it in request
headers, also in `Authorization: Basic` credentials. Thus `docker login`
works with a secret as the password.

1. Store the value on your machine. The file name is the variable name. The
   input is hidden: paste the value and press Enter.

   ```sh
   mkdir -p ~/.config/microsandbox-workspaces/secrets
   (umask 077; read -rs v && printf '%s\n' "$v" > ~/.config/microsandbox-workspaces/secrets/REGISTRY_PASSWORD)
   ```

2. Bind the secret to its hosts in `settings.json`. A user name that is not
   secret can go into `env` in the file of the repository.

   ```json
   {
     "projects": {
       "/Users/me/src/my-project": {
         "secrets": { "REGISTRY_PASSWORD": ["registry.example.com"] }
       }
     }
   }
   ```

3. In the VM, log in:

   ```sh
   printf '%s' "$REGISTRY_PASSWORD" | docker login registry.example.com -u "$REGISTRY_USER" --password-stdin
   ```

Obey these rules:

- The hosts of a secret go on the allowlist. They need no `allowNetwork`
  entry.
- The create stops if a secret has no file. The plugin reads the file again
  at each start. To change the value, write the file again.
- A VM does not start when the file of one of its secrets is gone. Put the
  file back, or delete the workspace with `ORCA_PURGE_WORKSPACE=1`.
- Do not use the names `CLAUDE_CODE_OAUTH_TOKEN`, `GH_TOKEN` or
  `GIT_TOKEN_*`. The plugin uses them. Do not put a name in `env` too.
- The replacement works only for HTTPS on port 443. A plain-HTTP server gets
  the placeholder.

## How it works

1. **Create.** The recipe does these steps:
   1. It makes a bare copy of the committed refs of your repository, on your
      machine. The copy has the branches, the tags, `origin/*`, and the commit
      that Orca pinned.
   2. It mounts the copy read-only into a new microVM.
   3. It clones the copy in the VM.
   4. It deletes the copy.

   The clone is the workspace (the `provisioned-root` mode of Orca). Thus no
   files go over a slow file share. The create needs no git credentials.
2. **Connect.** Orca connects with SSH through the host-side SSH server of
   microsandbox. The VM has no SSH daemon and no open port. The plugin adds the
   host key of the VM to `~/.ssh/known_hosts`. The connection check of Orca
   looks for the key there.
3. **Set up.** The plugin does these steps:
   1. It copies your git name and email into the VM.
   2. It approves the folder-trust prompt of Claude Code. Thus an agent that
      Orca starts does not wait for a keypress.
   3. It copies your model choice and your status line from
      `~/.claude/settings.json` on your Mac. These keys go into the VM:
      `model`, `statusLine`, and the `env` keys `ANTHROPIC_MODEL`,
      `ANTHROPIC_SMALL_FAST_MODEL`, `ANTHROPIC_DEFAULT_*_MODEL` and
      `CLAUDE_CODE_SUBAGENT_MODEL`. If the status line runs a script in
      `~/.claude/`, the plugin copies the script too. The plugin copies no
      other settings, because hooks and permissions refer to paths on your
      Mac. To change these settings in a workspace, create a new workspace.
   4. It runs `postCreate`.
4. **Sleep and wake.** Suspend stops the VM. Resume starts the VM again. The
   files, the Docker data and the checkout stay.
5. **Delete.** The plugin copies the work back (see above), then removes the
   VM. To restore a rescued branch, use
   `git branch <name> refs/orca-rescue/<sandbox>/<branch>`.

The plugin keeps these files on your machine:

- `~/.config/microsandbox-workspaces/` contains the tokens, the secrets,
  `settings.json`, and the SSH key that the plugin uses to reach its VMs.
- The workspace image is `microsandbox-workspaces/base:<hash>-<yyyymm>` in
  `msb image ls`.
- A project image from a `dockerfile` is
  `microsandbox-workspaces/<repository name>:<hash>` in `msb image ls`.
- The build cache of the image is the msb volume
  `microsandbox-workspaces-build-cache`.

The plugin builds the image again with current packages and the current Claude
Code at two times:

- When the Dockerfile of the plugin changes.
- At the first create of each month.

The plugin removes an older image when no workspace uses it. Running
workspaces keep their image.

## Limits

- microsandbox is a beta release.
- The plugin sets the network rules when it creates a workspace. A new
  `allowNetwork` entry applies only to new workspaces.
- The allowlist controls where traffic goes. It does not control what the
  traffic contains. Code in the VM can send data out through allowed services:
  - DNS lookups (to all resolvers).
  - GitHub, `storage.googleapis.com` and Cloudflare R2. They accept uploads
    from all users with an account.

  Thus, code in the VM can leak the data in the VM.
- To fetch from a private repository or push from the VM, store a Git token
  (Setup, step 3). For a server that needs a user name other than `oauth2`,
  commit in the VM and push from the host after the rescue.
- Containers that you build in the VM can also reach only the allowlisted
  hosts.
- A container in the VM cannot use HTTPS to a host of a token or a secret,
  for example `github.com` with a GitHub token. The container does not trust
  the CA of microsandbox. The VM itself can. An allowlist entry that is a
  wildcard (`*.example.com`) and covers such a host is decrypted too.
- The credential in a `kubeconfig` is readable in the VM, unlike the Claude
  token and the Git tokens. Code in the VM can copy it and use it after the
  workspace is gone, until the credential expires or you revoke it.

- A secret protects only the value that you store. A response from the server
  is readable in the VM. For example, a registry sends back a short-lived
  bearer token for the password. Code in the VM can use that token until it
  expires.

## License

[MIT](LICENSE)
