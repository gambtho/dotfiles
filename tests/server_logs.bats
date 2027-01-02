#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  POLICY="$REPO_ROOT/platforms/linux/server-logs"
  ROOT="$TEST_ROOT/root"
  DROPINS="$ROOT/etc/systemd/journald.conf.d"
  MANAGED="$DROPINS/zz-dotfiles-journal.conf"
  mkdir -p "$DROPINS"
}

@test "server log convergence is idempotent and leaves distro files intact" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=2G\n' >"$ROOT/etc/systemd/journald.conf"
  mkdir -p "$ROOT/etc/logrotate.d"
  printf '# distro policy\n' >"$ROOT/etc/logrotate.d/rsyslog"
  stub_command systemctl 'touch "$TEST_ROOT/systemctl-called"; exit 1'

  for _ in 1 2; do
    run bash "$POLICY/install.sh" --root "$ROOT"
    [ "$status" -eq 0 ]
    cmp "$POLICY/00-dotfiles-system-logs" "$ROOT/etc/logrotate.d/00-dotfiles-system-logs"
    cmp "$POLICY/logrotate-hourly.conf" "$ROOT/etc/systemd/system/logrotate.timer.d/dotfiles-hourly.conf"
    run systemd-analyze --root="$ROOT" cat-config systemd/journald.conf
    [ "$status" -eq 0 ]
    [ "${lines[${#lines[@]} - 1]}" = 'SystemMaxUse=1G' ]
  done
  grep -Fxq 'SystemMaxUse=2G' "$ROOT/etc/systemd/journald.conf"
  [ "$(<"$ROOT/etc/logrotate.d/rsyslog")" = '# distro policy' ]
  [ ! -e "$TEST_ROOT/systemctl-called" ]
}

@test "server logs preserve the effective tighter cap from the main file or a drop-in" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=512M\n' >"$ROOT/etc/systemd/journald.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$ROOT/etc/systemd/journald.conf.d/zz-dotfiles-journal.conf" ]

  printf '[Journal]\nSystemMaxUse=2G\n' >"$ROOT/etc/systemd/journald.conf"
  printf '[Journal]\nSystemMaxUse=0.5G 32M\nSystemMaxUse=invalid\n' >"$ROOT/etc/systemd/journald.conf.d/worker-vm.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$ROOT/etc/systemd/journald.conf.d/zz-dotfiles-journal.conf" ]
}

@test "a path comment cannot hide a tighter journal limit" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\n# /var/log/journal retention\nSystemMaxUse=512M\n' >"$ROOT/etc/systemd/journald.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$MANAGED" ]
}

@test "journal settings continue across comments but not across files" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '%s\n' '[Journal]' 'SystemMaxUse=\' '  ; retention' ' 512M' 'SystemMaxUse=\' >"$ROOT/etc/systemd/journald.conf"
  printf '%s\n' '2G' 'SystemMaxUse=2G' >"$DROPINS/90-no-section.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$MANAGED" ]
}

@test "server logs replace a zero total limit but leave a small file limit alone" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=0\nSystemMaxFileSize=64M\n' >"$ROOT/etc/systemd/journald.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$POLICY/journal.conf" "$MANAGED"
}

@test "server logs lower an oversized file limit without loosening a tighter managed total limit" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=384M\n' >"$MANAGED"
  printf '%s\n' '[Journal]' 'SystemMaxFileSize=\' ' 1G' >"$DROPINS/90-large-file.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ "$(grep '^SystemMax' "$MANAGED")" = $'SystemMaxUse=384M\nSystemMaxFileSize=512M' ]
  cp "$MANAGED" "$TEST_ROOT/first.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$TEST_ROOT/first.conf" "$MANAGED"
}

@test "a hidden journal drop-in does not override the main configuration" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=2G\n' >"$ROOT/etc/systemd/journald.conf"
  printf '[Journal]\nSystemMaxUse=512M\n' >"$DROPINS/.backup.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$POLICY/journal.conf" "$MANAGED"
}

@test "the last valid journal size wins at the uint64 boundary" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxUse=512M\nSystemMaxUse=18446744073709551614\n' >"$ROOT/etc/systemd/journald.conf"
  printf '[Journal]\nSystemMaxFileSize=64M\nSystemMaxFileSize=16E\n' >"$DROPINS/90-file-size.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$POLICY/journal.conf" "$MANAGED"
}

@test "an automatic file limit needs no override when installing the default total cap" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  printf '[Journal]\nSystemMaxFileSize=18446744073709551615\n' >"$ROOT/etc/systemd/journald.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$POLICY/journal.conf" "$MANAGED"
}

@test "journal drop-ins sort by name across directories after masking same-name files" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  local vendor="$ROOT/usr/lib/systemd/journald.conf.d"
  mkdir -p "$vendor"
  printf '[Journal]\nSystemMaxUse=2G\nSystemMaxFileSize=1G\n' >"$ROOT/etc/systemd/journald.conf"
  printf '[Journal]\nSystemMaxUse=2G\nSystemMaxFileSize=1G\n' >"$DROPINS/10-early.conf"
  printf '[Journal]\nSystemMaxUse=512M\nSystemMaxFileSize=256M\n' >"$vendor/20-final.conf"
  printf '[Journal]\nSystemMaxUse=2G\nSystemMaxFileSize=1G\n' >"$vendor/30-hidden.conf"
  ln -s /dev/null "$DROPINS/30-hidden.conf"
  printf '[Journal]\nSystemMaxFileSize=1G\n' >"$vendor/40-replaced.conf"
  printf '[Journal]\nSystemMaxFileSize=256M\n' >"$DROPINS/40-replaced.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -eq 0 ]
  [ ! -e "$MANAGED" ]
}

@test "a later oversized journal setting is reported without rewriting the policy" {
  command -v systemd-analyze >/dev/null || skip 'systemd-analyze is required'
  cp "$POLICY/journal.conf" "$MANAGED"
  printf '[Journal]\nSystemMaxFileSize=1G\n' >"$DROPINS/zzz-local.conf"
  run bash "$POLICY/install.sh" --root "$ROOT"
  [ "$status" -ne 0 ]
  [[ "$output" == *'a later journald setting overrides the 1G cap'* ]]
  cmp "$POLICY/journal.conf" "$MANAGED"
}

@test "logrotate rotates an oversized syslog before daily and skips duplicate distro entries" {
  local logrotate_bin
  logrotate_bin=$(PATH=/usr/sbin:/sbin:$PATH command -v logrotate) || skip 'logrotate is required'
  local logs="$ROOT/log" configs="$ROOT/etc/logrotate.d"
  mkdir -p "$logs" "$configs"
  sed "s|/var/log/|$logs/|g" "$POLICY/00-dotfiles-system-logs" >"$configs/00-dotfiles-system-logs"
  printf '%s/syslog %s/messages %s/auth.log {\n    weekly\n    missingok\n}\n' "$logs" "$logs" "$logs" >"$configs/rsyslog"
  printf 'include %s\n' "$configs" >"$ROOT/etc/logrotate.conf"
  truncate -s 51M "$logs/syslog"
  touch "$logs/auth.log"

  run "$logrotate_bin" -d -s /dev/null "$ROOT/etc/logrotate.conf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"considering log $logs/syslog"*'log needs rotating'* ]]
  [[ "$output" == *"considering log $logs/auth.log"* ]]
  [[ "$output" == *"$logs/messages does not exist -- skipping"* ]]
  [ "$(grep -Fc "considering log $logs/syslog" <<<"$output")" -eq 1 ]
}
