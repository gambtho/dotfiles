#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "Herdr prompt-state adapter behavior passes" {
  run env -u HERDR_ENV -u HERDR_SOCKET_PATH -u HERDR_PANE_ID -u REX_BLOCK -u REX_SERVER \
    node --test "$REPO_ROOT/tests/herdr_pi_prompt_state.test.mjs"

  [ "$status" -eq 0 ]
}
