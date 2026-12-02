# Contributing

## Setup

```sh
brew install gitleaks pre-commit shellcheck
pre-commit install
```

The hooks run [gitleaks](https://github.com/gitleaks/gitleaks) on every commit,
commit message and push; CI runs it again on the full history. Rules are in
`.gitleaks.toml`. Use a GitHub noreply address as your commit email.

False positive? Add a `gitleaks:allow` comment on that line.

## Layout

| Path | What it is |
|---|---|
| `orca-plugin.json` | Plugin manifest |
| `src/microsandbox-workspace.sh` | The recipe: create, suspend, resume, destroy |
| `recipes/microsandbox.json` | Generated from the script — do not edit |
| `scripts/build-recipe.sh` | The generator |

Orca runs a plugin's recipe commands from the project's repository and does not
tell them where the plugin is installed, so each command in
`recipes/microsandbox.json` carries the whole script. After changing
`src/microsandbox-workspace.sh`:

```sh
shellcheck src/*.sh scripts/*.sh
scripts/build-recipe.sh
orca plugin validate .
```

The script must stay self-contained and run on macOS's `/bin/bash` (3.2).

To try it in Orca without publishing: `orca plugin dev load .`
