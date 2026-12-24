#!/usr/bin/env bash
# Forward localhost ports to Rex and NoMachine on tailnet hosts, for Windows
# apps when Tailscale runs only inside WSL. Opt-in; see README.md.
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
types=()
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
  for tool in socat tailscale jq curl flock systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is missing; run dot-install first"
  done
  systemctl --user show-environment >/dev/null || die 'systemd user services are not available'
}

load_tailnet() {
  status="$(tailscale status --json)" || die 'tailscale is not running'
  [[ "$(jq -r .BackendState <<<"$status")" == Running ]] || die 'sign in first: sudo tailscale up'
  suffix="$(jq -r '.MagicDNSSuffix // ""' <<<"$status")"
  [[ "$suffix" =~ ^[a-z0-9.-]+$ ]] || die 'the tailnet has no MagicDNS name'
}

# Read the whole list and resolve every host before anything is changed.
read_hosts() {
  local list status='' suffix='' name port type extra id line=0 seen_names=' ' seen_ports=' ' ip
  # An unreadable list must not look like an empty one, which removes everything.
  list="$(tr -d '\r' <"$HOSTS_FILE")" || die "cannot read $HOSTS_FILE"
  while read -r name port type extra || [[ -n "$name" ]]; do
    line=$((line + 1))
    [[ -z "$name" || "$name" == '#'* ]] && continue
    [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ && -z "$extra" ]] || die "hosts line $line: expected NAME PORT server|app|nomachine"
    [[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] && ((port >= 1024 && port <= 65535)) ||
      die "hosts line $line: port must be 1024-65535"
    # A host can have a NoMachine forward beside its Rex one. Host names have no
    # dots, so this cannot match another host.
    id="$name"
    [[ "$type" != nomachine ]] || id="$name.nomachine"
    [[ "$seen_names" != *" $id "* ]] || die "hosts line $line: $id is listed twice"
    [[ "$seen_ports" != *" $port "* ]] || die "hosts line $line: port $port is used twice"
    seen_names="$seen_names$id "
    seen_ports="$seen_ports$port "
    # An empty list never needs the tailnet, so removal works while it is down.
    [[ -n "$status" ]] || load_tailnet
    ip="$(jq -r --arg dns "$name.$suffix." \
      '[.Peer[]? | select(.DNSName == $dns) | .TailscaleIPs[] | select(contains("."))][0] // ""' <<<"$status")"
    [[ -n "$ip" ]] || die "hosts line $line: $name is not in this tailnet"
    # No target needs working DNS: WSL and Tailscale both rewrite
    # /etc/resolv.conf, so tailnet names can stop resolving at any time.
    case "$type" in
      server) targets+=("EXEC:$(command -v tailscale) nc $name.$suffix 7297") ;;
      app) targets+=("OPENSSL:$ip:443,commonname=$name.$suffix,snihost=$name.$suffix,verify=1,cafile=/etc/ssl/certs/ca-certificates.crt") ;;
      nomachine) targets+=("EXEC:$(command -v tailscale) nc $name.$suffix 4000") ;;
      *) die "hosts line $line: type must be server, app or nomachine" ;;
    esac
    names+=("$id")
    types+=("$type")
    ports+=("$port")
  done <<<"$list"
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

# NoMachine answers its client's greeting with its own version. For Rex, ask the
# Windows app when it is installed, else accept any HTTP answer.
probe() {
  local url="http://127.0.0.1:$1" rex
  if [[ "$2" == nomachine ]]; then
    # shellcheck disable=SC2016 # Expanded by the inner shell.
    timeout 15 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1" && printf "NXSH-9.0.0\n" >&3 &&
      IFS= read -r reply <&3 && [[ "$reply" == NXD-* ]]' _ "$1" 2>/dev/null
  elif rex="$(command -v rex.exe)"; then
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
  local i unit_changed=0 failed=0 results
  local pids=() changed=()
  for ((i = 0; i < ${#stale[@]}; i++)); do
    systemctl --user disable --now "rex-forward@${stale[i]}.service"
    rm -f "$CONFIG_DIR/${stale[i]}.env"
    say "removed ${stale[i]}"
  done

  # Take changed forwards down before writing their files. If this run is cut
  # short they stay down, even after a restart, until the next run.
  # Unchanged forwards are left alone, so open connections survive.
  unit_current || unit_changed=1
  for ((i = 0; i < ${#names[@]}; i++)); do
    if ((unit_changed)) || ! env_current "$i" || ! active "${names[i]}"; then
      # On a first install there is no unit yet, and systemctl would fail.
      [[ ! -e "$UNIT_DIR/$UNIT" ]] || systemctl --user disable --now "rex-forward@${names[i]}.service"
      changed+=("$i")
    fi
  done
  if ((unit_changed)); then
    mkdir -p "$UNIT_DIR"
    install -m 644 "$SCRIPT_DIR/systemd/$UNIT" "$UNIT_DIR/$UNIT"
  fi
  systemctl --user daemon-reload

  for ((i = 0; i < ${#changed[@]}; i++)); do
    # Rename into place: a partly written file would lack the marker, and the
    # next run would refuse to touch it.
    env_file "${changed[i]}" >"$CONFIG_DIR/.new"
    mv -f "$CONFIG_DIR/.new" "$CONFIG_DIR/${names[changed[i]]}.env"
    systemctl --user start "rex-forward@${names[changed[i]]}.service"
  done
  for ((i = 0; i < ${#names[@]}; i++)); do
    systemctl --user enable --quiet "rex-forward@${names[i]}.service"
  done
  ((${#names[@]})) || return 0

  # A port that is already taken only shows up once socat has tried to bind it.
  sleep "${REX_FORWARD_SETTLE:-1}"
  results="$(mktemp -d)"
  for ((i = 0; i < ${#names[@]}; i++)); do
    (probe "${ports[i]}" "${types[i]}" && : >"$results/$i") &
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
      say "${names[i]}: got an answer on 127.0.0.1:${ports[i]}"
    else
      say "${names[i]}: forward is up on 127.0.0.1:${ports[i]}, but nothing answered (is the host online?)" >&2
    fi
  done
  rm -rf "$results"

  if [[ " ${types[*]} " == *' server '* || " ${types[*]} " == *' app '* ]]; then
    printf '\nAdd any new hosts to Rex, in PowerShell. A shared Rex host list shows them on\nother devices too, where these addresses do not work:\n'
    for ((i = 0; i < ${#names[@]}; i++)); do
      [[ "${types[i]}" == nomachine ]] || printf '  rex hosts add "%s" http://127.0.0.1:%s\n' "${names[i]}" "${ports[i]}"
    done
  fi
  if [[ " ${types[*]} " == *' nomachine '* ]]; then
    printf '\nAdd any new NoMachine connections on Windows, with protocol NX:\n'
    for ((i = 0; i < ${#names[@]}; i++)); do
      [[ "${types[i]}" != nomachine ]] || printf '  %s: host 127.0.0.1, port %s\n' "${names[i]%.nomachine}" "${ports[i]}"
    done
  fi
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
if [[ "$1" == --apply ]]; then
  # Held until exit, so two runs cannot act on different versions of the list.
  exec 9<"$CONFIG_DIR"
  flock -n 9 || die 'another run is in progress'
fi
read_hosts
find_stale
check_ownership
"${1#--}"
