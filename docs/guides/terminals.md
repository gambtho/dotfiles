# Terminals and themes

## Tokyo Night in Windows Terminal

Windows Terminal has no built-in Tokyo Night, so add it once per Windows user to match
Neovim:

1. From WSL, copy the scheme: `clip.exe < ~/.dotfiles/platforms/windows/tokyo-night.wt-scheme.json`.
2. In Windows Terminal, open Settings and choose **Open JSON file**.
3. Paste the scheme into the `"schemes": [ ]` list, with a comma between entries.
4. Under `"profiles"` > `"defaults"`, add `"colorScheme": "Tokyo Night"`, then save.

A profile that sets its own `colorScheme` keeps it.

## Arch desktops

On the personal and work profiles, `dot-install` installs three things:

- **Ghostty**, the default terminal in Plasma. Ctrl+Alt+T opens it after you next
  sign in. This is set once, so a terminal you pick later in System Settings
  stays. Konsole stays installed for Dolphin's terminal panel. Settings shared by
  every machine are in `config/ghostty/config`; put local ones in
  `~/.config/ghostty/local`.
- **Rex**, as a server for your login session. It starts when something connects
  and ends, with its sessions, when you sign out, unless lingering is on for your
  account (`loginctl show-user "$USER" -p Linger`).
- **[Rex Rune](https://github.com/shuv1337/rex-rune)**, an unofficial Linux client
  for Rex, installed in `~/.local/bin` with a launcher. Closing it leaves your
  sessions running.

Rex and Rex Rune are pinned in `config/versions.env`. After an update replaces
Rex, run `make rex-restart` once its sessions are closed. A Rex Rune installed
with pacman is left alone.

## Rex on Windows (WSL)

If Tailscale runs only in WSL, `make rex-forward` lets Rex and NoMachine on
Windows reach your tailnet hosts through localhost ports. It is opt-in; see
[tools/wsl-rex-forward](../../tools/wsl-rex-forward/README.md).
