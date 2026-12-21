#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  POLICY="$REPO_ROOT/platforms/linux/server-logs"
  ROOT="$TEST_ROOT/root"
  mkdir -p "$ROOT/etc/systemd/journald.conf.d"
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
