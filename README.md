# microsandbox-workspaces

An [Orca](https://orca.dev) plugin that runs each workspace in its own
[microsandbox](https://github.com/superradcompany/microsandbox) microVM.

Work in progress — not yet published.

## Leak guard

This repository will be public, and every tagged release listed on orca.dev is
permanent. So nothing private may enter the history: no secrets, kubeconfigs,
keys, internal hostnames, or names of employers, clients, projects or clusters.

Three layers, all built on [gitleaks](https://github.com/gitleaks/gitleaks):

| Layer | When | What |
|---|---|---|
| `pre-commit` hooks | commit, commit message, push | staged changes, the commit message, every commit being pushed, noreply emails |
| GitHub Actions (`leakguard`) | every push and PR | full history, same rules |
| GitHub secret scanning + push protection | server side | known token formats (once the repository is public) |

Rules come in two files:

- `.gitleaks.toml` (committed): gitleaks defaults plus forbidden file types,
  kubeconfig contents, cluster API addresses, internal DNS zones, private IPs.
- `.gitleaks.private.toml` (git-ignored, never committed): the internal names.
  It extends `.gitleaks.toml`. CI gets it from the `GITLEAKS_PRIVATE_CONFIG`
  repository secret. Without it, hooks and CI fail rather than pass.

### Setup (once per clone)

```sh
brew install gitleaks pre-commit
ln -s ~/.config/gitleaks/microsandbox-workspaces.private.toml .gitleaks.private.toml
git config user.email "<id>+<login>@users.noreply.github.com"
pre-commit install
```

After changing the private rules, update CI:

```sh
gh secret set GITLEAKS_PRIVATE_CONFIG < ~/.config/gitleaks/microsandbox-workspaces.private.toml
```

### False positives

Add a `gitleaks:allow` comment on the line. The exception then shows in review.

### If something leaks

A finding in CI means the commit is already on GitHub. Before the repository is
public: rewrite the history (`git rebase -i` / `git filter-repo`), force-push,
and rotate any credential involved. After it is public: rotate first, always.
