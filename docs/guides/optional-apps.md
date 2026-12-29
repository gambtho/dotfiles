# Finish setting up the optional apps

`make apps` installs packages. These steps stay manual because they need a download, a sign-in or a choice. They were worked out on CachyOS with Plasma.

## EVE Online

Choose the `eve` group. It runs CCP's Windows launcher through `umu-launcher` and CachyOS's Proton. Steam isn't needed.

1. Download the Windows launcher from [eveonline.com](https://www.eveonline.com/download).
2. Run the installer, with your download's name in place of `SETUP.exe`:

   ```bash
   WINEPREFIX="$HOME/Games/eve" \
     PROTONPATH=/usr/share/steam/compatibilitytools.d/proton-cachyos-slr \
     umu-run "$HOME/Downloads/SETUP.exe"
   ```

3. Start the launcher later with the same two variables and this program:

   ```text
   ~/Games/eve/drive_c/users/steamuser/AppData/Local/eve-online/eve-online.exe
   ```

To bring settings from a Windows PC, install the game to the same Windows path as before. EVE names its settings folder after that path: `C:\CCP\EVE` becomes `c_ccp_eve_tq_tranquility`. The folders are in `~/Games/eve/drive_c/users/steamuser/AppData/Local/CCP/EVE`. With EVE closed, copy your `core_char_*.dat` and `core_user_*.dat` files into the matching folder.

## EVE Preview Manager

[EVE Preview Manager](https://epm.sh/) shows live previews of several EVE clients and switches between them with hotkeys. It comes from Flathub, which `dot-install` sets up on the `personal` and `work` profiles. On another profile, [set up Flatpak and Flathub](https://flathub.org/setup) first:

```bash
flatpak install flathub com.evepreview.manager
```

## pyfa

Download the AppImage from [pyfa's releases](https://github.com/pyfa-org/Pyfa/releases), save it as `~/Applications/pyfa.AppImage` and make it executable with `chmod +x`. The `eve` group installs the `fuse2` library it needs. Fits and settings are in `~/.pyfa`.

The AUR package needs `python-sqlalchemy1.4`, whose tests failed when this was written.

## jEveAssets

Download the zip from [jEveAssets' releases](https://github.com/GoldenGnu/jeveassets/releases) and unpack it in `~/Applications/jeveassets`. The `eve` group installs Java 21 for it:

```bash
/usr/lib/jvm/java-21-openjdk/bin/java -jar ~/Applications/jeveassets/jEveAssets/jeveassets.jar
```

Its data is in `~/.jeveassets`. The AUR package failed its checksum when this was written.

## NoMachine Player

Choose the `remote` group. It installs only the player, so this machine doesn't accept connections. Flathub marks the app as unverified: NoMachine hasn't confirmed it as its own, but the player is downloaded from NoMachine's site.

The app asks for `~/.ssh`, for key logins, and for most folders in your home. For every user of the machine, the installer blocks `~/.ssh`, Desktop, Music, Pictures and Videos. Password logins still work, and the app can still use a running SSH agent. The block does not cover a copy you installed yourself with `--user`; the installer warns about one. The app can still write to Downloads, for file transfers, and to Documents, where it may keep recordings or connections.

To give your user a folder back, name it, such as `xdg-pictures`, or `~/.ssh:ro` for key files:

```bash
flatpak override --user --filesystem='~/.ssh:ro' com.nomachine.nxplayer
```

## Dropbox

Choose the `sync` group. It installs Dropbox from the AUR, which often trails Dropbox's own releases, and `dolphin-plugins`, which brings in Dolphin itself on a desktop without it. The Flathub app is newer, but when this was written its start-at-login setting didn't work and it sometimes stopped syncing after a restart.

1. Before you first open Dropbox, stop it from updating itself outside pacman. This replaces its download folder with one it can't write to:

   ```bash
   rm -rf ~/.dropbox-dist && install -dm0 ~/.dropbox-dist
   ```

2. Open Dropbox from the app menu and sign in. If it warns about an unsupported location, choose **Don't ask again**.
3. In its preferences, turn on **Start Dropbox on system startup**. Leave the package's systemd services off, or Dropbox can start twice.
4. For sync status and Dropbox actions in Dolphin, tick **Dropbox** under **Configure Dolphin → Context Menu**, then restart Dolphin.

Dropbox syncs through its servers without any firewall change. To also sync directly between your own machines, allow its port. With `ufw` and the `ufw-extras` package, this accepts connections from every network the machine joins:

```bash
sudo ufw allow Dropbox
```

## Menu entries

Save a file like this as `~/.local/share/applications/pyfa.desktop`, with the full path to your home folder. Make one each for EVE and jEveAssets the same way; for EVE, put `env WINEPREFIX=... PROTONPATH=...` before `umu-run`.

```ini
[Desktop Entry]
Type=Application
Name=pyfa
Categories=Game;
Exec=/home/YOU/Applications/pyfa.AppImage
```

## Printers

Choose the `printing` group. Most network printers from recent years support driverless printing. Add one in your desktop's printer settings, or by its network name:

```bash
lpadmin -p NAME -E -v ipp://HOST.local/ipp/print -m everywhere
```

If `HOST.local` isn't found, add `mdns_minimal [NOTFOUND=return]` before `resolve` on the `hosts:` line of `/etc/nsswitch.conf`. The installer never edits that file.
