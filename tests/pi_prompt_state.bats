#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
}

@test "Pi prompt-state and Rex activity adapters pass" {
  run node --test "$REPO_ROOT/tests/pi_prompt_state.test.mjs" "$REPO_ROOT/tests/rex_pi_agent_state.test.mjs"

  [ "$status" -eq 0 ]
}
