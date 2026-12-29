#!/usr/bin/env bash
# Run Home Assistant and ntfy for doorbell alerts on an always-on machine.
# Opt-in; see README.md. Keep it runnable by macOS's bash 3.2.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PINS="$SCRIPT_DIR/../../config/versions.env"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/nest-alerts"
TOPIC=doorbell
HA_PORT=8443
NTFY_PORT=8444

say() { printf 'nest-alerts: %s\n' "$*"; }
die() {
  say "$*" >&2
  exit 1
}

# The Mac app does not put its command on PATH.
tailscale_cli() {
  if command -v tailscale >/dev/null 2>&1; then
    tailscale "$@"
  else
    /Applications/Tailscale.app/Contents/MacOS/Tailscale "$@"
  fi
}

compose() {
  docker compose --env-file "$PINS" --env-file "$CONFIG_DIR/server.env" \
    -f "$SCRIPT_DIR/compose.yaml" "$@"
}

ntfy() { compose exec -T -e NTFY_PASSWORD ntfy ntfy "$@"; }

preflight() {
  local tool status
  for tool in docker jq openssl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is missing; see README.md"
  done
  docker compose version >/dev/null 2>&1 || die 'the docker compose plugin is missing'
  docker info >/dev/null 2>&1 || die 'Docker is not running'
  status="$(tailscale_cli status --json 2>/dev/null)" || die 'Tailscale is not running'
  [[ "$(jq -r .BackendState <<<"$status")" == Running ]] || die 'sign in to Tailscale first'
  jq -e '(.CertDomains // []) | length > 0' <<<"$status" >/dev/null ||
    die 'turn on HTTPS certificates in the Tailscale admin console, under DNS'
  host="$(jq -r '.Self.DNSName | rtrimstr(".")' <<<"$status")"
  [[ "$host" =~ ^[a-z0-9.-]+$ ]] || die 'this machine has no MagicDNS name'
}

# Report whether a tailnet port is free, already ours, or used by something else.
serve_state() {
  local target
  target="$(tailscale_cli serve status --json |
    jq -r --arg port "$1" '.TCP[$port] // empty | .TCPForward // "another service"')"
  case "$target" in
    '') echo free ;;
    "127.0.0.1:$2") echo ours ;;
    *) echo taken ;;
  esac
}

check_ports() {
  local pair
  for pair in "$HA_PORT 8123" "$NTFY_PORT 8124"; do
    # shellcheck disable=SC2086 # two words on purpose
    [[ "$(serve_state $pair)" != taken ]] ||
      die "tailnet port ${pair% *} already serves something else; nothing was changed"
  done
}

timezone() {
  local link
  link="$(readlink /etc/localtime)" || link=''
  case "$link" in
    */zoneinfo/*) printf '%s\n' "${link##*/zoneinfo/}" ;;
    *) echo UTC ;;
  esac
}

# Create a user and store its secret in a private file, once.
ensure_user() {
  local user="$1" file="$2" access="$3" password token
  if [[ ! -s "$file" ]]; then
    password="$(openssl rand -hex 24)"
    NTFY_PASSWORD="$password" ntfy user add --ignore-exists "$user" >/dev/null
    NTFY_PASSWORD="$password" ntfy user change-pass "$user" >/dev/null
    if [[ "$user" == desktop ]]; then
      token="$(NTFY_PASSWORD='' ntfy token add --label=nest-alerts desktop 2>&1 | grep -Eo 'tk_[A-Za-z0-9]+' | head -n 1)" ||
        die 'ntfy did not return a token for the desktop'
      printf 'NTFY_URL=https://%s:%s\nNTFY_TOKEN=%s\n' "$host" "$NTFY_PORT" "$token" >"$file.tmp"
    else
      printf 'Service URL: http://ntfy\nUsername: %s\nPassword: %s\nTopic: %s\n' "$user" "$password" "$TOPIC" >"$file.tmp"
    fi
    mv "$file.tmp" "$file"
  fi
  NTFY_PASSWORD='' ntfy access "$user" "$TOPIC" "$access" >/dev/null
}

apply() {
  # The containers mount the blueprint from here, so the path must last.
  [[ "$SCRIPT_DIR" == "$HOME/.dotfiles/tools/nest-alerts" ]] || die "run this from $HOME/.dotfiles"
  preflight
  check_ports
  umask 077
  mkdir -p "$CONFIG_DIR"
  printf 'NEST_ALERTS_TZ=%s\nNEST_ALERTS_NTFY_URL=https://%s:%s\n' \
    "$(timezone)" "$host" "$NTFY_PORT" >"$CONFIG_DIR/server.env"
  compose up -d --wait
  ensure_user homeassistant "$CONFIG_DIR/home-assistant.txt" read-write
  ensure_user desktop "$CONFIG_DIR/desktop.env" read-only
  # Plain TCP behind Tailscale's certificate: Home Assistant refuses the
  # forwarding headers that an HTTP proxy adds.
  tailscale_cli serve --bg --yes --tls-terminated-tcp="$HA_PORT" tcp://127.0.0.1:8123 >/dev/null
  tailscale_cli serve --bg --yes --tls-terminated-tcp="$NTFY_PORT" tcp://127.0.0.1:8124 >/dev/null
  say "Home Assistant: https://$host:$HA_PORT (create the owner account now)"
  say "ntfy login for Home Assistant: $CONFIG_DIR/home-assistant.txt"
  say "settings for the desktop: $CONFIG_DIR/desktop.env"
}

check() {
  local power
  preflight
  say "Home Assistant https://$host:$HA_PORT: port $(serve_state "$HA_PORT" 8123)"
  say "ntfy https://$host:$NTFY_PORT: port $(serve_state "$NTFY_PORT" 8124)"
  if [[ -f "$CONFIG_DIR/server.env" ]]; then
    compose ps
  else
    say 'not installed; make nest-alerts-server sets it up'
  fi
  if command -v pmset >/dev/null 2>&1; then
    power="$(pmset -g)"
    grep -Eq '^ *sleep +0' <<<"$power" || say 'this Mac can sleep, which stops alerts; see README.md'
  fi
}

case "${1:-}" in
  --apply) apply ;;
  --check) check ;;
  *)
    printf 'Usage: %s --apply | --check\n' "$0" >&2
    exit 2
    ;;
esac
