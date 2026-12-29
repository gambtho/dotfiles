# Microsoft Intune on Arch and CachyOS

On Arch and CachyOS, the `work` profile installs the Intune Portal, the Microsoft
identity broker and Edge from the AUR, and starts the Intune socket and timer. No
other platform or profile is affected, and Arch inside WSL is skipped. Other
Arch-based systems count as Arch, as they do throughout these dotfiles. Without
`paru` or `yay`, and no repository to get `paru` from, it names the package it
skipped and leaves out the rest of the Intune setup; packages it had already
installed stay.

**Get your organization's approval first.** Microsoft doesn't support Intune on
Arch. The community `intune-portal-bin` package makes the Intune services read a
bundled `os-release` file, so they identify the machine as Ubuntu 24.04. That
applies only to those services: `/etc/os-release` and the rest of the system are
unchanged. On CachyOS the package's override misses `/etc/os-release`, so
background check-ins fail with an HTTP 400 error. The normal install adds no
override of its own; the [opt-in setup below](#stricter-intune-policies) covers
those check-ins and the Portal. Ask that the approval covers this, because Intune
then lists the machine as Ubuntu 24.04.

Signing in is never automated. After installing:

1. Restart the machine. The installer never does it for you.
2. Open Microsoft Intune Portal, sign in, and enroll the device.
3. Confirm the device shows as compliant and that work resources open.

`make intune-check` reports whether the services and a Secret Service provider
are running, and whether the last background check-in since you logged in failed.
On KDE that provider is KWallet (`ksecretd`); the installer
[keeps GNOME Keyring from replacing it](keyring.md). Intune stores its registration in
`~/.config/intune/registration.toml`, linked from `~/.local/state/intune/`; the
link points at a missing file until you enroll.

To stop using Intune, unenroll the device first, then turn the services off:

```bash
systemctl --user disable --now intune-agent.timer
sudo systemctl disable --now intune-daemon.socket
```

`dot-install` turns them back on while the machine has the `work` profile.
Nothing removes the packages or your registration for you.

## Stricter Intune policies

Some organizations also require a security key, password rules or Microsoft
Defender. That setup is opt-in, never part of `dot-install`, and runs only on an
Arch machine with the `work` profile. Use it only on a device your organization
has approved:

```bash
make microsoft-corporate
```

It changes these things, and is safe to run again:

- **Identity broker:** builds 3.0.4, because the AUR's 3.0.2 can't use security
  keys. Any newer version you have is kept.
- **Intune launcher:** starts the Portal with the same bundled `os-release` file
  the services use. Without it, enrollment on CachyOS fails with an HTTP 400 error.
- **Background check-ins:** a systemd drop-in,
  `~/.config/systemd/user/intune-agent.service.d/os-release.conf`, gives the
  hourly check-in that file too. If you have your own drop-in there, it's kept.
- **Password rules:** new passwords need 12 characters with a digit, a lowercase
  letter, an uppercase letter and a symbol. Your current password isn't changed,
  and accounts managed by `systemd-homed` keep their own rules.
  The rules go in `/etc/pam.d/common-password`, which Intune reads, and
  `system-auth` includes it. If any of these files isn't what it expects, it changes none
  of them. Each file it changes is first copied to `<file>.dotfiles-backup-<time>`.
- **KWallet:** the broker saves its sign-in in the wallet that goes by the name
  `login`. That name is given to your default wallet, which KDE unlocks when you
  sign in if both use the same password. Don't create a separate wallet called
  `login`: KDE would ask for its passphrase each time you sign in, and `gh` would
  look there for its token. If you already have one, it's kept and used.
- **Defender:** installs `mdatp-bin` from the AUR and starts it. Microsoft doesn't
  support it on Arch.

These steps stay yours:

1. Open Microsoft Intune, sign in with your security key and enroll.
2. Download your organization's Defender onboarding package and run its script
   with `sudo python3`. Never commit it.

`make microsoft-corporate-check` then reports every part without changing
anything. If it says the broker's wallet is locked, unlock it in KWalletManager so
Intune can check in.

If a background check-in failed, start one now instead of waiting for the next:

```bash
systemctl --user start intune-agent.service
```

To undo the background check-in change, delete the drop-in and reload. The first
command keeps the file if it differs from the one the installer adds. An identical
one you made yourself is deleted too, and `make microsoft-corporate` puts it back.
If you set `XDG_CONFIG_HOME`, use that folder in place of `~/.config`:

```bash
cmp ~/.dotfiles/tools/microsoft-corporate/intune-agent-os-release.conf ~/.config/systemd/user/intune-agent.service.d/os-release.conf && rm ~/.config/systemd/user/intune-agent.service.d/os-release.conf
systemctl --user daemon-reload
```

To undo the password rules, keep a root shell open until changing a password works
again. First list the backups. The installer makes one of each file before changing
it, and all from one run end in the same time:

```bash
ls /etc/pam.d/system-auth.dotfiles-backup-* /etc/security/pwquality.conf.dotfiles-backup-*
```

Restore only the files listed for that run. One that isn't listed wasn't changed, so
skip its command. If you know a backup was deleted, stop there, because these steps
can't bring that file back:

```bash
sudo cp -p /etc/security/pwquality.conf.dotfiles-backup-<time> /etc/security/pwquality.conf
sudo cp -p /etc/pam.d/system-auth.dotfiles-backup-<time> /etc/pam.d/system-auth
```

Delete `/etc/pam.d/common-password` only if the installer printed
`Creating /etc/pam.d/common-password`. If you aren't sure, leave it. This command
keeps the file while `system-auth` still uses it, because deleting it then would
stop every password change:

```bash
sudo awk '/common-password/ { used = 1 } END { exit used }' /etc/pam.d/system-auth && sudo rm /etc/pam.d/common-password
```
