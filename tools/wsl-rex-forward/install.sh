#!/usr/bin/env bash
# Forward localhost ports to Rex on tailnet hosts, for Rex on Windows when
# Tailscale runs only inside WSL. Opt-in; see README.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
CONFIG_DIR="$CONFIG_HOME/rex-forward"
HOSTS_FILE="$CONFIG_DIR/hosts"
UNIT_DIR="$CONFIG_HOME/systemd/user"
UNIT='rex-forward@.service'
MARKER='# Managed by dotfiles: make rex-forward'
OSRELEASE="${REX_FORWARD_OSRELEASE:-/proc/sys/kernel/osrelease}"

names=()
ports=()
targets=()
stale=()

say() { printf 'rex-forward: %s\n' "$*"; }
die() {
  say "$*" >&2
  exit 1
}

managed() { [[ -f "$1" && ! -L "$1" && "$(head -n 1 "$1")" == "$MARKER" ]]; }

preflight() {
  local tool
  grep -qi microsoft "$OSRELEASE" 2>/dev/null || die 'this is only for WSL'
  for tool in socat tailscale jq curl systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is missing; run dot-install first"
  done
  systemctl --user show-environment >/dev/null || die 'systemd user services are not available'
}

# Read the whole list and resolve every host before anything is changed.
read_hosts() {
  local status suffix name port type extra line=0 seen=' ' ip
  status="$(tailscale status --json)" || die 'tailscale is not running'
  [[ "$(jq -r .BackendState <<<"$status")" == Running ]] || die 'sign in first: sudo tailscale up'
  suffix="$(jq -r '.MagicDNSSuffix // ""' <<<"$status")"
  [[ "$suffix" =~ ^[a-z0-9.-]+$ ]] || die 'the tailnet has no MagicDNS name'

  while read -r name port type extra || [[ -n "$name" ]]; do
    line=$((line + 1))
    [[ -z "$name" || "$name" == '#'* ]] && continue
    [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ && -z "$extra" ]] || die "hosts line $line: expected NAME PORT server|app"
    [[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] && ((port >= 1024 && port <= 65535)) ||
      die "hosts line $line: port must be 1024-65535"
    [[ "$seen" != *" $name "* ]] || die "hosts line $line: $name is listed twice"
    [[ "$seen" != *" $port "* ]] || die "hosts line $line: port $port is used twice"
    seen="$seen$name $port "
    ip="$(jq -r --arg dns "$name.$suffix." \
      '[.Peer[]? | select(.DNSName == $dns) | .TailscaleIPs[] | select(contains("."))][0] // ""' <<<"$status")"
    [[ -n "$ip" ]] || die "hosts line $line: $name is not in this tailnet"
    # Neither target needs working DNS: WSL and Tailscale both rewrite
    # /etc/resolv.conf, so tailnet names can stop resolving at any time.
    case "$type" in
      server) targets+=("EXEC:$(command -v tailscale) nc $name.$suffix 7297") ;;
      app) targets+=("OPENSSL:$ip:443,commonname=$name.$suffix,snihost=$name.$suffix,verify=1,cafile=/etc/ssl/certs/ca-certificates.crt") ;;
      *) die "hosts line $line: type must be server or app" ;;
    esac
    names+=("$name")
    ports+=("$port")
  done < <(tr -d '\r' <"$HOSTS_FILE")
}

find_stale() {
  local file name listed i
  for file in "$CONFIG_DIR"/*.env; do
    managed "$file" || continue
    name="$(basename "$file" .env)"
    listed=0
    for ((i = 0; i < ${#names[@]}; i++)); do
      [[ "${names[i]}" != "$name" ]] || listed=1
    done
    ((listed)) || stale+=("$name")
  done
}

check_ownership() {
  local file i
  for ((i = -1; i < ${#names[@]}; i++)); do
    file="$UNIT_DIR/$UNIT"
    ((i < 0)) || file="$CONFIG_DIR/${names[i]}.env"
    [[ ! -e "$file" && ! -L "$file" ]] || managed "$file" || die "not replacing a file this tool did not write: $file"
  done
}

env_file() { printf '%s\nPORT=%s\nTARGET="%s"\n' "$MARKER" "${ports[$1]}" "${targets[$1]}"; }

env_current() { [[ -f "$CONFIG_DIR/${names[$1]}.env" ]] && env_file "$1" | cmp -s - "$CONFIG_DIR/${names[$1]}.env"; }

unit_current() { cmp -s "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/$UNIT"; }

active() { systemctl --user is-active --quiet "rex-forward@$1.service"; }

# Ask Rex on Windows when it is installed, else accept any HTTP answer.
probe() {
  local url="http://127.0.0.1:$1" rex
  if rex="$(command -v rex.exe)"; then
    (cd "${rex%/*}" && timeout 25 "$rex" --autostart=false --timeout 15s -S "$url" session list) </dev/null >/dev/null 2>&1
  else
    curl -s -o /dev/null -m 15 "$url/"
  fi
}

check() {
  local i state
  unit_current || say "would install $UNIT_DIR/$UNIT"
  for ((i = 0; i < ${#names[@]}; i++)); do
    state=running
    active "${names[i]}" || state='not running'
    if env_current "$i"; then
      say "${names[i]} on 127.0.0.1:${ports[i]}: $state"
    else
      say "would set up ${names[i]} on 127.0.0.1:${ports[i]}"
    fi
  done
  for ((i = 0; i < ${#stale[@]}; i++)); do
    say "would remove ${stale[i]}"
  done
}

apply() {
  local i name unit_changed=0 failed=0 results
  local pids=()
  for ((i = 0; i < ${#stale[@]}; i++)); do
    systemctl --user disable --now "rex-forward@${stale[i]}.service"
    rm -f "$CONFIG_DIR/${stale[i]}.env"
    say "removed ${stale[i]}"
  done

  if ! unit_current; then
    mkdir -p "$UNIT_DIR"
    install -m 644 "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/$UNIT"
    unit_changed=1
  fi
  systemctl --user daemon-reload

  # A restart drops open Rex connections, so only changed forwards restart.
  for ((i = 0; i < ${#names[@]}; i++)); do
    name="${names[i]}"
    if ((unit_changed)) || ! env_current "$i" || ! active "$name"; then
      env_file "$i" >"$CONFIG_DIR/$name.env"
      systemctl --user restart "rex-forward@$name.service"
    fi
    systemctl --user enable --quiet "rex-forward@$name.service"
  done
  ((${#names[@]})) || return 0

  # A port that is already taken only shows up once socat has tried to bind it.
  sleep "${REX_FORWARD_SETTLE:-1}"
  results="$(mktemp -d)"
  for ((i = 0; i < ${#names[@]}; i++)); do
    (probe "${ports[i]}" && : >"$results/$i") &
    pids+=("$!")
  done
  for ((i = 0; i < ${#pids[@]}; i++)); do
    wait "${pids[i]}" || true
  done
  for ((i = 0; i < ${#names[@]}; i++)); do
    if ! active "${names[i]}"; then
      say "${names[i]}: forward failed; see journalctl --user -u rex-forward@${names[i]}" >&2
      failed=1
    elif [[ -e "$results/$i" ]]; then
      say "${names[i]}: Rex answers on 127.0.0.1:${ports[i]}"
    else
      say "${names[i]}: forward is up on 127.0.0.1:${ports[i]}, but Rex did not answer (is the host online?)" >&2
    fi
  done
  rm -rf "$results"

  printf '\nAdd any new hosts to Rex, in PowerShell. A shared Rex host list shows them on\nother devices too, where these addresses do not work:\n'
  for ((i = 0; i < ${#names[@]}; i++)); do
    printf '  rex hosts add "%s" http://127.0.0.1:%s\n' "${names[i]}" "${ports[i]}"
  done
  if [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)" != yes ]]; then
    printf '\nTo keep forwards running with no WSL window open:\n  sudo loginctl enable-linger %s\n' "$(id -un)"
  fi
  return "$failed"
}

usage() { printf 'Usage: %s --apply | --check\n' "$0"; }

[[ $# -eq 1 ]] || {
  usage >&2
  exit 2
}
case "$1" in
  --apply | --check) ;;
  --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

preflight
if [[ ! -f "$HOSTS_FILE" ]]; then
  say "not set up; copy $SCRIPT_DIR/hosts.example to $HOSTS_FILE and edit it"
  [[ "$1" == --check ]]
  exit
fi
read_hosts
find_stale
check_ownership
"${1#--}"
