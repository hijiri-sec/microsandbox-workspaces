#!/usr/bin/env bash
# microsandbox-workspace -- Orca per-workspace environment on microsandbox.
#
#   microsandbox-workspace.sh create|suspend|resume|destroy
#
# Orca runs this from the project's repository root. stdout carries exactly one
# recipe-result JSON object (create, resume); everything else goes to stderr.
# This file is the source of recipes/microsandbox.json (scripts/build-recipe.sh
# embeds it in each lifecycle command), so it must stay self-contained and run
# on macOS's bash 3.2.
#
# One libkrun microVM per workspace:
#   * Orca connects through msb's host-side SSH server as a proxyCommand: no sshd
#     in the guest, no published port.
#   * The repository is cloned inside the VM from a read-only mount of the host
#     checkout; Orca's provisioned-root mode makes that clone the workspace.
#   * The Claude token is a host-side msb secret bound to api.anthropic.com: the
#     VM only ever holds a placeholder. Project secrets (`secrets`) work the same
#     way, with their values in $STATE_DIR/secrets/<NAME>.
#   * Egress is deny-by-default with an allowlist.
#   * destroy copies every branch and uncommitted work back into the host repo
#     (refs/orca-rescue/<sandbox>/) before removing the VM.
set -euo pipefail

# Orca started from the Dock has a minimal PATH; msb and jq live here.
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/microsandbox-workspaces"
TOKEN_FILE="$STATE_DIR/claude-token"
SECRETS_DIR="$STATE_DIR/secrets"
SSH_KEY="$STATE_DIR/ssh/id_ed25519"
PROJECT_ROOT="$(pwd -P)"
PROJECT_CONFIG="$PROJECT_ROOT/.microsandbox-workspace.json"
WS_USER=agent
BUILDER=microsandbox-workspaces-builder

# Default egress allowlist: what a workspace needs to run Claude Code, fetch from
# GitHub, pull from Docker Hub, and install from the common package registries.
# Projects add their own hosts with `allowNetwork`.
DEFAULT_ALLOW="api.anthropic.com claude.ai downloads.claude.ai console.anthropic.com statsig.anthropic.com
github.com api.github.com codeload.github.com objects.githubusercontent.com raw.githubusercontent.com
registry-1.docker.io auth.docker.io production.cloudflare.docker.com production.cloudfront.docker.com *.r2.cloudflarestorage.com
archive.ubuntu.com security.ubuntu.com ports.ubuntu.com
registry.npmjs.org pypi.org files.pythonhosted.org proxy.golang.org sum.golang.org storage.googleapis.com"

log() { printf '%s\n' "$*" >&2; }
die() { printf 'microsandbox-workspace: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1 ($2)"; }

# shq -- single-quote a value for a remote shell command.
shq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# cfg <key> <fallback> -- a value from the optional .microsandbox-workspace.json.
cfg() {
    local v=""
    [ -f "$PROJECT_CONFIG" ] && v="$(jq -r --arg k "$1" '.[$k] // empty | if type == "string" then . else tojson end' "$PROJECT_CONFIG" 2>/dev/null || true)"
    if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "${2-}"; fi
}
cfg_json() {
    [ -f "$PROJECT_CONFIG" ] && jq -c --arg k "$1" --argjson d "$2" '.[$k] // $d' "$PROJECT_CONFIG" 2>/dev/null && return 0
    printf '%s' "$2"
}

sandbox_name() {
    printf 'msbw-%s-%s' "$(basename "$PROJECT_ROOT")" "${ORCA_VM_INSTANCE_ID:-manual}" \
        | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_.-]+/-/g; s/^-+//; s/-+$//' | cut -c1-63
}

sandbox_exists()  { msb ls -q 2>/dev/null | grep -qxF "$1"; }
sandbox_running() { msb ls --running -q 2>/dev/null | grep -qxF "$1"; }
image_loaded()    { msb image ls 2>/dev/null | awk 'NR > 1 {print $1}' | grep -qxF "$1"; }

ssh_identity() {
    if [ ! -f "$SSH_KEY" ]; then
        mkdir -p "$(dirname "$SSH_KEY")" && chmod 700 "$STATE_DIR" "$(dirname "$SSH_KEY")"
        ssh-keygen -q -t ed25519 -N '' -C microsandbox-workspaces -f "$SSH_KEY" >&2
    fi
    printf '%s' "$SSH_KEY"
}

proxy_command() { printf '%s ssh serve %s --stdio --no-inactivity-timeout' "$(command -v msb)" "$1"; }

ssh_ws() {
    local name="$1"; shift
    ssh -q -F /dev/null -i "$(ssh_identity)" -o IdentitiesOnly=yes -o "ProxyCommand=$(proxy_command "$name")" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes "$WS_USER@$name" "$@"
}

valid_env_name() { local re='^[A-Za-z_][A-Za-z0-9_]*$'; [[ $1 =~ $re ]]; }

# with_secrets <cmd...> -- run cmd with the Claude token and every value in
# $SECRETS_DIR in its environment, for msb to read; the VM gets placeholders.
# msb re-reads them at every start, so resume and destroy need them too. All
# files are exported (msb takes only the names bound at create), so a later edit
# of the project's `secrets` cannot strand a running workspace.
with_secrets() {
    [ -s "$TOKEN_FILE" ] || die "no Claude token at $TOKEN_FILE -- see the plugin README, \"Setup\""
    [ -n "$(find "$TOKEN_FILE" -perm 0600)" ] || log "    WARNING: $TOKEN_FILE should be mode 600"
    (
        CLAUDE_CODE_OAUTH_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"; export CLAUDE_CODE_OAUTH_TOKEN
        local f n v
        for f in "$SECRETS_DIR"/*; do
            [ -f "$f" ] || continue
            n="$(basename "$f")"
            if ! valid_env_name "$n" || [ "$n" = CLAUDE_CODE_OAUTH_TOKEN ]; then continue; fi
            v="$(tr -d '\r\n' < "$f")"; export "$n=$v"
        done
        "$@"
    )
}

# secret_rules -- one NAME@host[,host...] per line from the project's `secrets`
# ({"NAME": ["host", ...]}), validated, each with a value file on the host.
secret_rules() {
    local s n h re='^(\*\.)?[A-Za-z0-9.-]+(,(\*\.)?[A-Za-z0-9.-]+)*$'
    cfg_json secrets '{}' | jq -e 'type == "object"' >/dev/null || die "secrets: must be an object of NAME: [host, ...]"
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        n="${s%%@*}"; h="${s#*@}"
        if ! valid_env_name "$n" || [ "$n" = CLAUDE_CODE_OAUTH_TOKEN ]; then die "secrets: '$n' is not a usable variable name"; fi
        [[ $h =~ $re ]] || die "secrets.$n: needs a non-empty list of host names"
        [ -s "$SECRETS_DIR/$n" ] || die "secrets.$n: no value at $SECRETS_DIR/$n -- see the plugin README, \"Project secrets\""
        [ -n "$(find "$SECRETS_DIR/$n" -perm 0600)" ] || log "    WARNING: $SECRETS_DIR/$n should be mode 600"
        printf '%s\n' "$n@$h"
    done < <(cfg_json secrets '{}' | jq -r 'to_entries[] | "\(.key)@\(.value | if type == "array" then map(tostring) | join(",") else "" end)"')
}

# ---------------------------------------------------------------- image ------
# The default workspace image: Ubuntu, Docker Engine, git, Claude Code, and a
# non-root `agent` user (uid 1000, passwordless sudo). Tagged by the hash of this
# text, so a plugin update that changes it builds a new image.
base_dockerfile() {
    cat <<'DOCKERFILE'
FROM docker.io/library/ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq sudo less procps ripgrep openssh-client unzip xz-utils \
      docker.io docker-buildx docker-compose-v2 iptables \
 && rm -rf /var/lib/apt/lists/*
RUN userdel -r ubuntu 2>/dev/null || true \
 && useradd -m -u 1000 -s /bin/bash -G docker agent \
 && printf 'agent ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/agent && chmod 0440 /etc/sudoers.d/agent
USER agent
RUN curl -fsSL https://claude.ai/install.sh | bash -s -- stable \
 && "$HOME/.local/bin/claude" --version \
 && v="$("$HOME/.local/bin/claude" --version | awk '{print $1}')" \
 && jq -n --arg v "$v" '{hasCompletedOnboarding: true, lastOnboardingVersion: $v}' > "$HOME/.claude.json" \
 && chmod 600 "$HOME/.claude.json"
USER root
RUN ln -sf /home/agent/.local/bin/claude /usr/local/bin/claude
USER agent
WORKDIR /home/agent
DOCKERFILE
}

base_image() {
    local h
    if command -v shasum >/dev/null 2>&1; then h="$(base_dockerfile | shasum -a 256)"; else h="$(base_dockerfile | sha256sum)"; fi
    printf 'microsandbox-workspaces/base:%s' "$(printf '%s' "$h" | cut -c1-12)"
}

# Build the default image inside a docker:dind microVM, then `msb load` it: no
# Docker on the host. The builder's layer cache lives in a named msb volume.
build_base_image() {
    local img="$1" lock="$STATE_DIR/build.lock" ctx i
    mkdir -p "$STATE_DIR"
    for i in $(seq 1 720); do mkdir "$lock" 2>/dev/null && break; [ "$i" = 1 ] && log "==> Waiting for another image build"; sleep 5; done
    [ -d "$lock" ] || die "could not take $lock"
    if image_loaded "$img"; then rmdir "$lock"; return 0; fi
    ctx="$(cd "$(mktemp -d)" && pwd -P)"   # resolved: msb refuses mounts through a symlink (/var)
    trap 'msb rm -f "$BUILDER" >/dev/null 2>&1 || true; rm -rf "$ctx"; rmdir "$lock" 2>/dev/null || true' EXIT
    base_dockerfile > "$ctx/Dockerfile"
    log "==> Building the workspace image $img (first run after install or update; a few minutes)"
    msb rm -f "$BUILDER" >/dev/null 2>&1 || true
    msb create --name "$BUILDER" -c 4 -m 4G --root-disk 16G \
        --mount-named "microsandbox-workspaces-build-cache:/var/lib/docker:kind=disk,size=40G" \
        --mount-dir "$ctx:/ctx" docker:dind >&2
    msb exec -u root "$BUILDER" -- sh -c 'rm -f /run/docker.pid /run/docker/containerd/containerd.pid; setsid nohup dockerd >/var/log/dockerd.log 2>&1 </dev/null &' >&2
    for i in $(seq 1 60); do msb exec "$BUILDER" -- docker info >/dev/null 2>&1 && break; sleep 1; done
    msb exec "$BUILDER" -- docker build -q -t "$img" /ctx >&2 || die "image build failed"
    msb exec "$BUILDER" -- docker save -o /ctx/image.tar "$img" >&2
    msb load --input "$ctx/image.tar" >&2
    msb rm -f "$BUILDER" >/dev/null 2>&1 || true
    rm -rf "$ctx"; rmdir "$lock"; trap - EXIT
    log "==> Image ready: $img"
}

# ---------------------------------------------------------------- pieces -----
net_rules() {
    local h rules="allow@dns"
    for h in $DEFAULT_ALLOW; do rules="$rules,allow@$h:tcp:443"; done
    for h in $(cfg_json allowNetwork '[]' | jq -r '.[]'); do
        case "$h" in
            */*|*:*:*) rules="$rules,allow@$h" ;;              # CIDR or full rule target
            *:*)       rules="$rules,allow@${h%:*}:tcp:${h##*:}" ;;
            *)         rules="$rules,allow@$h:tcp:443" ;;
        esac
    done
    printf '%s' "$rules"
}

# Start dockerd (after clearing PID files a previous boot left in /run) and wait
# for SSH and Docker. Then record the VM's host key where Orca's SSH probe looks.
bring_up() {
    local name="$1" i kh
    msb exec -u root "$name" -- sh -c 'command -v dockerd >/dev/null || exit 0; pgrep -x dockerd >/dev/null || { rm -f /run/docker.pid /run/docker/containerd/containerd.pid; setsid nohup dockerd >/var/log/dockerd.log 2>&1 </dev/null & }' >&2
    for i in $(seq 1 30); do ssh_ws "$name" true 2>/dev/null && break; sleep 1; done
    ssh_ws "$name" true 2>/dev/null || die "SSH to '$name' did not come up"
    kh="$(mktemp)"
    ssh -q -F /dev/null -i "$(ssh_identity)" -o IdentitiesOnly=yes -o "ProxyCommand=$(proxy_command "$name")" \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$kh" -o HashKnownHosts=no -o BatchMode=yes \
        "$WS_USER@$name" true 2>/dev/null || true
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" && touch "$HOME/.ssh/known_hosts"
    ssh-keygen -R "$name" -f "$HOME/.ssh/known_hosts" >/dev/null 2>&1 || true
    rm -f "$HOME/.ssh/known_hosts.old"
    grep -E "^$name " "$kh" >> "$HOME/.ssh/known_hosts" || true
    rm -f "$kh"
    for i in $(seq 1 30); do ssh_ws "$name" 'command -v docker >/dev/null || exit 0; docker info >/dev/null 2>&1' && return 0; sleep 1; done
    log "    WARNING: Docker in '$name' did not come up (see /var/log/dockerd.log in the VM)"
}

port_forwards() {
    cfg_json portForwards '[]' | jq -c '[ .[]? | select((.localPort|type)=="number" and (.remotePort|type)=="number" and (.remoteHost|type)=="string")
        | {localPort, remoteHost, remotePort} + (if (.label|type)=="string" then {label} else {} end) ]'
}

emit_result() {
    local name="$1" root="$2"
    jq -n -c --arg name "$name" --arg user "$WS_USER" --arg key "$(ssh_identity)" --arg proxy "$(proxy_command "$name")" \
        --arg root "$root" --argjson grace "$(cfg relayGraceSeconds 10800)" --argjson fwd "$(port_forwards)" '{
          schemaVersion: 2, checkoutMode: "provisioned-root",
          connection: { type: "ssh", projectRoot: $root,
            target: ({ label: $name, host: $name, port: 22, username: $user, identityFile: $key,
                       identitiesOnly: true, proxyCommand: $proxy, relayGracePeriodSeconds: $grace }
                     + (if ($fwd|length) > 0 then {portForwards: $fwd} else {} end)) },
          userData: { provider: "microsandbox", resourceId: $name } }'
}

# Git identity from the host, Claude Code's per-folder trust prompts pre-approved
# (an agent Orca starts would otherwise wait on a keypress), then postCreate.
workspace_setup() {
    local name="$1" root="$2" gn ge pc
    gn="$(git config --global --get user.name || true)"; ge="$(git config --global --get user.email || true)"
    if [ -n "$gn" ] && [ -n "$ge" ]; then
        ssh_ws "$name" "git config --global user.name $(shq "$gn") && git config --global user.email $(shq "$ge")" >&2
    fi
    ssh_ws "$name" "sh -s $(shq "$root")" >&2 <<'TRUST' || log "    WARNING: could not pre-approve Claude Code trust for $root"
cfg="$HOME/.claude.json"; [ -f "$cfg" ] || printf '{}' > "$cfg"
jq --arg p "$1" '.projects[$p] = ((.projects[$p] // {}) + {hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true})' "$cfg" > "$cfg.tmp" \
  && mv "$cfg.tmp" "$cfg" && chmod 600 "$cfg"
TRUST
    pc="$(cfg postCreate '')"
    if [ -n "$pc" ]; then
        log "==> Running postCreate"
        ssh_ws "$name" "cd $(shq "$root") && $pc" >&2 || log "    WARNING: postCreate failed; the workspace is up but may be incomplete"
    fi
}

# ---------------------------------------------------------------- phases -----
do_create() {
    need msb "brew install superradcompany/tap/microsandbox"; need jq "brew install jq"; need git "xcode-select --install"
    git -C "$PROJECT_ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $PROJECT_ROOT"
    [ "${ORCA_RECIPE_RESULT_SCHEMA_VERSION:-1}" = 2 ] || die "this recipe needs Orca's provisioned-root support (schema 2); update Orca"
    if [ -z "${ORCA_REPO_REF_HEAD:-}" ] || [ -z "${ORCA_REPO_BRANCH:-}" ]; then die "Orca did not pass ORCA_REPO_REF_HEAD / ORCA_REPO_BRANCH"; fi
    [ -s "$TOKEN_FILE" ] || die "no Claude token at $TOKEN_FILE -- see the plugin README, \"Setup\""

    local name root image remote pub
    name="$(sandbox_name)"; root="$PROJECT_ROOT"; remote="$(git -C "$root" remote get-url origin 2>/dev/null || true)"
    sandbox_exists "$name" && die "sandbox '$name' already exists -- delete the workspace first"
    image="$(cfg image '')"
    if [ -z "$image" ]; then image="$(base_image)"; image_loaded "$image" || build_base_image "$image"; fi

    pub="$(cut -d' ' -f1-2 "$(ssh_identity).pub")"
    grep -qF "$pub" "$HOME/.microsandbox/ssh/authorized_keys" 2>/dev/null || msb ssh authorize --file "$(ssh_identity).pub" >&2

    local -a flags
    flags=(--name "$name" -c "$(cfg cpus 4)" -m "$(cfg memory 8G)" --root-disk "$(cfg rootDisk 32G)"
           --mount-dir "$root:/run/orca/source:ro"
           --mount-owned "/var/lib/docker:kind=disk,size=$(cfg dockerDisk 30G)"
           --net-default-egress deny --net-strict false --net-rule "$(net_rules)"
           --secret "CLAUDE_CODE_OAUTH_TOKEN@api.anthropic.com")
    [ "$(cfg image '')" = "" ] && flags+=(--pull never)
    [ "$(cfg dnsRebindProtection true)" = false ] && flags+=(--no-dns-rebind-protection)
    local kv rules r
    rules="$(secret_rules)"
    while IFS= read -r r; do [ -z "$r" ] || flags+=(--secret "$r"); done <<< "$rules"
    for kv in $(cfg_json env '{}' | jq -r 'to_entries[] | "\(.key)=\(.value)" | @base64'); do
        flags+=(-e "$(printf '%s' "$kv" | base64 --decode 2>/dev/null || printf '%s' "$kv" | base64 -D)")
    done

    trap 'if [ $? -ne 0 ]; then log "--- create failed; removing $name"; msb rm -f "$name" >/dev/null 2>&1 || true; fi' EXIT
    log "==> Creating microVM '$name' from $image"
    with_secrets msb create "${flags[@]}" "$image" >&2
    msb exec -u root "$name" -- sh -c "mkdir -p $(shq "$(dirname "$root")") && chown $WS_USER:$WS_USER $(shq "$(dirname "$root")")" >&2
    bring_up "$name"

    # Clone on the VM's disk, bring over origin/* (Orca may pin a commit that is
    # only there), point origin upstream, check out the workspace branch.
    log "==> Cloning and checking out '$ORCA_REPO_BRANCH'"
    ssh_ws "$name" "set -e; git clone -q /run/orca/source $(shq "$root"); cd $(shq "$root")
        git fetch -q --no-tags /run/orca/source '+refs/remotes/origin/*:refs/remotes/origin/*' || true
        if [ -n $(shq "$remote") ]; then git remote set-url origin $(shq "$remote"); fi
        git checkout -q -B $(shq "$ORCA_REPO_BRANCH") $(shq "$ORCA_REPO_REF_HEAD")" >&2 \
        || die "could not clone and check out the repository inside '$name'"

    workspace_setup "$name" "$root"
    emit_result "$name" "$root"
    trap - EXIT
    log "==> Ready."
}

resource_id() { printf '%s' "$1" | jq -r '.recipeResult?.userData?.resourceId // empty' 2>/dev/null || true; }

do_suspend() {
    local name; name="$(resource_id "$(cat)")"; [ -n "$name" ] || die "no resourceId in the lifecycle payload"
    sandbox_exists "$name" || { log "==> '$name' is gone; nothing to suspend"; return 0; }
    log "==> Stopping '$name'"; msb stop "$name" >&2
}

do_resume() {
    local payload name root
    payload="$(cat)"; name="$(resource_id "$payload")"; [ -n "$name" ] || die "no resourceId in the lifecycle payload"
    root="$(printf '%s' "$payload" | jq -r '.recipeResult.connection.projectRoot // empty')"; [ -n "$root" ] || root="$PROJECT_ROOT"
    sandbox_exists "$name" || die "sandbox '$name' no longer exists -- recreate the workspace"
    log "==> Starting '$name'"
    sandbox_running "$name" || with_secrets msb start "$name" >&2
    bring_up "$name"
    emit_result "$name" "$root"
}

# Never loses work: every branch, plus uncommitted and untracked files as one
# commit, is fetched into the host repo under refs/orca-rescue/<name>/; refs the
# host already has are dropped again. If the fetch fails the VM is kept, unless
# ORCA_PURGE_WORKSPACE=1.
do_destroy() {
    local payload name root ns ref kept=0 host_refs
    payload="$(cat)"; name="$(resource_id "$payload")"; [ -n "$name" ] || name="$(sandbox_name)"
    root="$(printf '%s' "$payload" | jq -r '.recipeResult?.connection?.projectRoot // empty' 2>/dev/null || true)"; [ -n "$root" ] || root="$PROJECT_ROOT"
    ns="refs/orca-rescue/$name"
    if ! sandbox_exists "$name"; then
        log "==> '$name' is already gone"
    else
        log "==> Rescuing work from '$name'"
        sandbox_running "$name" || with_secrets msb start "$name" >&2
        ssh_ws "$name" "cd $(shq "$root") 2>/dev/null || exit 0
            if [ -n \"\$(git status --porcelain)\" ]; then
                idx=\$(mktemp); cp .git/index \"\$idx\" 2>/dev/null || true
                GIT_INDEX_FILE=\"\$idx\" git add -A; t=\$(GIT_INDEX_FILE=\"\$idx\" git write-tree)
                git update-ref refs/heads/orca-rescue/uncommitted \"\$(git commit-tree \"\$t\" -p HEAD -m 'orca: uncommitted work rescued at destroy')\"
                rm -f \"\$idx\"; echo '    snapshotted uncommitted changes'
            fi" >&2 || log "    WARNING: could not snapshot uncommitted changes"
        if GIT_SSH_COMMAND="ssh -F /dev/null -i $(shq "$(ssh_identity)") -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes -o ProxyCommand=$(shq "$(proxy_command "$name")")" \
            git -C "$PROJECT_ROOT" fetch -q "$WS_USER@$name:$root" "+refs/heads/*:$ns/*" >&2; then
            host_refs="$(git -C "$PROJECT_ROOT" for-each-ref --format='%(refname)' refs/heads refs/remotes refs/tags)"
            for ref in $(git -C "$PROJECT_ROOT" for-each-ref --format='%(refname)' "$ns/"); do
                if [ -z "$(printf '%s\n--not\n%s\n' "$ref" "$host_refs" | git -C "$PROJECT_ROOT" rev-list -1 --stdin)" ]; then
                    git -C "$PROJECT_ROOT" update-ref -d "$ref"
                else log "    kept: $ref"; kept=$((kept + 1)); fi
            done
            [ "$kept" -gt 0 ] || log "    nothing new; the host already has every commit"
        elif [ "${ORCA_PURGE_WORKSPACE:-}" != 1 ]; then
            die "could not fetch work out of '$name' -- refusing to remove it. Inspect: msb exec $name -- bash. Remove anyway: ORCA_PURGE_WORKSPACE=1"
        fi
        log "==> Removing '$name'"; msb rm -f "$name" >&2
    fi
    ssh-keygen -R "$name" -f "$HOME/.ssh/known_hosts" >/dev/null 2>&1 || true
    rm -f "$HOME/.ssh/known_hosts.old"
}

case "${1:-${ORCA_VM_MODE:-}}" in
    create)  do_create ;;
    suspend) do_suspend ;;
    resume)  do_resume ;;
    destroy) do_destroy ;;
    *)       die "usage: microsandbox-workspace.sh create|suspend|resume|destroy" ;;
esac
