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
#   * The VM never sees the host checkout. A bare copy of its committed refs is
#     made on the host, mounted read-only, cloned inside the VM, then deleted.
#     Orca's provisioned-root mode makes that clone the workspace.
#   * The Claude token is a host-side msb secret bound to api.anthropic.com: the
#     VM only ever holds a placeholder. Git tokens and the host-only `secrets`
#     setting work the same way.
#   * Egress is deny-by-default with an allowlist. Settings that widen it are
#     read only from the host, never from the repository.
#   * destroy copies every branch and uncommitted work back into the host repo
#     (refs/orca-rescue/<sandbox>/) before removing the VM.
set -euo pipefail
# No pathname expansion: host patterns such as *.r2.cloudflarestorage.com pass
# through unquoted loops and must stay literal.
set -f

# Orca started from the Dock has a minimal PATH; msb and jq live here.
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/microsandbox-workspaces"
TOKEN_FILE="$STATE_DIR/claude-token"
GH_TOKEN_FILE="$STATE_DIR/github-token"
GIT_TOKEN_DIR="$STATE_DIR/git-tokens"
SECRETS_DIR="$STATE_DIR/secrets"
SSH_KEY="$STATE_DIR/ssh/id_ed25519"
HOST_SETTINGS="$STATE_DIR/settings.json"
PROJECT_ROOT="$(pwd -P)"
PROJECT_CONFIG="$PROJECT_ROOT/.microsandbox-workspace.json"
WS_USER=agent
BUILDER=microsandbox-workspaces-builder
SETTINGS='{}'

# Settings that weaken the sandbox. A repository could use them to undo its own
# isolation, so they count only in the host settings file.
HOST_ONLY_KEYS='["allowNetwork","dnsRebindProtection","kubeconfig","secrets"]'

# Default egress allowlist: what a workspace needs to run Claude Code, fetch from
# GitHub, pull from Docker Hub, and install from the common package registries.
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

# lock <dir> <what> -- take a lock directory, waiting up to an hour. A lock left
# by a process that no longer runs is taken over.
lock() {
    local d="$1" i p
    mkdir -p "$(dirname "$d")"
    for i in $(seq 1 3600); do
        if mkdir "$d" 2>/dev/null; then printf '%s' "$$" > "$d/pid"; return 0; fi
        p="$(cat "$d/pid" 2>/dev/null || true)"
        if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then
            log "    removing stale lock $d (process $p is gone)"; rm -rf "$d"; continue
        fi
        [ "$i" != 1 ] || log "==> Waiting for $2"
        sleep 1
    done
    die "timed out waiting for $2 (remove $d if nothing is running)"
}
unlock() { rm -rf "$1"; }

# ------------------------------------------------------------- settings ------
# Effective settings, lowest priority first: the top level of the host's
# settings.json (machine-wide defaults), the repository's
# .microsandbox-workspace.json (host-only keys dropped), then settings.json's
# "projects" entry for this repository's path.

# read_json <file> -- one JSON object from a file, or die.
read_json() {
    local j
    j="$(jq -c -s 'if length == 1 and (.[0] | type) == "object" then .[0] else error("") end' "$1" 2>/dev/null)" \
        || die "$1 must hold one JSON object"
    printf '%s' "$j"
}

# check_settings <label> <json> -- die if a key is unknown or has a bad value.
check_settings() {
    local errs
    errs="$(printf '%s' "$2" | jq -r '
        def size: type == "string" and test("^[0-9]+[KMGTkmgt]?$");
        def bad(k; ok; want): if has(k) and ((.[k] | ok) | not) then "\"\(k)\" must be \(want)" else empty end;
        [ (keys[] | select(IN("cpus","memory","rootDisk","dockerDisk","allowNetwork","env","postCreate","image",
                              "portForwards","dnsRebindProtection","relayGraceSeconds","dockerfile","kubeconfig","secrets") | not) | "unknown key \"\(.)\""),
          bad("cpus"; type == "number" and . >= 1 and . == floor; "a whole number of at least 1"),
          bad("memory"; size; "a size such as \"8G\""),
          bad("rootDisk"; size; "a size such as \"32G\""),
          bad("dockerDisk"; size; "a size such as \"30G\""),
          bad("allowNetwork"; type == "array" and all(.[]; type == "string" and test("^[^\\s,]+$")); "a list of hosts, host:port or CIDRs"),
          bad("env"; type == "object" and all(to_entries[]; (.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) and (.value | type | IN("string","number","boolean"))); "an object of NAME: value"),
          bad("postCreate"; type == "string"; "a string"),
          bad("image"; type == "string" and length > 0; "an image reference"),
          bad("dockerfile"; type == "string" and length > 0; "a path to a Dockerfile"),
          bad("kubeconfig"; type == "string" and length > 0; "a path to a kubeconfig file"),
          bad("portForwards"; type == "array" and all(.[]; type == "object" and (.localPort | type) == "number" and (.remotePort | type) == "number" and (.remoteHost | type) == "string"); "a list of {localPort, remoteHost, remotePort, label?}"),
          bad("dnsRebindProtection"; type == "boolean"; "true or false"),
          bad("secrets"; type == "object" and all(to_entries[];
                  (.key | test("^[A-Za-z_][A-Za-z0-9_]*$") and (test("^(CLAUDE_CODE_OAUTH_TOKEN|GH_TOKEN|GIT_TOKEN_.*)$") | not))
                  and (.value | type == "array" and length > 0 and all(.[]; type == "string" and test("^(\\*\\.)?[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$"))));
              "an object of NAME: [host, ...], not a plugin token name"),
          bad("relayGraceSeconds"; type == "number" and . == floor and (. == 0 or (. >= 60 and . <= 604800)); "0, or 60 to 604800")
        ] | join("; ")')"
    [ -z "$errs" ] || die "$1: $errs"
}

load_settings() {
    local repo='{}' host='{}' k
    if [ -f "$PROJECT_CONFIG" ]; then
        repo="$(read_json "$PROJECT_CONFIG")"
        for k in $(printf '%s' "$repo" | jq -r --argjson h "$HOST_ONLY_KEYS" 'keys[] | select(IN($h[]))'); do
            log "    WARNING: ignoring \"$k\" in $PROJECT_CONFIG -- it weakens the sandbox, so only $HOST_SETTINGS can set it"
        done
        repo="$(printf '%s' "$repo" | jq -c --argjson h "$HOST_ONLY_KEYS" 'with_entries(select(.key | IN($h[]) | not))')"
        check_settings "$PROJECT_CONFIG" "$repo"
        # A repository's Dockerfile must be a file in the repository.
        case "$(printf '%s' "$repo" | jq -r '.dockerfile // ""')" in
            /*|"~"*|..*|*/../*|*/..) die "$PROJECT_CONFIG: \"dockerfile\" must be a relative path inside the repository" ;;
        esac
    fi
    if [ -f "$HOST_SETTINGS" ]; then
        host="$(read_json "$HOST_SETTINGS")"
        [ "$(printf '%s' "$host" | jq -r '.projects // {} | type')" = object ] || die "$HOST_SETTINGS: \"projects\" must be an object"
        check_settings "$HOST_SETTINGS" "$(printf '%s' "$host" | jq -c 'del(.projects)')"
        check_settings "$HOST_SETTINGS, projects[\"$PROJECT_ROOT\"]" "$(printf '%s' "$host" | jq -c --arg p "$PROJECT_ROOT" '.projects[$p] // {}')"
    fi
    # allowNetwork and secrets add up: the top-level entries plus the project's own.
    SETTINGS="$(jq -n -c --argjson r "$repo" --argjson h "$host" --arg p "$PROJECT_ROOT" '
        ($h | del(.projects)) as $top | ($h.projects[$p] // {}) as $proj
        | $top + $r + $proj
        | if ($top | has("allowNetwork")) or ($proj | has("allowNetwork"))
          then .allowNetwork = (($top.allowNetwork // []) + ($proj.allowNetwork // []) | unique) else . end
        | if ($top | has("secrets")) or ($proj | has("secrets"))
          then .secrets = (($top.secrets // {}) + ($proj.secrets // {})) else . end')"
    local n
    n="$(printf '%s' "$SETTINGS" | jq -r '[(.secrets // {} | keys[]) as $k | select(.env // {} | has($k)) | $k][0] // empty')"
    [ -z "$n" ] || die "\"$n\" is in both \"secrets\" and \"env\""
}

# cfg <key> <fallback> -- a scalar setting as text.
cfg() {
    local v
    v="$(printf '%s' "$SETTINGS" | jq -r --arg k "$1" 'if has($k) then .[$k] | (if type == "string" then . else tojson end) else empty end')"
    if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "${2-}"; fi
}
# cfg_json <key> <fallback-json> -- a setting as JSON.
cfg_json() { printf '%s' "$SETTINGS" | jq -c --arg k "$1" --argjson d "$2" 'if has($k) then .[$k] else $d end'; }

# ---------------------------------------------------------------- msb --------
sandbox_name() {
    printf 'msbw-%s-%s' "$(basename "$PROJECT_ROOT")" "${ORCA_VM_INSTANCE_ID:-manual}" \
        | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_.-]+/-/g; s/^-+//; s/-+$//' | cut -c1-63
}

sandbox_exists()  { grep -qxF "$1" <<< "$(msb ls -q 2>/dev/null)"; }
sandbox_running() { grep -qxF "$1" <<< "$(msb ls --running -q 2>/dev/null)"; }
images()          { msb image ls 2>/dev/null | awk 'NR > 1 {print $1}'; }
image_loaded()    { grep -qxF "$1" <<< "$(images)"; }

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

# known_hosts_set <name> [<file>] -- drop name's lines from ~/.ssh/known_hosts and
# add name's lines from <file>. Rewritten in place, so a symlinked file stays one.
known_hosts_set() {
    local name="$1" from="${2-}" kh="$HOME/.ssh/known_hosts" tmp
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" && touch "$kh"
    lock "$STATE_DIR/known_hosts.lock" "another update of $kh"
    tmp="$(mktemp)"
    awk -v n="$name" '$1 != n' "$kh" > "$tmp"
    [ -z "$from" ] || awk -v n="$name" '$1 == n' "$from" >> "$tmp"
    cat "$tmp" > "$kh"; rm -f "$tmp"
    unlock "$STATE_DIR/known_hosts.lock"
}

# The tokens are exported into this process only, for msb to read; the VM gets
# placeholders. msb re-reads them at every start, so resume and destroy need
# them too. Git tokens are optional: github-token for github.com, and
# git-tokens/<host> for any other Git server. A VM created with a Git token
# cannot start once its file is gone.
token_file_ok() {
    [ -s "$1" ] || return 1
    [ -n "$(find "$1" -perm 0600)" ] || log "    WARNING: $1 should be mode 600"
}

# git_token_hosts -- the Git hosts that have a token, one per line.
git_token_hosts() {
    {
        [ ! -s "$GH_TOKEN_FILE" ] || echo github.com
        [ ! -d "$GIT_TOKEN_DIR" ] || find "$GIT_TOKEN_DIR" -mindepth 1 -maxdepth 1 -type f -size +0c -exec basename {} \;
    } | grep -E '^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$' | sort -u || true
}
git_token_file() {
    if [ "$1" = github.com ] && [ -s "$GH_TOKEN_FILE" ]; then printf '%s' "$GH_TOKEN_FILE"; else printf '%s/%s' "$GIT_TOKEN_DIR" "$1"; fi
}
# The VM environment variable that holds the placeholder. GH_TOKEN for GitHub,
# so that the gh CLI in the VM uses it too.
git_token_var() {
    if [ "$1" = github.com ]; then printf GH_TOKEN; else printf 'GIT_TOKEN_%s' "$(printf '%s' "$1" | tr 'a-z.-' 'A-Z__')"; fi
}
# The user name git sends with the token: GitHub wants x-access-token; GitLab
# and most other servers accept oauth2.
git_token_user() { if [ "$1" = github.com ]; then printf x-access-token; else printf oauth2; fi; }
git_token_secret_hosts() { if [ "$1" = github.com ]; then printf 'github.com,api.github.com'; else printf '%s' "$1"; fi; }

# secret_names -- the names that have a value in $SECRETS_DIR, one per line.
secret_names() {
    [ ! -d "$SECRETS_DIR" ] || find "$SECRETS_DIR" -mindepth 1 -maxdepth 1 -type f -size +0c -exec basename {} \; \
        | grep -E '^[A-Za-z_][A-Za-z0-9_]*$' | grep -vE '^(CLAUDE_CODE_OAUTH_TOKEN|GH_TOKEN|GIT_TOKEN_.*)$' | sort -u || true
}

# start_vm <name> -- msb start with the tokens and secrets; a clear error if the
# VM was created with a Git token or a secret that is no longer there.
start_vm() {
    local need have v
    need="$(msb inspect --format json "$1" 2>/dev/null | jq -r '.config.network.secrets.secrets[]?.env_var | select(. != "CLAUDE_CODE_OAUTH_TOKEN")' 2>/dev/null || true)"
    have="$(for v in $(git_token_hosts); do git_token_var "$v"; echo; done; secret_names)"
    for v in $need; do
        grep -qxF "$v" <<< "$have" \
            || die "'$1' was created with a token or secret (\$$v) whose file is no longer in $STATE_DIR. Put it back to start the VM."
    done
    with_token msb start "$1" >&2
}
# with_token <cmd...> -- run cmd with the Claude token, the Git tokens and every
# file in $SECRETS_DIR in its environment. msb reads only the names that the VM
# was created with.
with_token() {
    token_file_ok "$TOKEN_FILE" || die "no Claude token at $TOKEN_FILE -- see the plugin README, \"Setup\""
    (
        CLAUDE_CODE_OAUTH_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"; export CLAUDE_CODE_OAUTH_TOKEN
        for h in $(git_token_hosts); do
            f="$(git_token_file "$h")"; token_file_ok "$f" || continue
            export "$(git_token_var "$h")=$(tr -d '[:space:]' < "$f")"
        done
        for n in $(secret_names); do
            token_file_ok "$SECRETS_DIR/$n" || continue
            export "$n=$(tr -d '\r\n' < "$SECRETS_DIR/$n")"
        done
        exec "$@"
    )
}

# ---------------------------------------------------------------- image ------
# The default workspace image: Ubuntu, Docker Engine, git, Claude Code, and a
# non-root `agent` user (uid 1000, passwordless sudo). Tagged by the hash of this
# text plus the month: a plugin update, or a new month, builds a fresh image with
# current packages (REFRESH changes, so every RUN misses the build cache).
base_dockerfile() {
    cat <<'DOCKERFILE'
FROM docker.io/library/ubuntu:24.04
ARG REFRESH
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get upgrade -y \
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
 && f="$HOME/.claude.json" && { [ -f "$f" ] || printf '{}' > "$f"; } \
 && jq --arg v "$v" '. + {installMethod: "native", hasCompletedOnboarding: true, lastOnboardingVersion: $v}' "$f" > "$f.tmp" \
 && mv "$f.tmp" "$f" && chmod 600 "$f"
USER root
RUN ln -sf /home/agent/.local/bin/claude /usr/local/bin/claude
USER agent
ENV PATH=/home/agent/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
WORKDIR /home/agent
DOCKERFILE
}

REFRESH="$(date -u +%Y%m)"

sha12() { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | cut -c1-12; }
base_image() { printf 'microsandbox-workspaces/base:%s-%s' "$(base_dockerfile | sha12)" "$REFRESH"; }

# project_image <dockerfile> -- the tag of a project image: the repository name
# plus a hash of the base image tag and the Dockerfile, so a change of either
# builds a new image.
project_image() {
    printf 'microsandbox-workspaces/%s:%s' \
        "$(basename "$PROJECT_ROOT" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_.-]+/-/g; s/^[-.]+//' | cut -c1-40)" \
        "$({ base_image; cat "$1"; } | sha12)"
}

# build_image <image> <dockerfile> [<base image>] -- build inside a docker:dind
# microVM, then `msb load` the result: no Docker on the host. The builder's
# layer cache lives in a named msb volume. A project image builds FROM $BASE,
# which is copied into the builder if its Docker does not have it. Older images
# of the same name are removed afterwards unless a sandbox still uses them.
build_image() {
    local img="$1" df="$2" base="${3-}" lk="$STATE_DIR/build.lock" ctx i old
    lock "$lk" "another image build"
    if image_loaded "$img"; then unlock "$lk"; return 0; fi
    ctx="$(cd "$(mktemp -d)" && pwd -P)"   # resolved: msb refuses mounts through a symlink (/var)
    # shellcheck disable=SC2064  # expand now: the trap may fire after this function returns
    trap "msb rm -f $BUILDER >/dev/null 2>&1 || true; rm -rf $(shq "$ctx") $(shq "$lk")" EXIT
    cat "$df" > "$ctx/Dockerfile"
    log "==> Building the workspace image $img (first run after a change or a new month; a few minutes)"
    msb rm -f "$BUILDER" >/dev/null 2>&1 || true
    msb create --name "$BUILDER" -c 4 -m 4G --root-disk 16G \
        --mount-named "microsandbox-workspaces-build-cache:/var/lib/docker:kind=disk,size=40G" \
        --mount-dir "$ctx:/ctx" docker:dind >&2
    msb exec -u root "$BUILDER" -- sh -c 'rm -f /run/docker.pid /run/docker/containerd/containerd.pid; setsid nohup dockerd >/var/log/dockerd.log 2>&1 </dev/null &' >&2
    for i in $(seq 1 60); do msb exec "$BUILDER" -- docker info >/dev/null 2>&1 && break; sleep 1; done
    if [ -n "$base" ]; then
        if ! msb exec "$BUILDER" -- docker image inspect "$base" >/dev/null 2>&1; then
            msb image save -q -o "$ctx/base.tar" "$base" >&2 && msb exec "$BUILDER" -- docker load -q -i /ctx/base.tar >&2
            rm -f "$ctx/base.tar"
        fi
        msb exec "$BUILDER" -- docker build -q --build-arg "BASE=$base" -t "$img" /ctx >&2 || die "image build failed: $df"
    else
        msb exec "$BUILDER" -- docker build -q --pull --build-arg "REFRESH=$REFRESH" -t "$img" /ctx >&2 || die "image build failed"
    fi
    msb exec "$BUILDER" -- docker save -o /ctx/image.tar "$img" >&2
    msb load --input "$ctx/image.tar" >&2
    msb exec "$BUILDER" -- docker image prune -f >/dev/null 2>&1 || true
    msb rm -f "$BUILDER" >/dev/null 2>&1 || true
    rm -rf "$ctx"; unlock "$lk"; trap - EXIT
    log "==> Image ready: $img"
    for old in $(images | grep -F "${img%:*}:" | grep -vxF "$img" || true); do
        if msb image rm -q "$old" >/dev/null 2>&1; then log "    removed old image $old"; fi
    done
}

# workspace_image -- the image for a new workspace: `image` as given, the
# project image when `dockerfile` is set, else the base image. Builds what is
# missing.
workspace_image() {
    local img df base tmp
    img="$(cfg image '')"; df="$(cfg dockerfile '')"
    if [ -n "$img" ]; then printf '%s' "$img"; return 0; fi
    base="$(base_image)"
    if ! image_loaded "$base"; then
        tmp="$(mktemp)"; base_dockerfile > "$tmp"; build_image "$base" "$tmp"; rm -f "$tmp"
    fi
    if [ -z "$df" ]; then printf '%s' "$base"; return 0; fi
    # shellcheck disable=SC2088  # a literal ~/ prefix in the setting
    case "$df" in /*) ;; '~/'*) df="$HOME/${df#??}" ;; *) df="$PROJECT_ROOT/$df" ;; esac
    [ -f "$df" ] || die "dockerfile not found: $df"
    img="$(project_image "$df")"
    image_loaded "$img" || build_image "$img" "$df" "$base"
    printf '%s' "$img"
}

# ---------------------------------------------------------------- pieces -----
net_rules() {
    local h rules="allow@dns"
    for h in $DEFAULT_ALLOW; do rules="$rules,allow@$h:tcp:443"; done
    # A host with a Git token on this machine is allowed too.
    for h in $(git_token_hosts); do
        [ "$h" = github.com ] || rules="$rules,allow@$h:tcp:443"
    done
    # So is each host of a secret.
    for h in $(cfg_json secrets '{}' | jq -r '[.[][]] | unique | .[]'); do rules="$rules,allow@$h:tcp:443"; done
    for h in $(cfg_json allowNetwork '[]' | jq -r '.[]'); do
        case "$h" in
            */*|*:*:*) rules="$rules,allow@$h" ;;              # CIDR or full rule target
            *:*)       rules="$rules,allow@${h%:*}:tcp:${h##*:}" ;;
            *)         rules="$rules,allow@$h:tcp:443" ;;
        esac
    done
    printf '%s' "$rules"
}

# host_covers <pattern> <host> -- true if pattern (host or *.suffix) matches host.
host_covers() { case "$1" in '*.'*) case "$2" in "${1#??}"|*".${1#??}") return 0 ;; esac; return 1 ;; *) [ "$1" = "$2" ] ;; esac; }
# tls_bypass_hosts -- the allowed HTTPS hosts that get no token or secret, one
# per line. msb intercepts TLS only to inject secrets, and containers in the VM
# (docker build) do not trust its CA. So the other hosts skip interception.
tls_bypass_hosts() {
    local keep h i ok
    keep="api.anthropic.com $(for h in $(git_token_hosts); do git_token_secret_hosts "$h" | tr , ' '; echo; done) $(cfg_json secrets '{}' | jq -r '[.[][]] | unique | .[]')"
    for h in $DEFAULT_ALLOW $(cfg_json allowNetwork '[]' | jq -r '.[] | sub(":443$"; "") | select(test("[/:]|^[0-9.]+$") | not)'); do
        ok=1
        for i in $keep; do if host_covers "$h" "$i" || host_covers "$i" "$h"; then ok=; break; fi; done
        [ -z "$ok" ] || echo "$h"
    done | sort -u
}

# What the VM clones from: a bare copy of the committed refs only -- branches,
# tags, origin/* and Orca's pinned commit. No working-tree files, no .git/config,
# no hooks, no stash, no unreachable objects.
source_dir() { printf '%s/src/%s' "$STATE_DIR" "$1"; }

prepare_source() {
    local src="$1" bare="$1/repo.git"
    rm -rf "$src"; mkdir -p "$src"
    git clone -q --bare --no-local "$PROJECT_ROOT" "$bare" >&2
    git -C "$bare" fetch -q --no-tags "$PROJECT_ROOT" '+refs/remotes/origin/*:refs/remotes/origin/*' >&2 || true
    git -C "$bare" cat-file -e "$ORCA_REPO_REF_HEAD^{commit}" 2>/dev/null \
        || git -C "$bare" fetch -q --no-tags "$PROJECT_ROOT" "+$ORCA_REPO_REF_HEAD:refs/orca/pinned" >&2 \
        || die "commit $ORCA_REPO_REF_HEAD is not in $PROJECT_ROOT"
    git -C "$bare" config --unset remote.origin.url || true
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
    known_hosts_set "$name" "$kh"
    rm -f "$kh"
    for i in $(seq 1 30); do ssh_ws "$name" 'command -v docker >/dev/null || exit 0; docker info >/dev/null 2>&1' && return 0; sleep 1; done
    log "    WARNING: Docker in '$name' did not come up (see /var/log/dockerd.log in the VM)"
}

port_forwards() {
    cfg_json portForwards '[]' | jq -c '[ .[] | {localPort, remoteHost, remotePort} + (if (.label|type)=="string" then {label} else {} end) ]'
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

# Copy the model choice and the status line from the host's Claude Code
# settings into the VM, with any script the status line runs from ~/.claude/.
# Nothing else: hooks and permissions name host paths.
claude_settings() {
    local name="$1" hs="$HOME/.claude/settings.json" js f rel
    [ -f "$hs" ] || return 0
    js="$(jq -c --arg home "$HOME" '
        { model, statusLine: (if (.statusLine | type) == "object" and .statusLine.type == "command" then .statusLine else null end),
          env: ((.env // {}) | with_entries(select(.key | test("^(ANTHROPIC_MODEL|ANTHROPIC_SMALL_FAST_MODEL|ANTHROPIC_DEFAULT_[A-Z]+_MODEL|CLAUDE_CODE_SUBAGENT_MODEL)$")))) }
        | with_entries(select(.value != null and .value != {}))
        | if .statusLine then .statusLine.command |= (split($home) | join("~")) else . end' "$hs" 2>/dev/null)" \
        || { log "    WARNING: could not read $hs; Claude Code in the VM uses its defaults"; return 0; }
    [ "$js" != "{}" ] || return 0
    # shellcheck disable=SC2016  # the pattern matches a literal $HOME
    for f in $(printf '%s' "$js" | jq -r '.statusLine.command // empty' | grep -oE '(~|\$HOME|\$\{HOME\})/\.claude/[A-Za-z0-9._/-]+' || true); do
        rel="${f#*/.claude/}"
        case "$rel" in *..*) continue ;; esac
        [ -f "$HOME/.claude/$rel" ] || continue
        ssh_ws "$name" "mkdir -p \"\$HOME/.claude/$(dirname "$rel")\" && cat > \"\$HOME/.claude/$rel\" && chmod 755 \"\$HOME/.claude/$rel\"" < "$HOME/.claude/$rel" \
            || log "    WARNING: could not copy ~/.claude/$rel"
    done
    ssh_ws "$name" "sh -s $(shq "$js")" >&2 <<'CLAUDESET' || log "    WARNING: could not copy the Claude Code model and status line settings"
f="$HOME/.claude/settings.json"; mkdir -p "$HOME/.claude"; [ -f "$f" ] || printf '{}' > "$f"
jq --argjson s "$1" '. * $s' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
CLAUDESET
    log "==> Copied Claude Code settings: $(printf '%s' "$js" | jq -r 'keys | join(", ")')"
}

# kube_setup <name> -- copy the host-only `kubeconfig` into the VM as
# ~/.kube/config. At create and at every resume, so a renewed credential
# arrives too. Unlike the tokens, this credential is readable in the VM.
kube_setup() {
    local f; f="$(cfg kubeconfig '')"
    [ -n "$f" ] || return 0
    # shellcheck disable=SC2088  # a literal ~/ prefix in the setting
    case "$f" in '~/'*) f="$HOME/${f#??}" ;; esac
    [ -s "$f" ] || { log "    WARNING: kubeconfig not found: $f"; return 0; }
    # shellcheck disable=SC2016  # $HOME expands in the VM
    if ssh_ws "$1" 'mkdir -p "$HOME/.kube" && chmod 700 "$HOME/.kube" && cat > "$HOME/.kube/config" && chmod 600 "$HOME/.kube/config"' < "$f" >&2; then
        log "==> Copied kubeconfig $f"
    else
        log "    WARNING: could not copy kubeconfig $f"
    fi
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
    # For each Git token, git in the VM answers the host's credential prompt with
    # the placeholder in the token's variable; msb puts the real token into the
    # request. SSH remotes go over HTTPS, because port 22 is not on the allowlist.
    local h
    for h in $(git_token_hosts); do
        ssh_ws "$name" "sh -s $(shq "$h") $(shq "$(git_token_user "$h")") $(shq "$(git_token_var "$h")")" >&2 <<'GITCRED' \
            || log "    WARNING: could not set up the Git credential for $h"
helper=$(printf '!f() { [ "$1" = get ] && [ -n "$%s" ] && printf "username=%s\\npassword=%%s\\n" "$%s"; }; f' "$3" "$2" "$3")
git config --global "credential.https://$1.helper" "$helper"
git config --global --add "url.https://$1/.insteadOf" "git@$1:"
git config --global --add "url.https://$1/.insteadOf" "ssh://git@$1/"
GITCRED
    done
    claude_settings "$name"
    kube_setup "$name"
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
    load_settings

    local name root image remote src
    name="$(sandbox_name)"; root="$PROJECT_ROOT"; src="$(source_dir "$name")"
    # Credentials in an https remote URL stay on the host.
    remote="$(git -C "$root" remote get-url origin 2>/dev/null | sed -E 's#^([Hh][Tt][Tt][Pp][Ss]?://)[^/@]*@#\1#' || true)"
    sandbox_exists "$name" && die "sandbox '$name' already exists -- delete the workspace first"
    image="$(workspace_image)"

    local pub
    pub="$(cut -d' ' -f1-2 "$(ssh_identity).pub")"
    grep -qF "$pub" "$HOME/.microsandbox/ssh/authorized_keys" 2>/dev/null || msb ssh authorize --file "$(ssh_identity).pub" >&2

    # shellcheck disable=SC2064  # expand now
    trap "if [ \$? -ne 0 ]; then log '--- create failed; removing $name'; msb rm -f $(shq "$name") >/dev/null 2>&1 || true; rm -rf $(shq "$src"); fi" EXIT
    prepare_source "$src"
    src="$(cd "$src" && pwd -P)"

    local -a flags
    flags=(--name "$name" -c "$(cfg cpus 4)" -m "$(cfg memory 8G)" --root-disk "$(cfg rootDisk 32G)"
           --mount-dir "$src:/run/orca/source:ro"
           --mount-owned "/var/lib/docker:kind=disk,size=$(cfg dockerDisk 30G)"
           --net-default-egress deny --net-strict false --net-rule "$(net_rules)"
           --secret "CLAUDE_CODE_OAUTH_TOKEN@api.anthropic.com")
    local th
    for th in $(git_token_hosts); do
        flags+=(--secret "$(git_token_var "$th")@$(git_token_secret_hosts "$th")")
        log "==> Git token for $th: fetch and push work in the VM"
    done
    local sn
    for sn in $(cfg_json secrets '{}' | jq -r 'to_entries[] | "\(.key)@\(.value | join(","))"'); do
        token_file_ok "$SECRETS_DIR/${sn%%@*}" || die "no value for secret ${sn%%@*} in $SECRETS_DIR -- see the plugin README, \"Secrets\""
        flags+=(--secret "$sn"); log "==> Secret \$${sn%%@*} for ${sn#*@}"
    done
    local bh
    for bh in $(tls_bypass_hosts); do flags+=(--tls-bypass "$bh"); done
    [ "$(cfg image '')" = "" ] && flags+=(--pull never)
    [ "$(cfg dnsRebindProtection true)" = false ] && flags+=(--no-dns-rebind-protection)
    local kv
    for kv in $(cfg_json env '{}' | jq -r 'to_entries[] | "\(.key)=\(.value)" | @base64'); do
        flags+=(-e "$(printf '%s' "$kv" | base64 --decode 2>/dev/null || printf '%s' "$kv" | base64 -D)")
    done

    log "==> Creating microVM '$name' from $image"
    with_token msb create "${flags[@]}" "$image" >&2
    msb exec -u root "$name" -- sh -c "mkdir -p $(shq "$(dirname "$root")") && chown $WS_USER:$WS_USER $(shq "$(dirname "$root")")" >&2
    bring_up "$name"

    # Clone on the VM's disk, bring over origin/* and the pinned commit, point
    # origin upstream, check out the workspace branch.
    log "==> Cloning and checking out '$ORCA_REPO_BRANCH'"
    ssh_ws "$name" "set -e; s=/run/orca/source/repo.git
        git clone -q \"\$s\" $(shq "$root"); cd $(shq "$root")
        git fetch -q --no-tags \"\$s\" '+refs/remotes/origin/*:refs/remotes/origin/*' '+refs/orca/*:refs/orca/*'
        if [ -n $(shq "$remote") ]; then git remote set-url origin $(shq "$remote"); else git remote remove origin; fi
        git checkout -q -B $(shq "$ORCA_REPO_BRANCH") $(shq "$ORCA_REPO_REF_HEAD")" >&2 \
        || die "could not clone and check out the repository inside '$name'"
    # The mount stays (msb needs it to restart the VM) but is emptied.
    rm -rf "$src/repo.git"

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
    load_settings
    mkdir -p "$(source_dir "$name")"   # the (empty) source mount must exist to start
    log "==> Starting '$name'"
    sandbox_running "$name" || start_vm "$name"
    bring_up "$name"
    kube_setup "$name"
    emit_result "$name" "$root"
}

# Never loses work: every branch, plus uncommitted and untracked (not ignored)
# files as one commit, is fetched into the host repo under
# refs/orca-rescue/<name>/; refs the host already has are dropped again. If the
# fetch fails the VM is kept, unless ORCA_PURGE_WORKSPACE=1.
do_destroy() {
    local payload name root ns ref kept=0 host_refs
    payload="$(cat)"; name="$(resource_id "$payload")"; [ -n "$name" ] || name="$(sandbox_name)"
    root="$(printf '%s' "$payload" | jq -r '.recipeResult?.connection?.projectRoot // empty' 2>/dev/null || true)"; [ -n "$root" ] || root="$PROJECT_ROOT"
    ns="refs/orca-rescue/$name"
    if ! sandbox_exists "$name"; then
        log "==> '$name' is already gone"
    else
        log "==> Rescuing work from '$name'"
        mkdir -p "$(source_dir "$name")"
        if ! sandbox_running "$name" && ! ( start_vm "$name" ); then
            [ "${ORCA_PURGE_WORKSPACE:-}" = 1 ] || die "could not start '$name' to rescue its work -- refusing to remove it. Remove anyway: ORCA_PURGE_WORKSPACE=1"
            log "==> Removing '$name' without a rescue (ORCA_PURGE_WORKSPACE=1)"; msb rm -f "$name" >&2
            rm -rf "$(source_dir "$name")"; known_hosts_set "$name"; return 0
        fi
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
    rm -rf "$(source_dir "$name")"
    known_hosts_set "$name"
}

case "${1:-${ORCA_VM_MODE:-}}" in
    create)  do_create ;;
    suspend) do_suspend ;;
    resume)  do_resume ;;
    destroy) do_destroy ;;
    *)       die "usage: microsandbox-workspace.sh create|suspend|resume|destroy" ;;
esac
