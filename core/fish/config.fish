# ~/.config/fish/config.fish -- managed by dotfiles.
#
# Every fish reads this file, including `fish -c` from scripts and editors, so
# only PATH and environment load unconditionally. Machine-local settings belong
# in ~/.config/fish/local.fish, which loads last.
# CI runs Ubuntu's fish, which is older than the pinned one; keep it working.

test -n "$DOTFILES"; or set -gx DOTFILES $HOME/.dotfiles

set -l profile personal
test -r $HOME/.dotfiles-profile; and read -l line <$HOME/.dotfiles-profile
and set profile (string trim -- $line)
set -e WORK_PROFILE
set -e SERVER_PROFILE
switch "$profile"
    case work
        set -gx WORK_PROFILE 1
    case server
        set -gx SERVER_PROFILE 1
end

source $DOTFILES/core/fish/path.fish
source $DOTFILES/core/fish/env.fish
status is-interactive; and source $DOTFILES/core/fish/interactive.fish

if set -q WORK_PROFILE
    for file in $DOTFILES/work/*.fish
        source $file
    end
end

test -r $HOME/.config/fish/local.fish; and source $HOME/.config/fish/local.fish
true
