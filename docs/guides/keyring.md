# Linux credential keyring

GitHub CLI normally uses the system credential store. If that store is unavailable
or locked, `gh auth login` can fall back to saving its token in a plaintext file.
On APT-based Linux, provisioning installs GNOME Keyring and system-Python D-Bus
bindings in a separate `--no-install-recommends` APT call. This does not add the recommended PAM
integration or change recommendation policy for other packages. Existing PAM
configuration is left alone. GNOME Keyring still requires some GTK libraries;
a graphical display, Seahorse, and a desktop session are not required by these
commands. macOS continues to use its native Keychain.

On Arch, the `gnome-keyring` package can take over from KWallet, so sign-ins saved
in KWallet look missing. It has two ways in: a user socket that is on by default, and
a D-Bus file that starts it for the first program to ask for a password. With lingering
on, that program can be a service running before you log in. On Plasma, while KWallet is
handling passwords, `dot-install` masks the socket and its service and adds
`~/.local/share/dbus-1/services/org.freedesktop.secrets.service`, which makes such an
early request fail instead. A different file already there is left alone. Services that
need a password from KWallet still have to wait until you log in.

If GNOME Keyring is already in charge and its socket isn't masked, the installer changes
nothing, since GNOME Keyring may hold passwords you need. To switch to KWallet, mask it,
rerun `dot-install`, then restart the computer. Logging out isn't enough when lingering
is on:

```bash
systemctl --user mask gnome-keyring-daemon.socket gnome-keyring-daemon.service
```

Passwords saved in GNOME Keyring stay there; they don't move to KWallet.

The D-Bus file applies to every desktop you sign in to. To use GNOME Keyring instead,
including after moving to GNOME, undo both and restart the computer. If you set
`XDG_DATA_HOME`, the file is in that folder instead of `~/.local/share`:

```bash
rm ~/.local/share/dbus-1/services/org.freedesktop.secrets.service
systemctl --user unmask gnome-keyring-daemon.socket gnome-keyring-daemon.service
```

From the dotfiles checkout, explicitly unlock an **existing Login keyring**:

```bash
make keyring-check
make keyring-unlock
make keyring-check
```

`keyring-check` does not activate a provider or read stored passwords. It exits
zero when the login keyring is unlocked, or nonzero with a diagnostic when it is
locked, absent, inactive, unsupported, or the session bus is unavailable.
`keyring-unlock` may request native D-Bus activation; it never starts another
keyring daemon itself. It skips the password prompt if already unlocked, otherwise
reads a hidden password from your controlling terminal. It refuses noninteractive
or unhidden input. No password is saved in files, shell history, arguments, or
environment variables. Passwords do remain in process memory while used.

The unlock is shared by clients on the **same user session bus**, including other
terminals and background tools. On Linux, an interactive foreground fish or zsh terminal
prompts with hidden input **only while the existing Login keyring is locked**,
before the first prompt. Already-unlocked terminals stay silent, and KDE sessions
never prompt because KWallet unlocks at login.
Inspection/native activation has a two-second overall limit; entering the password
has no time limit, followed by a ten-second unlock limit. No password is saved
unless you opt in to the TPM or WSL boot unlock below. macOS Keychain is unchanged.

Ctrl-C or Ctrl-Z cancels the one password attempt without stopping shell
initialization. A later terminal may offer another attempt. Simultaneous terminals
never compete for password input: only one prompts and others continue silently.
If you do not see a prompt (another, possibly unseen terminal may hold it), run
`make keyring-unlock` explicitly in your terminal. Missing dependencies, an absent
keyring/bus, an unsupported provider, or unsafe/missing private runtime storage
silently skip automatic prompting; `make keyring-check` provides diagnostics.

Set `DOTFILES_KEYRING_PROMPT=0` **before creating a shell** to disable automatic
password input. Automation that creates interactive terminals must set it before
starting the shell; terminal checks cannot reliably identify every agent.
Noninteractive shells, `zsh -ic` command shells, non-terminal input/output, CI, and
shells with `GH_PROMPT_DISABLED` set do not prompt.

The `gh` identity wrapper never prompts for a keyring password. On Linux it uses a
bounded, nonactivating check for likely keyring-dependent calls and exits **6** with
an explicit unlock command when the GNOME keyring is locked, inactive or unavailable.
All existing identity routing (including explicit `GH_CONFIG_DIR`) still applies.
Help/version/completion and supported local config/alias operations pass through.
To prevent plaintext fallback, `gh auth login` requires an unlocked keyring even
when a token override or plaintext credential already exists. Other Secret Service
providers are left to native `gh`; this helper does not switch them.

This guard is deliberately conservative, not a replacement credential resolver:
ordinary calls with any supported token environment variable or an `oauth_token`
key in the effective `hosts.yml` delegate to native `gh`, as do unconfigured clients.
A token for another host or plaintext for another account can therefore suppress
the hint in mixed setups; native `gh` behavior, including possible waits, remains.
No tokens are migrated or printed. The preflight preserves stdin and writes refusal
messages only to stderr, including for Git credential requests. Git itself may
then try its own username/password prompt; use `GIT_TERMINAL_PROMPT=0` in automation
when that fallback must be disabled. Credential `store`/`erase` remain native no-ops.

WSL requires systemd and a working user session bus; installing dependencies alone
does not establish a bus in an already-running shell. The helper uses
`/usr/bin/python3` because APT's Gio bindings are not necessarily available to a
mise-managed Python. Main-checkout shell, wrapper and skill resources are linked
live: stop Pi before integrating this change there; do not deploy from a worktree.

On Azure Linux 3, the default repositories do not provide GNOME Keyring.
`keyring-init` and `keyring-unlock` cannot install a provider. If you already
manage GNOME Keyring, system-Python Gio bindings, and a user D-Bus session
separately, run `make keyring-check` before signing in with the wrapper. Otherwise
use a host with the secure credential store configured for interactive sign-in.

On a fresh Linux host with those dependencies and a working user session bus,
create the missing GNOME login keyring in a foreground human terminal:

```bash
make keyring-init
```

Type a nonempty new keyring password twice at the hidden prompts. Initialization
leaves the login keyring unlocked and sets it as the default collection. It refuses
an existing login keyring without changing it, nonterminal input, an unusable bus,
and other Secret Service providers. Passwords cannot be supplied as arguments or
environment variables. A mismatch or cancellation at either password prompt aborts
without creating a keyring. A failure or interruption once creation is requested
may leave a keyring behind; run `make keyring-check` and inspect the reported state
before further action. Initialization never retries, resets or deletes partial state.

`keyring-check` and `keyring-unlock` still never create a missing keyring. No command
resets passwords, replaces or deletes keyrings, switches providers, or migrates
tokens. Creation and headless unlock use GNOME-specific internal APIs; an incompatible
provider/version produces an error, with no fallback to `gnome-keyring-daemon --unlock`.

After unlocking, reauthenticate interactively for each GitHub identity that was
using plaintext storage, from a repository routed to that identity (or with its
explicit `GH_CONFIG_DIR`). Keep this machine's own extra scope (see
[Signing in on more than one machine](github-accounts.md#signing-in-on-more-than-one-machine)),
sign in one machine at a time, and don't log out first:

```bash
gh auth login --hostname github.com --web --scopes read:public_key
gh auth status --hostname github.com
```

For a routed identity, use `--scopes repo,workflow,read:public_key`.

Confirm that status reports `(keyring)`. Do not use `--insecure-storage` or
`--show-token`. Existing plaintext credentials are not automatically migrated by
the dotfiles installer.

For an opt-in real-provider smoke test, after installing the Linux dependencies:

```bash
/usr/bin/python3 tests/keyring_smoke.py
```

It uses a disposable keyring, an isolated session bus without service activation,
and temporary HOME/XDG paths. Ordinary Python tests use fakes and need neither
GI nor a running keyring. No test uses your production keyring or restarts services.

## Unattended unlock at boot (TPM)

On a Linux machine with a TPM (`/dev/tpmrm0`), such as the coordinator VM, the
login keyring can unlock itself at every boot, so `gh` and `git push` work after
an unattended restart. From the main checkout, once, after the login keyring exists:

```bash
make keyring-seal
sudo reboot
# after the restart, without unlocking anything:
make keyring-check
gh api user --jq .login
```

`keyring-seal` refuses without a TPM or an existing login keyring. It reads the
keyring password from a hidden prompt and, with sudo, seals it to this machine's
TPM with `systemd-creds encrypt --with-key=tpm2 --tpm2-pcrs=` into
`/etc/credstore.encrypted/dotfiles-keyring`. No PCRs are bound, so Secure Boot
database updates do not break it. It then installs and enables the system unit
`dotfiles-keyring-unlock.service`, with this checkout's absolute path, and runs it
once. At boot, systemd decrypts the password into that service's private credential
directory and `libexec/keyring boot-unlock`, running as you, unlocks the existing
login keyring with the same checks as `keyring-unlock`. It reads the password only
from there, never from arguments or the environment, retries briefly while the
Secret Service starts, and never creates a keyring. On failure it logs one line,
the keyring stays locked and `make keyring-unlock` works as before; the `gh`
refusal then also names `systemctl status dotfiles-keyring-unlock`. Re-run
`make keyring-seal` after changing the keyring password or rebuilding the machine.

What this protects against: a raw copy of the disk, or the disk attached to another
machine, gets the sealed file and the encrypted keyring but no TPM to open them.
What it does not stop: root, a cloud run-command, or any shell as you. That shell
can read the token from the unlocked keyring, as it can today after a manual unlock,
and can also recover the keyring password while the unlock runs. A cloud restore that
carries the virtual TPM state may unseal it; that takes rights over the VM.

To undo it:

```bash
sudo systemctl disable dotfiles-keyring-unlock.service
sudo rm /etc/systemd/system/dotfiles-keyring-unlock.service /etc/credstore.encrypted/dotfiles-keyring
sudo systemctl daemon-reload
```

## Unattended unlock on WSL (Windows DPAPI)

WSL has no TPM of its own, but Windows does. On WSL, Windows can keep a copy of the
keyring password protected by DPAPI under your Windows user, and the login keyring
unlocks itself each time the WSL distribution starts. This does not start WSL. Where
a Windows logon task already starts WSL (with systemd and linger enabled), signing in
to Windows is the only step after a restart. From the main checkout, once, after the
login keyring exists:

```bash
make keyring-seal-windows
# then restart Windows (or run `wsl --shutdown` from Windows), sign in, and in a
# new WSL shell, without unlocking anything:
make keyring-check
gh api user --jq .login
```

`keyring-seal-windows` refuses outside WSL, without
`/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe`, or without an
existing login keyring. It reads the keyring password from a hidden prompt and
passes it on stdin, never in arguments or the environment, to `powershell.exe`,
which encrypts it with `ConvertTo-SecureString | ConvertFrom-SecureString` into
`%LOCALAPPDATA%\dotfiles\keyring.dpapi`. It then installs and enables the user unit
`~/.config/systemd/user/dotfiles-keyring-unlock.service`, with this checkout's
absolute path, and runs it once. No sudo is needed. When WSL starts, the unit runs
`libexec/keyring boot-unlock`, which, only when run as that unit, asks
`powershell.exe` to decrypt the copy and reads the password from its output. It
retries for about a minute while Windows interop and your Windows profile come up,
then unlocks the existing login keyring with the same checks as the TPM path: one
attempt, never a new keyring. On failure it logs one line, the keyring stays
locked, `make keyring-unlock` works as before and the `gh` refusal also names
`systemctl --user status dotfiles-keyring-unlock`. Re-run `make keyring-seal-windows`
after changing the keyring password or your Windows profile is reset. There is one
copy per Windows user, so this suits one WSL distribution that uses the dotfiles
keyring; sealing from a second distribution replaces the first one's copy.

What this protects against: a copy of the WSL disk alone gets nothing, because the
password copy lives in the Windows profile. A copy of the whole Windows disk cannot
decrypt it without your Windows sign-in (or a domain DPAPI recovery key, where one
exists). What it does not stop: any process running as you, in WSL or Windows, can
ask Windows to decrypt the copy and so recover the keyring password, as well as read
the token from the unlocked keyring as it can today.

To undo it:

```bash
systemctl --user disable --now dotfiles-keyring-unlock.service
rm ~/.config/systemd/user/dotfiles-keyring-unlock.service
systemctl --user daemon-reload
/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoProfile -Command \
  'Remove-Item "$env:LOCALAPPDATA\dotfiles\keyring.dpapi"'
```
