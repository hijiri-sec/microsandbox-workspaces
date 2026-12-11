# Agent notes

This repository is an Orca plugin. It has one VM recipe. The logic is one bash
script: `src/microsandbox-workspace.sh`. Read the `README.md` for what the
plugin does.

## Generated file

- Do not edit `recipes/microsandbox.json`. `scripts/build-recipe.sh` makes it
  from `src/microsandbox-workspace.sh`.
- After each change to the script, run `scripts/build-recipe.sh`. Commit the
  script and the recipe together.
- CI runs `scripts/build-recipe.sh --check` and fails if the recipe is stale.

## Rules for the script

- The script must run on bash 3.2 (macOS). Do not use `declare -A`, `mapfile`,
  `${var,,}` or other bash 4 features.
- The builder deletes every line that starts with `#` (also after spaces), and every blank line.
  This also applies to lines in multi-line strings, for example a remote
  script for `ssh_ws`. Only bodies of quoted heredocs (`<<'NAME'`) stay.
  Do not put a `#` line or a needed blank line in a multi-line string.
- Each lifecycle command must be 32 KB or less. The builder stops if a
  command is larger.
- On `create` and `resume`, stdout contains only the result JSON. Send all
  other output to stderr.
- The script runs with `set -f`. Pathname expansion is off.
- To add a setting, change three places: the key list and type check in
  `check_settings`, the code that reads it, and the settings table in
  `README.md`.
- A setting that makes the sandbox less safe goes into `HOST_ONLY_KEYS`.
  A repository file must not be able to set it.

## Checks

Run these before each commit:

```sh
shellcheck -s bash src/*.sh scripts/*.sh
scripts/build-recipe.sh --check
pre-commit run --all-files
orca plugin validate .
```

CI does not start a VM. If you change the lifecycle, test it with `msb` on a
Mac: create, suspend, resume, destroy. Use the commands from
`recipes/microsandbox.json` and the `ORCA_*` environment variables that the
script reads.

## Repository rules

- Commits must use a GitHub noreply email. The pre-push hook and CI reject
  other emails.
- The pre-commit hooks need `.gitleaks.private.toml`. See `CONTRIBUTING.md`.
  Do not commit that file.
- Do not add symlinks or binary files. The Orca plugin directory rejects them.
- Write the documentation in simple technical English: short sentences, one
  instruction for each sentence, active voice, no em dashes.
- A release is a `vX.Y.Z` tag. Set the same version in `orca-plugin.json`
  first. A released version stays listed in the plugin directory permanently.
