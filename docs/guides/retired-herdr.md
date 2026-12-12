# Remove retired Herdr artifacts

Normal dotfiles installs and updates no longer install Herdr or Heeler. They do not stop services or remove existing installations. If you never installed either tool, skip this guide.

On a machine with a legacy installation, first make sure no terminal, lane, phone connection or service still needs it. Close or migrate any remaining sessions. For a coordinator VM, use its [separate retirement instructions](../../tools/coordinator-vm/README.md#retire-herdr-on-an-existing-coordinator-vm).

From the primary dotfiles checkout, preview the files the cleanup recognizes:

```bash
make retired-herdr-check
```

The cleanup recognizes binaries only when a legacy installer marker and the binary's checksum agree. It removes only the old launcher and dashboard symlinks with recognized targets. It does not remove versioned data directories, config files, logs, session state or install markers. If the old installer used custom `HERDR_INSTALL_DIR`, `HERDR_STATE_ROOT` or XDG paths, use the same settings for the preview and cleanup.

On Linux, the cleanup recognizes only the unchanged dotfiles user unit at `~/.config/systemd/user/dotfiles-herdr.service`. If you previously enabled it, review its fragment and drop-ins and stop and disable it yourself once idle. The cleanup leaves both the user unit and binary alone if that file exists and its ownership or inactive, disabled status cannot be verified. It does not touch system services. If you published the old Heeler SSH listener as root, have the host administrator retire it separately before removing the binary; do not rely on the cleanup to stop port 2222.

When the preview lists only the expected files and the old services and sessions are stopped, run:

```bash
make retired-herdr-cleanup
```

If it removed a user unit, run `systemctl --user daemon-reload`. A custom or independently installed copy is left in place for you to handle separately.
