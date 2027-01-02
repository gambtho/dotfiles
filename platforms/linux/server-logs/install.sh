#!/usr/bin/env bash
# Converge the log policy on a systemd host. --root stages files without touching services.
set -euo pipefail

src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=/
if [[ $# -eq 2 && $1 == --root && -d $2 ]]; then
  root=$(realpath -- "$2")
elif (($#)); then
  printf 'Usage: %s [--root DIRECTORY]\n' "${0##*/}" >&2
  exit 2
fi

if [[ $root == / ]] && { ((EUID != 0)) || [[ ! -d /run/systemd/system ]]; }; then
  printf '%s\n' 'server-logs: run as root on a booted systemd host.' >&2
  exit 1
fi

# cat-config resolves the main file and drop-ins in systemd precedence order.
# Match sizes in bytes (including fractional or compound IEC sizes) and skip
# invalid assignments, as journald does.
journal_overrides() {
  local config
  config=$(systemd-analyze --root="$root" cat-config systemd/journald.conf) || return
  LC_ALL=C awk '
    function size(s,   sum, unit, n, scale, previous) {
      sum = 0
      previous = 8
      while (match(s, /^[[:space:]]*[+]?[0-9]+([.][0-9]*)?[[:space:]]*[BKMGTPE]?/)) {
        n = substr(s, 1, RLENGTH)
        s = substr(s, RLENGTH + 1)
        unit = substr(n, length(n), 1)
        scale = (unit ~ /[BKMGTPE]/) ? index("BKMGTPE", unit) : 1
        if (scale >= previous) return -1
        previous = scale
        sum += int((n + 0) * (1024 ^ (scale - 1)))
      }
      return s == "" ? sum : -1
    }
    /^[[:space:]]*[#;]/ { next }
    {
      sub(/\r$/, "")
      $0 = pending $0
      if ($0 ~ /(^|[^\\])(\\\\)*\\$/) {
        pending = substr($0, 1, length($0) - 1) " "
        next
      }
      pending = ""
    }
    /^[[:space:]]*\[/ { journal = ($0 ~ /^[[:space:]]*\[Journal\][[:space:]]*$/) }
    journal && /^[[:space:]]*SystemMax(Use|FileSize)[[:space:]]*=/ {
      key = ($0 ~ /^[[:space:]]*SystemMaxUse/) ? "use" : "file"
      sub(/^[^=]*=[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      if ($0 != "" && (value = size($0)) >= 0) limit[key] = value
    }
    END {
      # Zero disables the size check; otherwise total use is at least twice the file limit.
      if (!limit["use"] || limit["use"] > 1024 ^ 3) print "use"
      if (limit["file"] > 512 * 1024 ^ 2) print "file"
    }
  ' <<<"$config"
}

etc=${root%/}/etc
configure_journal() (
  local policy="$etc/systemd/journald.conf.d/zz-dotfiles-journal.conf"
  local changes existing='' override staged remaining
  changes=$(journal_overrides) || return
  [[ -n $changes ]] || return 0
  override='[Journal]'
  if [[ $changes == *use* ]]; then override=$(<"$src/journal.conf"); fi
  if [[ $changes == *file* ]]; then override+=$'\nSystemMaxFileSize=512M'; fi
  if [[ -f $policy ]]; then existing=$(<"$policy"); fi
  if [[ $'\n'"$existing" != *$'\n'"$override" ]]; then
    staged=$(mktemp)
    trap 'rm -f -- "$staged"' EXIT
    # Preserve any tighter setting already in the managed file.
    printf '%s%s\n' "${existing:+$existing$'\n\n'}" "$override" >"$staged"
    install -DT -m 0644 "$staged" "$policy"
  fi
  remaining=$(journal_overrides) || return
  if [[ -n $remaining ]]; then
    printf '%s\n' 'server-logs: a later journald setting overrides the 1G cap.' >&2
    return 1
  fi
)
configure_journal

if [[ $root == / ]]; then
  # Restart rather than stop/start: systemd retains journald stream sockets.
  systemctl restart systemd-journald.service
  if ! systemctl cat logrotate.timer >/dev/null 2>&1; then
    if [[ -e /var/log/syslog || -e /var/log/messages ]] || systemctl is-active --quiet rsyslog.service; then
      printf '%s\n' 'server-logs: install the distro logrotate package (with logrotate.timer), then rerun.' >&2
      exit 1
    fi
    exit 0 # Journal-only host.
  fi
  # Older logrotate would reject duplicate paths, breaking the distro job.
  version=$(logrotate --version | awk 'NR == 1 {print $2}')
  if [[ -z $version ]] || ! printf '3.21.0\n%s\n' "$version" | LC_ALL=C sort -VC; then
    printf '%s\n' 'server-logs: logrotate 3.21.0 or newer is required for ignoreduplicates.' >&2
    exit 1
  fi
fi

policy="$etc/logrotate.d/00-dotfiles-system-logs"
backup=
if [[ $root == / ]] && { [[ -L $policy ]] || ! cmp -s "$src/00-dotfiles-system-logs" "$policy"; }; then
  # Preserve the previous policy if the new stanza conflicts with site config.
  backup=$(mktemp -d)
  trap 'rm -rf -- "$backup"' EXIT
  if [[ -e $policy || -L $policy ]]; then
    cp -a -- "$policy" "$backup/policy"
  fi
fi
install -DT -m 0644 "$src/00-dotfiles-system-logs" "$policy"
if [[ $root == / ]] && ! debug=$(logrotate -d /etc/logrotate.conf 2>&1); then
  printf '%s\n' "$debug" >&2
  if [[ -n ${backup:-} ]]; then
    if [[ -e $backup/policy || -L $backup/policy ]]; then
      mv -T -- "$backup/policy" "$policy"
    else
      rm -- "$policy"
    fi
  fi
  exit 1
fi

install -DT -m 0644 "$src/logrotate-hourly.conf" "$etc/systemd/system/logrotate.timer.d/dotfiles-hourly.conf"
if [[ $root == / ]]; then
  systemctl daemon-reload
  systemctl enable logrotate.timer
  systemctl restart logrotate.timer
fi
