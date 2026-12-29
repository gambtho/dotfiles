#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  source "$REPO_ROOT/libexec/common.sh"
  printf 'managed\n' >"$TEST_ROOT/source"
}

@test "skip preserves a conflicting file" {
  printf 'local\n' >"$HOME/destination"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config skip apply

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/destination")" = local ]
}

@test "replace changes a conflicting symlink" {
  ln -s "$TEST_ROOT/old" "$HOME/destination"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config replace apply

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/destination" "$TEST_ROOT/source"
}

@test "backup never overwrites an existing backup" {
  printf 'local\n' >"$HOME/destination"
  printf 'older\n' >"$HOME/destination.backup"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config backup apply

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/destination.backup")" = older ]
  run bash -c 'compgen -G "$1/destination.backup.*"' _ "$HOME"
  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/destination" "$TEST_ROOT/source"
}

@test "link creation failure restores the original destination" {
  printf 'local\n' >"$HOME/destination"

  run bash -c '
    source "$1/libexec/common.sh"
    ln() { return 1; }
    reconcile_link "$2" "$3" config replace apply
  ' _ "$REPO_ROOT" "$TEST_ROOT/source" "$HOME/destination"

  [ "$status" -ne 0 ]
  [ "$(cat "$HOME/destination")" = local ]
}

@test "check mode describes replacement without mutation" {
  ln -s "$TEST_ROOT/old" "$HOME/destination"
  local before
  before=$(readlink "$HOME/destination")

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config replace check

  [ "$status" -eq 0 ]
  [ "$(readlink "$HOME/destination")" = "$before" ]
  [[ "$output" == *"Would replace"* ]]
}

@test "invalid policy fails before mutation" {
  printf 'local\n' >"$HOME/destination"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config prompt apply

  [ "$status" -eq 2 ]
  [ "$(cat "$HOME/destination")" = local ]
}

@test "invalid mode fails before mutation" {
  printf 'local\n' >"$HOME/destination"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config skip pretend

  [ "$status" -eq 2 ]
  [ "$(cat "$HOME/destination")" = local ]
}

@test "an already correct link is unchanged" {
  ln -s "$TEST_ROOT/source" "$HOME/destination"

  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config backup apply

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/destination" "$TEST_ROOT/source"
  [ ! -e "$HOME/destination.backup" ]
}

@test "check mode describes a missing link without creating it" {
  run reconcile_link "$TEST_ROOT/source" "$HOME/destination" config backup check

  [ "$status" -eq 0 ]
  [ ! -e "$HOME/destination" ]
  [[ "$output" == *"Would link"* ]]
}

@test "link prompt actions map to non-mutating policies" {
  local action expected
  while IFS=' ' read -r action expected; do
    run link_policy_for_action "$action"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
  done <<'CASES'
s skip
S skip-all
o replace
O replace-all
b backup
B backup-all
x skip
CASES
}

@test "noninteractive bootstrap preserves a real-file conflict" {
  printf 'local\n' >"$HOME/destination"

  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    overwrite_all=false
    backup_all=false
    skip_all=true
    link_managed_file "$2" "$3" interactive
  ' _ "$REPO_ROOT" "$TEST_ROOT/source" "$HOME/destination"

  [ "$status" -eq 0 ]
  [ "$(cat "$HOME/destination")" = local ]
}

@test "interactive bootstrap does not prompt for an already-correct link" {
  ln -s "$TEST_ROOT/source" "$HOME/destination"

  # No /dev/tty is available here, so any attempt to prompt fails loudly
  # instead of silently skipping.
  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    overwrite_all=false
    backup_all=false
    skip_all=false
    link_managed_file "$2" "$3" interactive
  ' _ "$REPO_ROOT" "$TEST_ROOT/source" "$HOME/destination" </dev/null

  [ "$status" -eq 0 ]
  [[ "$output" != *"already exists at"* ]]
  [ "$(readlink "$HOME/destination")" = "$TEST_ROOT/source" ]
}

@test "interactive bootstrap still prompts for a genuine conflict" {
  printf 'local\n' >"$HOME/destination"

  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    overwrite_all=false
    backup_all=false
    skip_all=false
    link_managed_file "$2" "$3" interactive
  ' _ "$REPO_ROOT" "$TEST_ROOT/source" "$HOME/destination" </dev/null

  [[ "$output" == *"already exists at"* ]]
}

@test "relink replaces a different symlink" {
  ln -s "$TEST_ROOT/old" "$HOME/.bash_profile"

  run env HOME="$HOME" bash "$REPO_ROOT/libexec/relink"

  [ "$status" -eq 0 ]
  assert_symlink_target "$HOME/.bash_profile" "$REPO_ROOT/core/shell/bash_profile.symlink"
}

@test "relink preserves and reports a real-file conflict" {
  printf 'local\n' >"$HOME/.bash_profile"

  run env HOME="$HOME" bash "$REPO_ROOT/libexec/relink"

  [ "$status" -ne 0 ]
  [ "$(cat "$HOME/.bash_profile")" = local ]
  [[ "$output" == *"left UNLINKED"* ]]
}

@test "managed_link_pairs enumerates symlink and config mappings, excluding archived paths" {
  local fixture="$TEST_ROOT/fixture"
  mkdir -p "$fixture/core/shell"
  mkdir -p "$fixture/config/nvim"
  mkdir -p "$fixture/config/tool with spaces"
  mkdir -p "$fixture/dir with spaces"
  mkdir -p "$fixture/archived/core"
  mkdir -p "$fixture/.git/core"

  printf 'bash_profile\n' >"$fixture/core/shell/bash_profile.symlink"
  printf 'spaced\n' >"$fixture/dir with spaces/tool.symlink"
  printf 'archived\n' >"$fixture/archived/core/should-not-appear.symlink"
  printf 'git\n' >"$fixture/.git/core/should-not-appear.symlink"

  local pairs=()
  while IFS= read -r -d '' source && IFS= read -r -d '' destination; do
    pairs+=("$source"$'\t'"$destination")
  done < <(managed_link_pairs "$fixture" "$HOME")

  local joined
  joined=$(printf '%s\n' "${pairs[@]}")

  [[ "$joined" == *"$fixture/core/shell/bash_profile.symlink"$'\t'"$HOME/.bash_profile"* ]]
  [[ "$joined" == *"$fixture/dir with spaces/tool.symlink"$'\t'"$HOME/.tool"* ]]
  [[ "$joined" == *"$fixture/config/nvim"$'\t'"$HOME/.config/nvim"* ]]
  [[ "$joined" == *"$fixture/config/tool with spaces"$'\t'"$HOME/.config/tool with spaces"* ]]
  [[ "$joined" != *"archived"* ]]
  [[ "$joined" != *"/.git/"* ]]
}

@test "relink ignores worktrees inside the checkout and repairs links into them" {
  local fixture="$TEST_ROOT/fixture" nested
  mkdir -p "$fixture/core" "$fixture/.git"
  cp -R "$REPO_ROOT/libexec" "$fixture/"
  printf 'main\n' >"$fixture/core/bash_profile.symlink"
  # A worktree has a .git file, a clone a .git directory; neither place is special.
  for nested in .claude/worktrees/one "other place/two"; do
    mkdir -p "$fixture/$nested/core"
    printf 'nested\n' | tee "$fixture/$nested/core/bash_profile.symlink" >"$fixture/$nested/core/retired.symlink"
  done
  printf 'gitdir: elsewhere\n' >"$fixture/.claude/worktrees/one/.git"
  mkdir "$fixture/other place/two/.git"
  ln -s "$fixture/.claude/worktrees/one/core/bash_profile.symlink" "$HOME/.bash_profile"
  # Only the worktree has this one, so there is nothing to repair it with.
  ln -s "$fixture/.claude/worktrees/one/core/retired.symlink" "$HOME/.retired"
  ln -s "$TEST_ROOT/elsewhere" "$HOME/.unrelated"
  mkdir -p "$fixture/config/app" "$fixture/config/clone/.git"

  run env HOME="$HOME" bash "$fixture/libexec/relink"
  assert_symlink_target "$HOME/.bash_profile" "$fixture/core/bash_profile.symlink"
  [ ! -L "$HOME/.retired" ]
  [ -L "$HOME/.unrelated" ]
  assert_symlink_target "$HOME/.config/app" "$fixture/config/app"
  [ ! -L "$HOME/.config/clone" ]

  # The checkout itself may be a worktree, and may sit inside another one.
  run env HOME="$HOME" bash -c 'source "$1/libexec/common.sh"; managed_link_pairs "$2" "$HOME" | tr "\\0" "\\n"' \
    _ "$REPO_ROOT" "$fixture/.claude/worktrees/one"
  [ "${#lines[@]}" -eq 4 ]
}

@test "bootstrap and relink share one link loop while keeping their differing conflict policies" {
  # Both scripts must go through the shared walker — a second bespoke loop is
  # exactly the drift this refactor removed.
  grep -q 'link_managed_pairs "\$DOTFILES_ROOT" "\$HOME" interactive' "$REPO_ROOT/libexec/bootstrap"
  grep -q 'link_managed_pairs "\$DOTFILES_ROOT" "\$HOME" replace-symlinks' "$REPO_ROOT/libexec/relink"

  # bootstrap: interactive conflict still prompts (policy: prompt user)
  printf 'local\n' >"$HOME/destination"
  run env HOME="$HOME" BOOTSTRAP_SOURCE_ONLY=1 bash -c '
    source "$1/libexec/bootstrap"
    overwrite_all=false
    backup_all=false
    skip_all=false
    link_managed_file "$2" "$3" interactive
  ' _ "$REPO_ROOT" "$TEST_ROOT/source" "$HOME/destination" </dev/null
  [[ "$output" == *"already exists at"* ]]

  # relink: same conflict is reported non-interactively, not prompted
  printf 'local\n' >"$HOME/destination2"
  run env HOME="$HOME" bash -c '
    source "$1/libexec/relink"
  ' _ "$REPO_ROOT"
  # Status and a positive marker, not just the absence of the prompt text: an
  # abort before the loop produces no "already exists at" either, so the
  # absence check on its own passes for exactly the failure it should catch.
  [ "$status" -eq 0 ]
  [[ "$output" == *"Creating symlinks for *.symlink files"* ]]
  [[ "$output" != *"already exists at"* ]]
}

@test "next_backup_path reports failure instead of a malformed name when date fails" {
  printf 'old\n' >"$HOME/settings.json"
  printf 'old\n' >"$HOME/settings.json.backup"
  stub_command date 'exit 1'

  # errexit is suspended for callers invoked as an `if !` condition, so
  # next_backup_path must surface a date failure via its own exit status
  # rather than emitting a path built from an empty timestamp.
  run bash -c '
    set -e
    source "$1/libexec/common.sh"
    if candidate="$(next_backup_path "$2")"; then
      printf "REPORTED SUCCESS %s\n" "$candidate"
    else
      printf "REPORTED FAILURE\n"
    fi
  ' _ "$REPO_ROOT" "$HOME/settings.json"

  [[ "$output" == *"REPORTED FAILURE"* ]]
  [[ "$output" != *".backup..1"* ]]
}
