# Contributing

## Setup

```sh
brew install gitleaks pre-commit
pre-commit install
git config user.email <id>+<login>@users.noreply.github.com
```

Then put the private gitleaks config (internal names; ask a maintainer) at
`.gitleaks.private.toml`. A symlink to a file outside the repo works and
covers every worktree. It is git-ignored. Without it every leak hook fails.

Not a maintainer? Create a placeholder with no rules instead:

```sh
printf 'title = "placeholder"\n' > .gitleaks.private.toml
```

CI skips the private rules on pull requests from forks (they get no secrets)
and runs them after the merge.

Commits must use your GitHub noreply address (the line above); CI rejects
any other author or committer email, also on pull requests.

The hooks run [gitleaks](https://github.com/gitleaks/gitleaks) on every commit,
commit message and push, plus basic hygiene checks. CI runs gitleaks again on
the full history. Public rules are in `.gitleaks.toml`.

Each gitleaks run uses one config, so the hooks and CI run it twice: once with
`.gitleaks.toml` and once with `.gitleaks.private.toml`. Keep the private file
standalone (no `[extend]`). gitleaks silently drops the rules of a config that
sits three extends deep. After changing it, mirror it to CI:

```sh
gh secret set GITLEAKS_PRIVATE_CONFIG -R hijiri-sec/microsandbox-workspaces < .gitleaks.private.toml
```

False positive? Add a `gitleaks:allow` comment on that line.

## Security issues

See [SECURITY.md](SECURITY.md). Do not open public issues for them.
