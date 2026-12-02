# Security policy

## Reporting a vulnerability

Please do not open a public issue. Report it privately instead:
[Report a vulnerability](https://github.com/hijiri-sec/microsandbox-workspaces/security/advisories/new)
(GitHub private vulnerability reporting).

Include what you found, how to reproduce it, and the impact you expect.
You will get a first answer within 7 days. Fixes are disclosed through a
GitHub security advisory, with credit if you want it.

## Supported versions

The project is not yet released. Only the latest commit on `main` gets fixes.

## Scope

Sandbox escapes, leaks of host credentials or files into a workspace, and
anything that lets one workspace reach another are in scope. Bugs in
[microsandbox](https://github.com/superradcompany/microsandbox) or
[Orca](https://orca.dev) themselves belong in those projects.
