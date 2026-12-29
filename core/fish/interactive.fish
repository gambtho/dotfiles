set -g fish_greeting
isatty stdin; and set -gx GPG_TTY (tty)

# Functions and completions load on first use. A file of the same name in
# ~/.config/fish still wins, and packaged completions win over ours.
contains -- $DOTFILES/core/fish/functions $fish_function_path
or set -g fish_function_path $fish_function_path[1] $DOTFILES/core/fish/functions $fish_function_path[2..]
contains -- $DOTFILES/core/fish/completions $fish_complete_path
or set -ga fish_complete_path $DOTFILES/core/fish/completions

source $DOTFILES/core/fish/abbreviations.fish

type -q mise; and mise activate fish | source

if type -q starship; and test "$TERM" != dumb
    if not set -q STARSHIP_CONFIG[1]; and not test -e $HOME/.config/starship.toml
        set -gx STARSHIP_CONFIG $DOTFILES/config/starship.toml
    end
    starship init fish | source
end

# Offer to unlock a locked GNOME Login keyring before the first prompt. Startup
# has finished by then, so Ctrl-C cancels only the password. KDE unlocks KWallet
# at login, and agent-created terminals set DOTFILES_KEYRING_PROMPT=0.
if test (uname) = Linux; and isatty stdin; and isatty stderr
    and test "$DOTFILES_KEYRING_PROMPT" != 0
    and test -z "$CI$GH_PROMPT_DISABLED"
    and not string match -q '*KDE*' -- "$XDG_CURRENT_DESKTOP"
    and test -r $DOTFILES/libexec/keyring; and test -x /usr/bin/python3
    function __dotfiles_keyring_startup --on-event fish_prompt
        functions -e __dotfiles_keyring_startup
        # fish switches Ctrl-Z off for itself; the helper needs it to cancel.
        stty susp ^Z 2>/dev/null
        /usr/bin/python3 $DOTFILES/libexec/keyring startup
    end
end
