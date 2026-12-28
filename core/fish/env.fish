if type -q nvim
    set -gx EDITOR nvim
else if type -q vim
    set -gx EDITOR vim
else if type -q vi
    set -gx EDITOR vi
else
    set -e EDITOR
end

set -gx CLICOLOR 1
set -q PI_HYPERLINKS; or set -gx PI_HYPERLINKS 1

# On WSL with Windows interop on, open URLs in the Windows browser.
if not set -q BROWSER[1]; and test -x /mnt/c/Windows/System32/rundll32.exe
    for file in /proc/sys/fs/binfmt_misc/WSLInterop /proc/sys/fs/binfmt_misc/WSLInterop-late
        if test -r $file; and read -l state <$file; and test "$state" = enabled
            set -gx BROWSER '/mnt/c/Windows/System32/rundll32.exe url.dll,FileProtocolHandler %s'
            break
        end
    end
end
