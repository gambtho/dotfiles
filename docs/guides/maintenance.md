# Updating and maintaining

## Updates

```bash
bin/dot-update    # pull main, then update packages, runtimes and AI tools; restore Neovim plugins to the tracked lockfile
make check        # run syntax, lint, tests, and AI config validation
```

`bin/dot-update` fast-forwards the checkout first. It stops if the checkout isn't
on `main` or has tracked changes other than unstaged edits to the two login
profiles. It then runs the pulled `bin/dot-install`, which runs
`nvim --headless "+Lazy! restore" +qa` to restore plugins from `config/nvim/lazy-lock.json`.
It never advances the lockfile itself.

On a machine that still logs in with zsh, `dot-update` and `make skills-update` stop
before the update that removes the zsh configuration, and say how to switch to fish.

Put machine-specific login settings in `~/.zprofile.local` for zsh or
`~/.bash_profile.local` for Bash. The managed profiles source these files if
present. The local files aren't tracked.

Apps such as Docker Desktop may append PATH lines to `~/.zprofile` or
`~/.bash_profile`. Those paths are symlinks to tracked files. If `dot-update`
warns about either file, run `git diff HEAD -- core/shell/` from the checkout.
Move only your local lines into the corresponding `.local` file, then restore
the tracked file after checking that you've saved what you need. An update can proceed without moving
the lines if Git can keep the edits in place. If Git refuses the pull because
upstream also changed the profile, move the lines and rerun `bin/dot-update`.

To update Neovim plugins, open Neovim and run `:Lazy update`, review the change to
`config/nvim/lazy-lock.json`, and commit it.

Run `make check` before pushing changes. Installer tests use temporary home
directories and stubbed commands, so they verify behavior without changing the
developer machine. Bats and Python suites run in parallel, one job per CPU
(Bats needs GNU `parallel`); `make check JOBS=1` runs them one at a time.

## Dependency pins

Run `make pins` to list every version pinned in `config/`. Run `make pins-check`
to query upstreams without changing files.
Run `make pins-update` to select mise upgrades interactively,
run the full test suite, and display the resulting version diff for review.
Run `make pins-advisories` to check exact repository-owned versions against
[OSV](https://osv.dev/). The `pinned advisories` workflow runs this scan weekly
and by manual dispatch; it keeps one issue in step with the open advisories,
closing it when none are left, and fails only when it finds one the issue didn't list. A separate job opens, updates, or closes one **Agent CLI pins behind** issue based on stable releases published at least seven days ago. Preview it locally with `bash libexec/versions check-agent-clis`. Neither job opens PRs; they use only the Actions `GITHUB_TOKEN`.
Checksum-reviewed artifacts such as Rex still require a manual
version/digest update. On a Linux lane worker, `dot-update` replaces the pinned
Rex binary but never restarts the running server.
From a Rex terminal, run `BROWSER=rex-open az login --tenant <id>` to open the Azure sign-in page on the Rex client.
Once the `lanes` and `coordinators` sessions are idle, run `make rex-restart`; use `FORCE=1` only for
an explicitly approved interruption. The target verifies the server version, and
the tailnet listener where the service has one, before returning.
The Kubernetes channel is operator-selected: `pins-update` reports Kubernetes channel drift against
upstream but never rewrites `KUBERNETES_CHANNEL` itself — choose and edit a
compatible minor in `config/versions.env` by hand.

## Reaping merged worktrees

`bin/git-worktree-gc` removes linked worktrees whose branch has already landed.
Because `bin` is on `PATH`, Git resolves it as a subcommand:

```bash
git worktree-gc                          # dry run: print the plan, change nothing
git worktree-gc --yes                    # remove the worktrees it listed
git worktree-gc --yes --delete-branches  # and delete their branches
```

Merge detection reads `git branch --merged` *and* `gh pr list --state merged`.
The second source is what makes it useful in a squash-merge repository, where
a shipped branch is never an ancestor of `main` and ancestry alone reports
almost everything as unmerged. Without `gh`, the script says so and falls back
to ancestry rather than reporting a clean sweep.

A branch counts as landed only if its latest commit was part of the merged pull
request, so a reused name or work added after the merge keeps its worktree. So does a
branch with no commits yet. The plan lists each worktree it keeps and why.

The main worktree, the one you are standing in, detached-HEAD worktrees, and
anything with uncommitted changes are never removed. Locked worktrees are
skipped unless `--include-locked`, which unlocks each before removing it.

## Repository rules

`bin/` is exported ahead of system directories, including for child processes.
Its exact public inventory is `az-remote-login`, `dot-install`, `dot-update`,
`gh`, `git-identity`, and `git-worktree-gc`.
`tests/repository_hygiene.bats` rejects extra files, directories, and dangling
symlinks. Public additions require an explicit inventory change and
justification; routine maintenance tooling and sourced libraries belong in
repository-owned `libexec/`, never on PATH.
`gh` is an intentional override for identity routing and must retain PATH
precedence. Common system command names are reserved, including non-executable
files and dangling symlinks at those names.
Do not solve collisions by moving all of `bin/` later in PATH. Shell-loading tests verify both system `install` and the `gh` override.

In addition:

- Active configuration must not discover files under `archived/`.
- Machine-local files use a `.local` suffix and remain ignored.
- Generated backups and binaries larger than 5 MiB are not tracked.
- Historical artifacts belong in release storage or a dedicated archive repository.
