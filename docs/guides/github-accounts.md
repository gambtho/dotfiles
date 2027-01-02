# Multiple GitHub accounts

Repositories are routed to a GitHub identity by **remote owner**, not by
per-repo configuration you have to remember to set. `core/git/identity-owners`
is a tracked, non-secret map of `owner slug`. The tracked map ships with only
the primary account; a machine with a second account adds it there — or, to
keep the pairing off the public record, in the gitignored
`identity-owners.local` (see [Per-machine identity roles](#per-machine-identity-roles)):

```
gambtho default
alt     alt
```

The `default` slug means "use the stock `~/.config/gh` and `~/.gitconfig.local`
— nothing extra to provision." Any other slug (`alt`) requires two
machine-local files that this map alone does not create:
`~/.gitconfig.<slug>` and a `~/.gh-<slug>` config directory. That split is
deliberate: the map says which owners this machine *knows about*, independent
of whether they are actually set up, so tooling can tell "unmapped and
unrelated" apart from "known identity but not provisioned."

**How routing works.** `make relink` generates one
`includeIf "hasconfig:remote.*.url:..."` block per non-default owner in the
**active** map into the gitignored `~/.gitconfig.identity-routes`, which
`core/git/gitconfig.symlink` includes. Generated rather than tracked because the
map is per-machine: a hardcoded owner would name the wrong account on a machine
that flips the roles, leaving the other identity silently unrouted. Re-run
`make -C "${DOTFILES:-$HOME/.dotfiles}" relink` after changing the map. Each block
pulls in `~/.gitconfig.<slug>` only for repositories with a matching remote. That
include path is gitignored and machine-local — the tracked template lives at
`core/git/gitconfig.secondary.symlink.example`, which is slug-agnostic.
`make bootstrap` renders it per non-`default` slug into
`core/git/gitconfig.<slug>.symlink` (relinked to `~/.gitconfig.<slug>`); to do
it by hand, copy the template, replace `IDENTITY_SLUG` with the slug, and fill
in the real name, email, and absolute signing-key path.

`bin/gh` is a PATH shim (installed ahead of the real `gh`) that resolves `-R`/`--repo` first, then `GH_REPO`, and otherwise
the current repository's remote owner, then exports `GH_CONFIG_DIR` before
exec'ing the real binary — so `gh` behaves correctly outside a checkout and
from scripts, editors, and AI tool shells, not just interactive shells. It
refuses to run rather than guess when the current repository is the source of
routing and has remotes under two different mapped owners.
`gh auth setup-git` writes to `~/.gitconfig.local` unless `GIT_CONFIG_GLOBAL` is already set; `auth login` is not redirected because its helper reads influence credential-store selection. Login leaves Git's config alone when it finds gh's own helper, which the tracked config sets; if it changes a tracked global config anyway, the shim says so and how to undo it without losing earlier edits. Only the shim does this: a shell without `~/.dotfiles/bin` first on PATH (such as a plain `ssh host 'gh ...'` to an account that logs in with Bash) runs the real `gh`, which writes through `~/.gitconfig` into the tracked file.

`GH_CONFIG_DIR` also partitions **non-repo** `gh` state, not just
credentials: inside a secondary-identity repository, `gh extension list` and
similar commands see that identity's config dir. `gh` extensions installed
under the default identity are not visible there and must be installed again
per identity.

`bin/git-identity` is the diagnostic: run it inside a repository to see which
owner/identity applies and whether it's usable (provisioned, token valid,
transport supported). It's the fastest way to check "why is this behaving
oddly". When an identity is mapped but not provisioned, it — like `bin/gh` and
the pre-push guard — prints the commands that finish provisioning rather than
just naming the gap: `make -C <dotfiles-root> relink` when the identity file is
authored but not yet linked into `$HOME`, `make -C <dotfiles-root> bootstrap`
when it hasn't been authored at all, and
`GH_CONFIG_DIR=$HOME/.gh-<slug> gh auth login --web --scopes repo,workflow,read:public_key` for a missing
`gh` config dir (swap `read:public_key` for this machine's own scope; see
[Signing in on more than one machine](#signing-in-on-more-than-one-machine)).
The emitted dotfiles root is resolved and shell-escaped, so the
repair works from an unrelated repository with spaces in the dotfiles path.
Use `make -C "${DOTFILES:-$HOME/.dotfiles}" bootstrap` when provisioning manually
from outside the checkout.

`NOT ROUTED` — the identity is provisioned but git resolves a different
`user.email` or `user.signingKey` — has two causes with opposite repairs, and
the diagnostic names whichever applies: a missing conditional include (fixed by
`make -C "${DOTFILES:-$HOME/.dotfiles}" relink`), or a `local`/`worktree`-scope
value set in the repository itself, which outranks every include and is fixed
by `git config --local --unset
user.email`. The pre-push guard names the same cause when it blocks.

A global `pre-push` hook (`core/git/git-hooks.symlink/pre-push`) double-checks
before every push: if the destination owner resolves to a provisioned
identity, it blocks the push when the effective `user.email` or
`user.signingKey` doesn't match what that identity expects. This is the last
line of defense against pushing under the wrong account even if `bin/gh` was
bypassed or the repo's local config drifted.

**Unsupported and detected, not silently mishandled:**
- **SSH remotes** for a routed identity. Git never invokes a credential
  helper over SSH, and `user.signingKey` doesn't select an SSH auth key, so
  SSH remotes bypass this whole mechanism. `bin/git-identity` reports
  `UNSUPPORTED` and tells you to re-point the remote at its `https://` URL.
- **Mixed-owner repositories** (remotes under two different mapped owners,
  e.g. a fork with `origin` under one owner and `upstream` under another).
  `hasconfig` matches any configured remote, not the push target, so this
  can't be routed unambiguously. `bin/gh` refuses to run in either direction.
  The pre-push guard is narrower: it only blocks pushing to the *default*
  owner from a repo whose effective identity resolves to the secondary (the
  fork case) -- pushing to the secondary owner is allowed, since routing
  correctly resolved to that identity. Use an explicit `GH_CONFIG_DIR` (and
  `GH_REPO` if needed) instead.
- **Owner casing.** GitHub owner names are case-insensitive, but git's own
  `includeIf hasconfig:` matching is not, so a differently-cased clone (e.g.
  `Alt/repo`) won't pick up the include -- the repo's effective identity
  stays the default. `bin/gh` and the pre-push guard still fold case when
  resolving the destination owner, so they recognise the mismatch and refuse
  rather than silently pushing under the wrong account.

**Manual provisioning steps** (also driven interactively by `make bootstrap`'s
secondary-identity prompt, which fills in the template but does not run
either of these for you):

1. Authenticate `gh` into the identity's own config directory, with the
   scopes this design's credential helper needs, plus this machine's own
   read-only scope (see
   [Signing in on more than one machine](#signing-in-on-more-than-one-machine)):
   ```bash
   GH_CONFIG_DIR=$HOME/.gh-alt gh auth login --web --scopes repo,workflow,read:public_key
   ```
2. Generate an SSH key registered on the second GitHub account **as a signing
   key** (Settings → SSH and GPG keys → New SSH key → key type "Signing Key"),
   then add it to `~/.ssh/allowed_signers` so local `git log --show-signature`
   and `git verify-commit` can verify it:
   ```bash
   ssh-keygen -t ed25519 -C "you@example.com" -f ~/.ssh/id_ed25519_alt
   echo "you@example.com $(cat ~/.ssh/id_ed25519_alt.pub)" >> ~/.ssh/allowed_signers
   ```
   Point `signingKey` in `~/.gitconfig.alt` at the **absolute path** to the
   `.pub` file — git does not expand `~` for this setting on every platform.

## Per-machine identity roles

`core/git/identity-owners` records *roles* — which account is this machine's
ambient default, and which need their own routed identity. Roles differ between
machines: an account that is secondary on one may be the ambient default on
another. Four sources are consulted, highest precedence first, and the first one
that exists **replaces** the others outright (they are never merged):

| Source | Scope |
| --- | --- |
| `$IDENTITY_MAP_FILE` | explicit override, for tests and one-offs |
| `core/git/identity-owners.local` | this machine only (gitignored) |
| `core/git/identity-owners.<profile>` | machines sharing that `~/.dotfiles-profile` |
| `core/git/identity-owners` | the shared default |

Replace rather than merge is deliberate: merging would let a machine silently
inherit another machine's roles, which is the failure this design exists to
prevent. List every owner the machine should know — one you leave out becomes
unmapped, so nothing routes it and nothing blocks it.

`make bootstrap` first offers to provision each non-`default` slug in the map
already in effect, rendering `gitconfig.secondary.symlink.example` into
`core/git/gitconfig.<slug>.symlink` (gitignored) and pointing you at
`GH_CONFIG_DIR=$HOME/.gh-<slug> gh auth login --web --scopes repo,workflow,read:public_key`.
It then offers to write the local map; you can also copy
`identity-owners.local.example` by hand. If you add accounts there, run
`make bootstrap` again to provision them.
Which account is secondary differs per machine, so the prompts follow the map
rather than a fixed account name. `bin/git-identity` prints the map
actually in effect, which is the first thing to check when routing surprises you
on a particular machine.

Provisioning is two independent halves, and an identity is only usable with
both: the git include (`core/git/gitconfig.<slug>.symlink`, authored by
`make bootstrap` and linked into `$HOME` by its symlink step — `make relink`
re-links it on its own) and the `gh` config dir (`$HOME/.gh-<slug>`, created
only by that `gh auth login`). Bootstrap authoring the file does not link it,
so a run interrupted between those two steps leaves an identity that exists in
the repo but not in `$HOME`.

## Signing in on more than one machine

GitHub keeps only a few GitHub CLI tokens for each account and set of scopes.
When you sign in again, it can revoke an idle token with the same scopes, so
signing in on one machine can sign another machine out.

Give each machine one extra read-only scope that no other machine uses, and pass
it to every `gh auth login` on that machine. For example, on one machine:

```bash
gh auth login --hostname github.com --web --scopes read:public_key
```

Other read-only scopes for other machines: `read:gpg_key`,
`read:ssh_signing_key`, `read:project`. Where a command already passes
`--scopes repo,workflow`, add the extra scope to that list. `gh auth status`
lists a token's scopes, so you can see which one a machine already uses.
Use the browser (`--web`): a pasted token keeps its own scopes. If you let `gh`
upload an SSH key, it adds `admin:public_key`, which covers `read:public_key`, so
pick a different extra scope on that machine.

Sign in one machine at a time, and run `gh auth status` on it, with the same
`GH_CONFIG_DIR` you signed in with, before you move to the next. Don't run `gh auth logout` first.

## Commit messages

The global `commit-msg` hook (`core/git/git-hooks.symlink/commit-msg`) removes
`Co-authored-by` trailers from every commit, in every repository, including ones that
name real people. This is deliberate. To keep a co-author on one commit, skip the hook with
`git commit --no-verify`, which also skips the repository's other commit hooks.
