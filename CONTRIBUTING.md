# Contributing

## Setup

```sh
brew install gitleaks pre-commit
pre-commit install
git config user.email <id>+<login>@users.noreply.github.com
```

Then put the private gitleaks config at `.gitleaks.private.toml`. It contains
internal names. Ask a maintainer for it. A symlink to a file outside the repo
works for all worktrees. Git ignores this file. Without it, all leak hooks
fail.

If you are not a maintainer, create a placeholder with no rules:

```sh
printf 'title = "placeholder"\n' > .gitleaks.private.toml
```

Pull requests from forks get no secrets. Thus CI does not run the private
rules on them. CI runs the private rules after the merge.

Your commits must use your GitHub noreply address (see the setup commands
above). CI rejects all other author and committer emails. This also applies to
pull requests.

The hooks run [gitleaks](https://github.com/gitleaks/gitleaks) on each commit,
commit message and push. They also do basic hygiene checks. CI runs gitleaks
again on the full history. The public rules are in `.gitleaks.toml`.

Each gitleaks run uses one config. Thus the hooks and CI run gitleaks two
times: one time with `.gitleaks.toml`, and one time with
`.gitleaks.private.toml`.

Do not add `[extend]` to the private file. gitleaks ignores the rules of a
config that is three `[extend]` levels deep, and it does not tell you. After
you change the private file, copy it to CI:

```sh
gh secret set GITLEAKS_PRIVATE_CONFIG -R hijiri-sec/microsandbox-workspaces < .gitleaks.private.toml
```

If gitleaks reports a line that is not a leak, add a `gitleaks:allow` comment
on that line.

## Security issues

Do not open public issues for security problems. See
[SECURITY.md](SECURITY.md).
