# PATH, in the shared order that libexec/lib/tool-path.sh describes.

# Move the given directories to the front of PATH, keeping their order and
# dropping any that do not exist. Entries for the current directory are removed.
function __dotfiles_path_prepend
    set -l front
    for dir in $argv
        test -d $dir; and not contains -- $dir $front; and set -a front $dir
    end
    set -l rest
    for dir in $PATH
        contains -- $dir $front $rest . ./bin; or set -a rest $dir
    end
    set -gx PATH $front $rest
end

test -d $HOME/.bun/bin; and set -gx BUN_INSTALL $HOME/.bun
test -d $HOME/.fly/bin; and set -gx FLYCTL_INSTALL $HOME/.fly
test -d $HOME/.local/share/pnpm; and set -gx PNPM_HOME $HOME/.local/share/pnpm
set -gx GOTOOLCHAIN auto
set -gx GOPATH $HOME/go

# Homebrew on Apple silicon is outside the default PATH until macOS records it
# in /etc/paths.d.
if not type -q brew; and test -x /opt/homebrew/bin/brew
    set -gxa PATH /opt/homebrew/bin /opt/homebrew/sbin
end

# A child `fish -c` keeps the PATH it was given, such as an active virtualenv's.
if status is-login; or status is-interactive; or not contains -- $DOTFILES/bin $PATH
    # $DOTFILES/bin holds the gh identity shim and must stay first. A managed Pi
    # must win over an npm or mise copy.
    set -l dirs $DOTFILES/bin $HOME/.pi/agent/bin $HOME/.local/bin $HOME/bin
    if set -q WORK_PROFILE
        set -q KREW_ROOT[1]; and set -a dirs $KREW_ROOT/bin; or set -a dirs $HOME/.krew/bin
        set -a dirs $HOME/.config/agency/CurrentVersion
    end
    # Interactive shells use `mise activate`, which replaces the shims.
    if not status is-interactive
        set -q MISE_DATA_DIR[1]; and set -a dirs $MISE_DATA_DIR/shims
        or set -a dirs $HOME/.local/share/mise/shims
    end
    __dotfiles_path_prepend $dirs $HOME/.cargo/bin $PNPM_HOME \
        $HOME/.bun/bin $HOME/.opencode/bin $HOME/.fly/bin

    for dir in /usr/local/bin /usr/local/sbin /usr/local/go/bin $GOPATH/bin
        test -d $dir; and not contains -- $dir $PATH; and set -gxa PATH $dir
    end
end
