# Doorbell alerts on a Linux desktop

Shows Nest doorbell presses and people at the door as desktop notifications,
without needing a phone nearby.

```text
Doorbell → Google → Home Assistant → ntfy → desktop
                    └─ always-on machine ─┘
```

Home Assistant and ntfy run in Docker on the always-on machine. Only your
tailnet can reach them. Alerts are text only, because Home Assistant cannot
attach Nest clips to ntfy messages. Keep the alerts on your phone too: this
depends on Google, your internet connection and one machine at home.

## 1. Prepare the always-on machine

It needs this repository at `~/.dotfiles`, `jq`, Docker with the compose plugin,
and Tailscale with HTTPS certificates turned on (admin console, under DNS).
Certificates put the machine's tailnet name in public certificate logs.

On a Mac without Docker, Colima is enough:

```bash
brew install colima docker docker-compose jq
mkdir -p ~/.docker/cli-plugins
ln -sfn "$(brew --prefix)/opt/docker-compose/bin/docker-compose" ~/.docker/cli-plugins/docker-compose
brew services start colima
```

With Docker Desktop, turn on **Start Docker Desktop when you sign in** instead.

A Mac must also stay awake: `sudo pmset -a sleep 0`. Docker starts when you
log in, so after a restart or power cut, log in once unless the Mac does it for you.

## 2. Start the server

```bash
make nest-alerts-server-check
make nest-alerts-server
```

Open the Home Assistant address it prints and **create the owner account right
away**; until then, anyone on your tailnet could.

## 3. Connect the doorbell

Use the personal Google account that owns the doorbell. Workspace accounts do
not work. Google charges a one-time US$5.

1. In the Google Home app, turn on push notifications for the doorbell, with
   **Motion** and **Person** under Seen and Away-only off. Google sends Home
   Assistant only the events that these settings allow.
2. In Home Assistant, open **Settings → Devices & services → Add integration →
   Google Nest** and follow the
   [Nest instructions](https://www.home-assistant.io/integrations/nest/).
   - Create a **new** Device Access project, even if you have one.
   - Set the OAuth app to **In production**. In Testing, access ends after
     seven days.
   - Let Home Assistant create the Pub/Sub topic, then enable events with that
     topic in the Device Access console.
3. **Press the doorbell, then stand in front of it.** Under **Developer tools →
   States**, the doorbell's Chime and Motion event entities should both change.

If linking fails:

- **Google says "Something went wrong, please try again in few minutes".** Open
  <https://nestservices.google.com/partnerconnections> with the same account. If
  it says "No home found", add a temporary home in the Nest app, wait a few
  minutes and link again. Delete that home once the doorbell is in Home Assistant.
- **Home Assistant says "Unknown error talking to Cloud Pub/Sub".** If its log
  shows `PERMISSION_DENIED`, check that you entered the Cloud project's ID, not
  its name. Then, under **IAM** in that project, give the account you linked the
  **Pub/Sub Admin** role, unless it is already Owner.

Stop here if Chime does not change. Some third-generation wired doorbells never
sent presses through Google's API; one owner
[fixed it](https://community.home-assistant.io/t/nest-doorbell-wired-3rd-gen-no-chime-press-events-via-sdm-confirmed-google-side-bug-not-ha/1018641)
with a new Device Access project. Person alerts work without it.

## 4. Send alerts to ntfy

1. Add the **ntfy** integration with the values in
   `~/.config/nest-alerts/home-assistant.txt` on the server, then add the topic
   `doorbell`.
2. Under **Settings → Automations & scenes → Blueprints**, use **Nest doorbell to
   ntfy**. Pick both event entities and the topic.

## 5. Show them on the desktop

Copy `~/.config/nest-alerts/desktop.env` from the server to the same path on the
desktop. It holds a read-only token. Then, on the desktop:

```bash
make nest-alerts-desktop
```

To test it, run the `ntfy.publish` action in Home Assistant's developer tools.

- A press stays on screen until you dismiss it. Other alerts time out.
- After sleep, presses from the last 12 hours appear as missed. Other late
  alerts are dropped. Reconnecting can take about two minutes.
- Logs: `journalctl --user -u nest-alerts`.

## Update or remove

`make pins-check` reports new Home Assistant and ntfy releases. After changing a
pin, run `make nest-alerts-server` again.

To remove the desktop part:

```bash
systemctl --user disable --now nest-alerts
rm -r ~/.config/systemd/user/nest-alerts.service ~/.config/nest-alerts ~/.local/state/nest-alerts
```

On the server, stop the forwards and containers. The last command also deletes
all Home Assistant data. If a Mac has no `tailscale` command, use
`/Applications/Tailscale.app/Contents/MacOS/Tailscale` instead:

```bash
tailscale serve --tls-terminated-tcp=8443 off
tailscale serve --tls-terminated-tcp=8444 off
docker compose -p nest-alerts down
docker volume rm nest-alerts_home-assistant nest-alerts_ntfy
```

Then remove `~/.config/nest-alerts` there, and Home Assistant's access under your
Google account's third-party connections.
