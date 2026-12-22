# Rex on Windows through WSL

When Tailscale runs only inside WSL, Rex on Windows cannot reach tailnet hosts.
This opt-in tool runs one `socat` user service per host in WSL. Each listens on
`127.0.0.1` and forwards to that host's Rex. Your Tailscale identity signs you
in, so no SSH key is needed. It relies on Windows sharing `localhost` with WSL.

## Set up a machine

1. Run `dot-install`, then sign in with `sudo tailscale up`.
2. Copy `hosts.example` to `~/.config/rex-forward/hosts` and list your hosts.
   That file stays on the machine; this repository is public.
3. Run `make rex-forward-check` to preview, then `make rex-forward`.
4. Run the `rex hosts add` commands it prints, in PowerShell. If it also prints
   a linger command, run that in WSL.

| Type | Use it for | Connects to |
|---|---|---|
| `server` | A host whose Rex listens on the tailnet | port 7297 |
| `app` | The tailnet node inside the Rex app, usually `NAME-rex` | HTTPS on 443, certificate checked |

Rerun `make rex-forward` after editing the list or if an `app` host's Tailscale
IP changes. Unchanged forwards keep their connections. Hosts taken off the list
are removed; an empty list removes them all.

Rex keeps its own copy of each address. After changing a host's port, run
`rex hosts edit NAME --endpoint http://127.0.0.1:PORT` in PowerShell. Before giving a port to another host,
run `rex hosts remove NAME` in PowerShell, or the old entry opens the new host.

## Good to know

- Any program on the PC can use these ports to control your Rex sessions as
  you. That is why `dot-install` never runs this.
- After Windows restarts, start WSL once (opening a window is enough).
- `tailscale status` may warn that `/etc/resolv.conf` was overwritten. WSL and
  Tailscale both write that file. These forwards do not use it.
- Logs: `journalctl --user -u 'rex-forward@*'`.
