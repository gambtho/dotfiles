#!/usr/bin/env bats
# Each test intentionally exports its own settings for the child command.
# shellcheck disable=SC2030,SC2031

setup() {
  LOGIN="$BATS_TEST_DIRNAME/../bin/az-remote-login"
  STUBS="$BATS_TEST_TMPDIR/stubs"
  export TMPDIR="$BATS_TEST_TMPDIR/temp with spaces"
  export AZ_STUB_TRACE="$BATS_TEST_TMPDIR/az"
  export REX_STUB_TRACE="$BATS_TEST_TMPDIR/rex"
  export USER=tester LOGNAME=different
  export LOGIN_URL='https://login.example.invalid/authorize?state=example&redirect_uri=http%3A%2F%2Flocalhost%3A43219&response_mode=form_post'
  export PATH="$STUBS:$PATH"
  unset REX_BLOCK REX_SERVER AZ_REMOTE_LOGIN_SSH_TARGET AZ_REMOTE_LOGIN_VIA BROWSER
  mkdir -p "$STUBS" "$TMPDIR"

  cat >"$STUBS/az" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${BROWSER:-unset}" "$@" > "$AZ_STUB_TRACE"
for arg; do
  if [[ $arg == --use-device-code ]]; then exit 23; fi
done
exec python3 - <<'PY'
import os
import shutil
import stat
import time
import webbrowser

helper = shutil.which(os.environ['BROWSER'])
assert stat.S_IMODE(os.stat(helper).st_mode) == 0o700
assert stat.S_IMODE(os.stat(os.path.dirname(helper)).st_mode) == 0o700
opened = webbrowser.open(os.environ['LOGIN_URL'])
if not opened:
    # Like MSAL, don't assume browser launch failure means the login should stop.
    time.sleep(5)
    raise SystemExit(99)
print('stub login finished')
raise SystemExit(int(os.environ.get('AZ_STUB_EXIT', '0')))
PY
SH
  cat >"$STUBS/rex" <<'SH'
#!/usr/bin/env bash
case $2 in
  server) printf '%s\n' "${REX_STUB_STATUS:-}" ;;
  open)
    [ -z "${BROWSER+x}" ] || exit 90
    printf '%s\n' "$3" > "$REX_STUB_TRACE"
    exit "${REX_STUB_EXIT:-0}"
    ;;
  *) exit 91 ;;
esac
SH
  cat >"$STUBS/tailscale" <<'SH'
#!/usr/bin/env bash
[[ $* == 'status --json' ]] || exit 2
[[ -n ${TAILSCALE_STUB_STATUS:-} ]] || exit 1
printf '%s\n' "$TAILSCALE_STUB_STATUS"
SH
  cat >"$STUBS/hostname" <<'SH'
#!/usr/bin/env bash
[[ $* == -f ]] || exit 2
printf 'box.example.invalid\n'
SH
  chmod +x "$STUBS"/*
}

assert_no_helper() {
  [ -z "$(find "$TMPDIR" -mindepth 1 -print)" ]
}

@test "prints SSH tunnel and the exact URL, forwards Azure options, and removes the helper" {
  run "$LOGIN" --tenant example-tenant --allow-no-subscriptions --output none
  [ "$status" -eq 0 ]
  [[ $output == *'SSH target: tester@box.example.invalid (from hostname -f)'* ]]
  [[ $output == *'On your laptop, run:'*$'\n  ssh -N -L 43219:localhost:43219 tester@box.example.invalid'* ]]
  [[ $output == *"$LOGIN_URL"*'Stop the tunnel'*'stub login finished'* ]]
  [[ $output != *'no --tenant'* ]]
  [ "$(<"$AZ_STUB_TRACE")" = $'az-remote-login-browser\nlogin\n--tenant\nexample-tenant\n--allow-no-subscriptions\n--output\nnone' ]
  assert_no_helper
}

@test "SSH target preference is flag, environment, Tailscale, then hostname" {
  export REX_BLOCK=example
  export TAILSCALE_STUB_STATUS='{"Self":{"DNSName":"box.tail.example.invalid."}}'
  export AZ_REMOTE_LOGIN_SSH_TARGET=env-target

  run "$LOGIN" --ssh --ssh-target flag-target
  [ "$status" -eq 0 ]
  [[ $output == *'SSH target: flag-target (from --ssh-target)'*'ssh -N -L 43219:localhost:43219 flag-target'* ]]
  [[ $output == *'no --tenant'* ]]
  [ ! -e "$REX_STUB_TRACE" ]

  run "$LOGIN" --ssh
  [ "$status" -eq 0 ]
  [[ $output == *'SSH target: env-target (from AZ_REMOTE_LOGIN_SSH_TARGET)'* ]]

  unset AZ_REMOTE_LOGIN_SSH_TARGET
  run "$LOGIN" --ssh
  [ "$status" -eq 0 ]
  [[ $output == *'SSH target: tester@box.tail.example.invalid (from Tailscale DNS)'* ]]
}

@test "SSH relay chains two forwards and --via takes precedence over the environment" {
  export AZ_REMOTE_LOGIN_VIA=default-middle.example.invalid
  run "$LOGIN" --tenant example-tenant --ssh-target tester@box.example.invalid --via middle.example.invalid
  [ "$status" -eq 0 ]
  [[ $output == *'ssh -t -L 43219:localhost:43219 middle.example.invalid ssh -N -L 43219:localhost:43219 tester@box.example.invalid'* ]]
  [[ $output == *"$LOGIN_URL"* ]]
  [ "$(<"$AZ_STUB_TRACE")" = $'az-remote-login-browser\nlogin\n--tenant\nexample-tenant' ]

  run "$LOGIN" --tenant example-tenant
  [ "$status" -eq 0 ]
  [[ $output == *'ssh -t -L 43219:localhost:43219 default-middle.example.invalid ssh -N -L 43219:localhost:43219 tester@box.example.invalid'* ]]
}

@test "Rex opens the sign-in URL and prints a local forward to REX_SERVER" {
  export REX_BLOCK=example REX_SERVER=rex.example.invalid:7297
  run "$LOGIN" -t example-tenant
  [ "$status" -eq 0 ]
  [[ $output == *'Rex server: rex.example.invalid:7297 (from REX_SERVER)'* ]]
  [[ $output == *'rex -S rex.example.invalid:7297 forward new -L 43219:localhost:43219'* ]]
  [ "$(<"$REX_STUB_TRACE")" = "$LOGIN_URL" ]
  assert_no_helper
}

@test "Rex selects its tailnet listener rather than the local Unix socket" {
  export REX_BLOCK=example REX_SERVER=unix:///example/rex.sock
  export LOGIN_URL='https://login.example.invalid/authorize?redirect_uri=http%3a%2f%2f127.0.0.1%3a38911%2f'
  export REX_STUB_STATUS='{"tailscale":{"dns_name":"rex.tail.example.invalid."},"listeners":[{"transport":"unix","addresses":["/example/rex.sock"]},{"transport":"tailscale","addresses":["100.64.0.1:7297"]}]}'
  run "$LOGIN" --tenant=example-tenant
  [ "$status" -eq 0 ]
  [[ $output == *'rex -S rex.tail.example.invalid:7297 forward new -L 38911:localhost:38911'* ]]
  [[ $output != *'no --tenant'* ]]
  [ "$(<"$REX_STUB_TRACE")" = "$LOGIN_URL" ]
}

@test "Rex falls back to SSH without a server address and prints the URL if open fails" {
  export REX_BLOCK=example REX_STUB_EXIT=1 REX_STUB_STATUS='{}'
  run "$LOGIN" --tenant example-tenant
  [ "$status" -eq 0 ]
  [[ $output == *'ssh -N -L 43219:localhost:43219 tester@box.example.invalid'* ]]
  [[ $output == *"$LOGIN_URL"*'Rex could not open the page'* ]]
  [ "$(<"$REX_STUB_TRACE")" = "$LOGIN_URL" ]
}

@test "device-code mode preserves BROWSER and Azure's exit status without invoking Rex" {
  export BROWSER=original REX_BLOCK=example REX_SERVER=rex.example.invalid
  run "$LOGIN" --ssh-target unused --tenant example-tenant --use-device-code --allow-no-subscriptions
  [ "$status" -eq 23 ]
  [ "$(<"$AZ_STUB_TRACE")" = $'original\nlogin\n--tenant\nexample-tenant\n--use-device-code\n--allow-no-subscriptions' ]
  [[ $output != *'On your laptop'* ]]
  [ ! -e "$REX_STUB_TRACE" ]
  assert_no_helper
}

@test "missing callback port aborts the login, prints the full URL and the echo fallback, and cleans up" {
  export LOGIN_URL='https://login.example.invalid/authorize?state=example&next=http%3A%2F%2Flocalhost%3A43219&redirect_uri=https%3A%2F%2Fexample.invalid%3A43219'
  run "$LOGIN" --tenant example-tenant
  [ "$status" -eq 143 ]
  [[ $output == *'could not find a loopback callback port'*"$LOGIN_URL"*'BROWSER=echo az login'* ]]
  [[ $output != *'On your laptop, run:'* ]]
  assert_no_helper
}

@test "removes the helper after Azure exits unsuccessfully" {
  export AZ_STUB_EXIT=5
  run "$LOGIN" --tenant example-tenant
  [ "$status" -eq 5 ]
  assert_no_helper
}

@test "fails clearly if Azure CLI is not on PATH" {
  ln -s "$(command -v bash)" "$STUBS/bash"
  rm "$STUBS/az"
  bats_require_minimum_version 1.5.0
  run -127 env PATH="$STUBS" "$LOGIN"
  [[ $output == *'Azure CLI (az) is not installed or not on PATH'* ]]
  assert_no_helper
}
