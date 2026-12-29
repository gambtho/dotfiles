# Azure CLI sign-in from a laptop

Use `az-remote-login` when Azure CLI runs on a remote box but your browser is on
your laptop. The remote box needs `az` and `python3`. The SSH path needs access
from your laptop to the box, either directly or through a middle host.

1. On the box, run `az-remote-login --tenant <tenant>`.
2. On the laptop, run the printed tunnel command in a separate terminal. Once
   the tunnel is up, open the printed URL and finish signing in. When the remote
   login completes, stop the tunnel with Ctrl+C.

In a Rex terminal, the command opens the page for you and prints a Rex tunnel
command when it finds a server address. The Rex tunnel needs `rex` on your
laptop and access to that server. Reload the page after starting the forward
if needed. Use `--ssh` to force the SSH path. If the default SSH
address isn't reachable from your laptop, supply `--ssh-target user@host` or
set `AZ_REMOTE_LOGIN_SSH_TARGET` on the remote box.

If only a middle host can SSH to the box, add `--via middle.example.net` or set
`AZ_REMOTE_LOGIN_VIA` on the remote box. The printed command runs SSH from your
laptop to the middle host, then runs a second SSH command there. Set
`--ssh-target` to the destination as seen from the middle host.

With `--use-device-code`, Azure CLI handles sign-in directly without a tunnel.
