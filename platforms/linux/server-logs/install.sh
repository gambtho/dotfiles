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

etc=${root%/}/etc
journal_policy="$etc/systemd/journald.conf.d/zz-dotfiles-journal.conf"

journal_overrides() (
  # Read physical files so comments cannot be mistaken for cat-config headers.
  # Same basename: highest-priority directory wins, even for a /dev/null mask.
  # Different basenames: bytewise order, regardless of directory.
  export LC_ALL=C
  shopt -s nullglob dotglob
  local staged=${1:-} dir file name version main=
  local -a dirs=(etc run usr/local/lib usr/lib) files=()
  local -A dropins=()
  if [[ -n $staged ]]; then
    dropins[${journal_policy##*/}]=$staged
  fi
  for dir in "${dirs[@]}"; do
    for file in "${root%/}/$dir/systemd/journald.conf.d/"*.conf; do
      name=${file##*/}
      if [[ ! ${dropins[$name]+set} ]]; then dropins[$name]=$file; fi
    done
  done

  # Up to systemd 255, journald reads its main file only from /etc/systemd.
  version=$(systemd-analyze --version) || return
  read -r _ version _ <<<"$version"
  [[ $version =~ ^[0-9]+ ]] || return 1
  if ((BASH_REMATCH[0] < 256)); then dirs=(etc); fi
  for dir in "${dirs[@]}"; do
    file="${root%/}/$dir/systemd/journald.conf"
    if [[ -e $file ]]; then
      main=$file
      break
    fi
  done

  printf '%s\0' "${!dropins[@]}" | sort -z | {
    while IFS= read -r -d '' name; do
      [[ -n $name ]] || continue
      file=${dropins[$name]}
      # systemd reads a main file linked to a drop-in only at its drop-in slot.
      if [[ -n $main && $main -ef $file ]]; then main=; fi
      if [[ -f $file ]]; then files+=("$file"); fi
    done
    if [[ -f $main ]]; then files=("$main" "${files[@]}"); fi

    # Match fractional and compound IEC sizes, ignoring invalid assignments.
    awk '
    function size(s,   sum, n, rank, previous) {
      # systemd uses UINT64_MAX for an automatic limit.
      if (s ~ /^[+]?0*18446744073709551615[[:space:]]*B?$/) return "auto"
      previous = 8
      while (match(s, /^[[:space:]]*[+]?[0-9]+([.][0-9]*)?[[:space:]]*[BKMGTPE]?/)) {
        n = substr(s, 1, RLENGTH)
        s = substr(s, RLENGTH + 1)
        rank = index("BKMGTPE", substr(n, length(n), 1))
        if (rank >= previous) return -1
        previous = rank
        sum += int((n + 0) * (1024 ^ (rank ? rank - 1 : 0)))
      }
      return (s == "" && sum < 2^64) ? sum : -1
    }
    function parse(line,   key, value) {
      if (line ~ /^[[:space:]]*\[/) journal = (line ~ /^[[:space:]]*\[Journal\][[:space:]]*$/)
      if (!journal || line !~ /^[[:space:]]*SystemMax(Use|FileSize)[[:space:]]*=/) return
      key = line ~ /^[[:space:]]*SystemMaxUse/ ? "use" : "file"
      sub(/^[^=]*=[[:space:]]*/, "", line)
      sub(/[[:space:]]*$/, "", line)
      if (line != "" && (value = size(line)) != -1) limits[key] = (value == "auto" ? 0 : value)
    }
    FNR == 1 {
      parse(pending)
      pending = ""
      journal = 0
      sub(/^\357\273\277/, "") # UTF-8 BOM
    }
    /^[[:space:]]*[#;]/ { next }
    {
      sub(/\r$/, "")
      line = pending $0
      # Only an odd number of trailing backslashes continues the line.
      if (line ~ /(^|[^\\])(\\\\)*\\$/) {
        pending = substr(line, 1, length(line) - 1) " "
        next
      }
      parse(line)
      pending = ""
    }
    END {
      parse(pending)
      # Zero disables the total-size check. With a nonzero limit, journald
      # raises it to at least twice an explicit maximum file size.
      if (!limits["use"] || limits["use"] > 1024 ^ 3) print "use"
      if (limits["file"] > 512 * 1024 ^ 2) print "file"
    }
    ' "${files[@]}" </dev/null
  }
)

configure_journal() (
  local changes staged remaining
  changes=$(journal_overrides) || return
  [[ -n $changes ]] || return 0
  staged=$(mktemp)
  trap 'rm -f -- "$staged"' EXIT
  {
    # Keep an existing managed setting when only the other one needs lowering.
    if [[ -f $journal_policy ]]; then
      cat -- "$journal_policy"
      printf '\n\n'
    fi
    if [[ $changes == *use* ]]; then
      cat -- "$src/journal.conf"
    else
      printf '[Journal]\n'
    fi
    if [[ $changes == *file* ]]; then printf 'SystemMaxFileSize=512M\n'; fi
  } >"$staged"
  remaining=$(journal_overrides "$staged") || return
  if [[ -n $remaining ]]; then
    printf '%s\n' 'server-logs: a later journald setting overrides the 1G cap.' >&2
    return 1
  fi
  install -DT -m 0644 "$staged" "$journal_policy"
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
