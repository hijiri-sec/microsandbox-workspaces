# Contributing

## Setup

```sh
brew install gitleaks pre-commit
pre-commit install
```

The hooks run [gitleaks](https://github.com/gitleaks/gitleaks) on every commit,
commit message and push; CI runs it again on the full history. Rules are in
`.gitleaks.toml`. Use a GitHub noreply address as your commit email.

False positive? Add a `gitleaks:allow` comment on that line.
