#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "Herdr agent-state session paths pass" {
  run env -u HERDR_ENV -u HERDR_SOCKET_PATH -u HERDR_PANE_ID -u REX_BLOCK -u REX_SERVER \
    node --test "$REPO_ROOT/tests/herdr_pi_agent_state.test.mjs"

  [ "$status" -eq 0 ]
}

@test "Rex agent-state transitions pass" {
  run env -u HERDR_ENV -u HERDR_SOCKET_PATH -u HERDR_PANE_ID -u REX_BLOCK -u REX_SERVER \
    node --test "$REPO_ROOT/tests/rex_pi_agent_state.test.mjs"

  [ "$status" -eq 0 ]
  [[ "$output" != *$'\033]7501;'* ]]
}
