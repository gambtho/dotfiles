# Rex and NoMachine on Windows through WSL

When Tailscale runs only inside WSL, Windows apps cannot reach tailnet hosts.
This opt-in tool runs one `socat` user service in WSL for each line of a host
list. Each listens on `127.0.0.1` and forwards to Rex or NoMachine on that host.
It relies on Windows sharing `localhost` with WSL.

Rex signs you in with your Tailscale identity, so no SSH key is needed.
NoMachine still asks for your login on that host.

## Set up a machine

1. Run `dot-install`, then sign in with `sudo tailscale up`.
2. Copy `hosts.example` to `~/.config/rex-forward/hosts` and list your hosts.
   That file stays on the machine; this repository is public.
3. Run `make rex-forward-check` to preview, then `make rex-forward`.
4. Run the `rex hosts add` commands it prints, in PowerShell, and add the
   NoMachine connections it lists. If it also prints a linger command, run that
   in WSL.

| Type | Use it for | Connects to |
|---|---|---|
| `server` | A host whose Rex listens on the tailnet | port 7297 |
| `app` | The tailnet node inside the Rex app, usually `NAME-rex` | HTTPS on 443, certificate checked |
| `nomachine` | The machine itself, not its `-rex` node | port 4000 |

A host can have a Rex line and a `nomachine` line.

Rerun `make rex-forward` after editing the list or if an `app` host's Tailscale
IP changes. Unchanged forwards keep their connections. Hosts taken off the list
are removed; an empty list removes them all.

Rex keeps its own copy of each address. After changing a host's port, run
`rex hosts edit NAME --endpoint http://127.0.0.1:PORT` in PowerShell. Before
giving a port to another host, run `rex hosts remove NAME` in PowerShell, or the
old entry opens the new host. The same goes for saved NoMachine connections:
edit or delete them on Windows.

## Good to know

- Any program on the PC can use the Rex ports to control your Rex sessions as
  you. That is why `dot-install` never runs this.
- Use a local port other than 4000 for NoMachine, whose Windows service may
  claim it. Only TCP is forwarded, so turn off UDP in the connection if video or
  audio is choppy.
- After Windows restarts, start WSL once (opening a window is enough).
- `tailscale status` may warn that `/etc/resolv.conf` was overwritten. WSL and
  Tailscale both write that file. These forwards do not use it.
- Logs: `journalctl --user -u 'rex-forward@*'`.
