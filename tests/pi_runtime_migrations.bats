#!/usr/bin/env bats

load test_helper

setup() {
  # Preserve discovery without requiring Pi for tests that publish nothing.
  HOST_PI=$(resolve_host_tool pi) || HOST_PI=""
  export HOST_PI
  setup_dotfiles_test
  export AGENT="$TEST_ROOT/agent" OWNED="$TEST_ROOT/owned"
  mkdir -p "$AGENT" "$OWNED/ai/pi/config"
  export PI_AI_REFRESH_PREFERENCES=0
}

migration() {
  run bash -c '
    set -euo pipefail
    installer=$(<"$REPO_ROOT/ai/pi/install.sh")
    installer=${installer%$'\''\nmain "$@"'\''}
    eval "$installer"
    [[ ! -f "$ROOT/ai/pi/migrate-runtime-config.sh" ]] || source "$ROOT/ai/pi/migrate-runtime-config.sh"
    PI_AGENT_DIR=$AGENT
    PI_HOST_ROOT=${PI_TEST_HOST_ROOT:-}
    PI_BINARY=$HOST_PI
    MANAGED_SOURCE_ROOTS=("$OWNED" "$REPO_ROOT")
    MODE=${TEST_MODE:-apply}
    "$@"
  ' "$REPO_ROOT/ai/pi/install.sh" "$@"
}

snapshot() {
  {
    find "$AGENT" -printf '%y %m %P -> %l\n'
    find "$AGENT" -type f -exec sha256sum {} +
  } | sort
}

seed_preferences() {
  # Independent future-baseline literals, not rendered by the migration code.
  printf '%s\n' '{"defaultProvider":"github-copilot","defaultModel":"gpt-6.1-sol","defaultTools":["+codemode"],"codemode":{"mode":"on"},"compaction":{"enabled":true,"reserveTokens":16384,"keepRecentTokens":20000,"modelOverrides":{"github-copilot/gpt-6-luna":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/gpt-6.1-sol":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/gpt-6-astra":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/claude-opus-5.5":{"reserveTokens":650000,"keepRecentTokens":60000}}}}' >"$TEST_ROOT/settings-baseline.json"
  printf '%s\n' '{"modes":{"rush":{"provider":"github-copilot","modelId":"gpt-6-luna"},"smart":{"provider":"github-copilot","modelId":"gpt-6.1-sol"},"deep":{"provider":"github-copilot","modelId":"gpt-6-astra"},"review":{"provider":"github-copilot","modelId":"claude-opus-5.5"}}}' >"$TEST_ROOT/modes-baseline.json"
  printf '%s\n' '{"defaultProvider":"github-copilot","defaultModel":"gpt-5.6-sol","theme":"custom","defaultTools":["read","+custom","-codemode"],"codemode":{"mode":"only","inlineBudget":1234},"compaction":{"enabled":false,"reserveTokens":650000,"keepRecentTokens":60000,"extra":"keep","modelOverrides":{"custom/model":{"reserveTokens":321},"github-copilot/gpt-6-astra":{"reserveTokens":42,"extra":true}}},"unrelated":{"keep":true}}' >"$AGENT/settings.json"
  printf '%s\n' '{"currentMode":"custom","modes":{"rush":{"provider":"github-copilot","modelId":"gpt-5.4-mini","color":"pink","extra":true},"smart":{"provider":"github-copilot","modelId":"gpt-5.6-sol"},"deep":{"provider":"github-copilot","modelId":"gpt-5.6-terra"},"review":{"provider":"github-copilot","modelId":"claude-opus-5"},"custom":{"provider":"other","modelId":"custom","color":"red"}}}' >"$AGENT/modes.json"
}

refresh() {
  migration refresh_pi_preferences "$AGENT/settings.json" "$AGENT/modes.json" "$TEST_ROOT/settings-baseline.json" "$TEST_ROOT/modes-baseline.json"
}

@test "Pi desktop driver is linked only on WSL and its preflight writes nothing" {
  migration eval 'grep() { return 1; }; reconcile_ui_drive'
  [ "$status" -eq 0 ]
  [ ! -e "$AGENT/bin" ]
  TEST_MODE=check migration eval 'grep() { return 0; }; reconcile_ui_drive'
  [ "$status" -eq 0 ]
  [ ! -e "$AGENT/bin" ]
  migration eval 'grep() { return 0; }; reconcile_ui_drive'
  [ "$status" -eq 0 ]
  assert_symlink_target "$AGENT/bin/ui-drive" "$REPO_ROOT/libexec/ui-drive"
}

@test "refresh is opt-in and ordinary reconciliation preserves later preference drift" {
  seed_preferences
  local before
  before=$(snapshot)
  refresh
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
  export PI_AI_REFRESH_PREFERENCES=1
  refresh
  [ "$status" -eq 0 ]
  local candidate="$TEST_ROOT/drift.json"
  jq '.defaultModel="custom" | .codemode.mode="only"' "$AGENT/settings.json" >"$candidate"
  mv "$candidate" "$AGENT/settings.json"
  export PI_AI_REFRESH_PREFERENCES=0
  before=$(snapshot)
  refresh
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "refresh fails rather than skips when no Pi host was selected" {
  seed_preferences
  # The installer falls back to `command -v pi`, which a system Pi would satisfy.
  stub_command pi 'exit 99'
  local no_pi_path="$TEST_ROOT/no-pi-bin" tool
  mkdir -p "$no_pi_path"
  for tool in awk basename bash cat chmod cmp cp cut date dirname env find grep head jq ln mkdir mktemp mv readlink rm sed sha256sum sort stat tail touch tr uname; do
    ln -s "$(command -v "$tool")" "$no_pi_path/$tool"
  done
  PATH="$no_pi_path" run command -v pi
  [ "$status" -ne 0 ]
  export PI_AI_REFRESH_PREFERENCES=1 HOST_PI=""
  PATH="$no_pi_path" PI_TEST_HOST_ROOT="" refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *"Pi executable not found on PATH"* ]]
}

@test "explicit refresh selectively upgrades legacy roles compaction and Codemode preserving extras" {
  seed_preferences
  export PI_AI_REFRESH_PREFERENCES=1
  refresh
  [ "$status" -eq 0 ]
  jq -e '.defaultModel == "gpt-6.1-sol" and .theme == "custom" and .unrelated.keep and .codemode == {"mode":"on","inlineBudget":1234} and .defaultTools == ["read","+custom","-codemode","+codemode"] and .compaction.enabled == false and .compaction.reserveTokens == 16384 and .compaction.keepRecentTokens == 20000 and .compaction.extra == "keep" and .compaction.modelOverrides["custom/model"].reserveTokens == 321 and .compaction.modelOverrides["github-copilot/gpt-6-astra"] == {"reserveTokens":42,"keepRecentTokens":60000,"extra":true} and .compaction.modelOverrides["github-copilot/gpt-6-luna"] == {"reserveTokens":650000,"keepRecentTokens":60000} and .compaction.modelOverrides["github-copilot/gpt-6.1-sol"] == {"reserveTokens":650000,"keepRecentTokens":60000} and .compaction.modelOverrides["github-copilot/claude-opus-5.5"] == {"reserveTokens":650000,"keepRecentTokens":60000}' "$AGENT/settings.json"
  jq -e '.currentMode == "custom" and .modes.rush == {"provider":"github-copilot","modelId":"gpt-6-luna","color":"pink","extra":true} and .modes.smart.modelId == "gpt-6.1-sol" and .modes.deep.modelId == "gpt-6-astra" and .modes.review.modelId == "claude-opus-5.5" and .modes.custom == {"provider":"other","modelId":"custom","color":"red"}' "$AGENT/modes.json"
  [ "$(stat -c %a "$AGENT/settings.json.backup")" = 600 ]
  [ "$(stat -c %a "$AGENT/modes.json.backup")" = 600 ]
  local before
  before=$(snapshot)
  refresh
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "refresh adds compaction overrides when the old settings have none" {
  seed_preferences
  printf '{"compaction":{"reserveTokens":650000,"keepRecentTokens":60000}}\n' >"$AGENT/settings.json"
  export PI_AI_REFRESH_PREFERENCES=1
  refresh
  [ "$status" -eq 0 ]
  jq -e '.compaction.reserveTokens == 16384 and .compaction.keepRecentTokens == 20000 and .compaction.modelOverrides == {"github-copilot/gpt-6-luna":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/gpt-6.1-sol":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/gpt-6-astra":{"reserveTokens":650000,"keepRecentTokens":60000},"github-copilot/claude-opus-5.5":{"reserveTokens":650000,"keepRecentTokens":60000}}' "$AGENT/settings.json"
}

@test "refresh preserves unknown models custom token values and non-Copilot roles" {
  seed_preferences
  printf '%s\n' '{"defaultProvider":"other","defaultModel":"gpt-6-sol","defaultTools":["+codemode","+extra"],"compaction":{"reserveTokens":99,"keepRecentTokens":88,"modelOverrides":{"unknown/model":{"keepRecentTokens":77}}}}' >"$AGENT/settings.json"
  printf '%s\n' '{"modes":{"rush":{"provider":"other","modelId":"gpt-5.4-mini"},"smart":{"provider":"github-copilot","modelId":"custom"}}}' >"$AGENT/modes.json"
  export PI_AI_REFRESH_PREFERENCES=1
  refresh
  [ "$status" -eq 0 ]
  jq -e '.defaultProvider == "other" and .defaultModel == "gpt-6-sol" and .defaultTools == ["+codemode","+extra"] and .compaction == {"reserveTokens":99,"keepRecentTokens":88,"modelOverrides":{"unknown/model":{"keepRecentTokens":77}}}' "$AGENT/settings.json"
  jq -e '.modes.rush.provider == "other" and .modes.rush.modelId == "gpt-5.4-mini" and .modes.smart.modelId == "custom"' "$AGENT/modes.json"
}

@test "refresh recognizes authored old role values and defaults missing tool list additively" {
  seed_preferences
  printf '{"defaultProvider":"github-copilot","defaultModel":"gpt-6-sol"}\n' >"$AGENT/settings.json"
  printf '{"modes":{"rush":{"provider":"github-copilot","modelId":"gpt-6-luna"},"smart":{"provider":"github-copilot","modelId":"gpt-6-sol"},"deep":{"provider":"github-copilot","modelId":"gpt-6-astra"},"review":{"provider":"github-copilot","modelId":"claude-opus-5.5"}}}\n' >"$AGENT/modes.json"
  export PI_AI_REFRESH_PREFERENCES=1
  refresh
  [ "$status" -eq 0 ]
  jq -e '.defaultModel == "gpt-6.1-sol" and .defaultTools == ["+codemode"] and .codemode.mode == "on"' "$AGENT/settings.json"
  jq -e '.modes.smart.modelId == "gpt-6.1-sol" and .modes.deep.modelId == "gpt-6-astra"' "$AGENT/modes.json"
}

@test "invalid refresh documents fail before any publication" {
  seed_preferences
  printf '{broken\n' >"$AGENT/modes.json"
  export PI_AI_REFRESH_PREFERENCES=1
  local before
  before=$(snapshot)
  refresh
  [ "$status" -ne 0 ]
  [[ "$output" == *JSON* ]]
  [ "$before" = "$(snapshot)" ]
}

@test "owned child exclusions converge source versions while preserving unknown entries and preferences" {
  printf '%s\n' '{"maxConcurrent":2,"excludedExtensionPackages":["npm:pi-web-access@0.27.0","npm:custom-local-ui@1.0.0","git:github.com/tmustier/pi-extensions@old","npm:pi-web-access@0.20.0","https://github.com/tmustier/pi-extensions@old","npm:pi-web-access-extra@1"]}' >"$AGENT/subagents.json"
  printf '%s\n' '{"maxConcurrent":4,"excludedExtensionPackages":["npm:pi-web-access","git:github.com/tmustier/pi-extensions","npm:pi-file-context","npm:pi-sub-bar"]}' >"$TEST_ROOT/subagents-baseline.json"
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$TEST_ROOT/subagents-baseline.json"
  [ "$status" -eq 0 ]
  jq -e '.maxConcurrent == 2 and .excludedExtensionPackages == ["npm:pi-web-access","npm:custom-local-ui@1.0.0","git:github.com/tmustier/pi-extensions","https://github.com/tmustier/pi-extensions@old","npm:pi-web-access-extra@1","npm:pi-file-context","npm:pi-sub-bar"]' "$AGENT/subagents.json"
  [ "$(stat -c %a "$AGENT/subagents.json.backup")" = 600 ]
  local before
  before=$(snapshot)
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$TEST_ROOT/subagents-baseline.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "retiring file editor removes only owned Git exclusions without changing preferences" {
  printf '%s\n' '{"maxConcurrent":2,"wrapUpTurns":7,"custom":{"keep":true},"excludedExtensionPackages":["git:github.com/gambtho/pi-file-editor","git:github.com/gambtho/pi-file-editor@v0.1.0","git:github.com/gambtho/pi-file-editor@other","git:github.com/gambtho/pi-file-editor-extra@v1","https://github.com/gambtho/pi-file-editor@old","npm:custom"]}' >"$AGENT/subagents.json"
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  [ "$status" -eq 0 ]
  jq -e '
    .maxConcurrent == 2 and .wrapUpTurns == 7 and .custom == {keep:true}
    and (.excludedExtensionPackages | map(select(test("^git:github[.]com/gambtho/pi-file-editor(@|$)"))) == [])
    and (.excludedExtensionPackages[:3] == ["git:github.com/gambtho/pi-file-editor-extra@v1", "https://github.com/gambtho/pi-file-editor@old", "npm:custom"])
  ' "$AGENT/subagents.json"
  local before
  before=$(snapshot)
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "replacing file context with pi-files swaps only the owned child exclusion" {
  printf '%s\n' '{"maxConcurrent":2,"excludedExtensionPackages":["npm:@narumitw/pi-file-context","npm:@narumitw/pi-file-context@0.54.6","npm:@narumitw/pi-file-context-extra@1","npm:pi-file-context","npm:custom"]}' >"$AGENT/subagents.json"
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  [ "$status" -eq 0 ]
  jq -e '
    .maxConcurrent == 2
    and .excludedExtensionPackages[:3] == ["npm:@narumitw/pi-file-context-extra@1", "npm:pi-file-context", "npm:custom"]
    and (.excludedExtensionPackages | map(select(. == "npm:@narumitw/pi-files")) | length == 1)
    and (.excludedExtensionPackages | map(select(test("^npm:@narumitw/pi-file-context(@|$)"))) == [])
  ' "$AGENT/subagents.json"
}

@test "retired owned child exclusions disappear without altering opaque lookalikes or preferences" {
  printf '%s\n' '{"maxConcurrent":2,"custom":{"keep":true},"excludedExtensionPackages":["npm:@narumitw/pi-caffeinate","npm:@narumitw/pi-caffeinate@0.49.11","npm:@narumitw/pi-caffeinate@0.50.0-beta.1","npm:@narumitw/pi-caffeinate-extra@1","./pi-caffeinate","https://github.com/narumiruna/pi-caffeinate","npm:@custom/pi-caffeinate@1","npm:@narumitw/pi-caffeinate@","npm:@narumitw/pi-caffeinate@1@custom","npm:@narumitw/pi-caffeinate@1 custom","npm:shitty-extensions","npm:shitty-extensions@1.0.4","npm:shitty-extensions@1.0.9","npm:shitty-extensions@1.1.0-beta.1","npm:shitty-extensions-extra@1","npm:@custom/shitty-extensions@1","https://github.com/hjanuschka/shitty-extensions","git:github.com/hjanuschka/shitty-extensions@old","./shitty-extensions","npm:shitty-extensions@","npm:shitty-extensions@1@custom","npm:shitty-extensions@1 custom","npm:custom@1","npm:custom@1","npm:pi-web-access@old"]}' >"$AGENT/subagents.json"
  cp "$AGENT/subagents.json" "$TEST_ROOT/prior-exclusions.json"
  printf '%s\n' '{"maxConcurrent":4,"excludedExtensionPackages":["npm:pi-web-access"]}' >"$TEST_ROOT/subagents-baseline.json"
  local before
  before=$(snapshot)
  export TEST_MODE=check
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$TEST_ROOT/subagents-baseline.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *Would*back*up* ]]
  [ "$before" = "$(snapshot)" ]
  export TEST_MODE=apply
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$TEST_ROOT/subagents-baseline.json"
  [ "$status" -eq 0 ]
  jq -e '.maxConcurrent == 2 and .custom == {"keep":true} and .excludedExtensionPackages == ["npm:@narumitw/pi-caffeinate-extra@1","./pi-caffeinate","https://github.com/narumiruna/pi-caffeinate","npm:@custom/pi-caffeinate@1","npm:@narumitw/pi-caffeinate@","npm:@narumitw/pi-caffeinate@1@custom","npm:@narumitw/pi-caffeinate@1 custom","npm:shitty-extensions-extra@1","npm:@custom/shitty-extensions@1","https://github.com/hjanuschka/shitty-extensions","git:github.com/hjanuschka/shitty-extensions@old","./shitty-extensions","npm:shitty-extensions@","npm:shitty-extensions@1@custom","npm:shitty-extensions@1 custom","npm:custom@1","npm:custom@1","npm:pi-web-access"]' "$AGENT/subagents.json"
  cmp "$TEST_ROOT/prior-exclusions.json" "$AGENT/subagents.json.backup"
  [ "$(stat -c %a "$AGENT/subagents.json.backup")" = 600 ]
  [ "$(stat -c %a "$AGENT/subagents.json")" = 600 ]
  before=$(snapshot)
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$TEST_ROOT/subagents-baseline.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "retired exclusion migration refuses a concurrent replacement without clobbering it" {
  printf '{"excludedExtensionPackages":["npm:shitty-extensions@1.0.4"]}\n' >"$AGENT/subagents.json"
  migration eval '
    original=$(declare -f backup_regular_contents)
    eval "${original/backup_regular_contents/original_backup}"
    backup_regular_contents() { original_backup "$@"; printf "{\"custom\":\"concurrent\"}\n" >"$1"; }
    reconcile_child_exclusions "$PI_AGENT_DIR/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  '
  [ "$status" -ne 0 ]
  [[ "$output" == *changed*during* ]]
  jq -e '. == {"custom":"concurrent"}' "$AGENT/subagents.json"
  jq -e '. == {"excludedExtensionPackages":["npm:shitty-extensions@1.0.4"]}' "$AGENT/subagents.json.backup"
  [ "$(stat -c %a "$AGENT/subagents.json.backup")" = 600 ]
}

@test "exclusions preserve custom duplicates and never add permission guard or skill packages" {
  printf '%s\n' '{"excludedExtensionPackages":["npm:custom@1","npm:custom@1"]}' >"$AGENT/subagents.json"
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  [ "$status" -eq 0 ]
  jq -e '[.excludedExtensionPackages[] | select(. == "npm:custom@1")] | length == 2' "$AGENT/subagents.json"
  jq -e 'all(.excludedExtensionPackages[]; (test("permission-system|worktree-guard|superpowers|agent-skills") | not))' "$AGENT/subagents.json"
}

@test "invalid exclusion arrays fail without backup or publication" {
  local value before
  for value in '{bad' '[]' '{"excludedExtensionPackages":[42]}' '{"excludedExtensionPackages":null}'; do
    printf '%s\n' "$value" >"$AGENT/subagents.json"
    before=$(snapshot)
    migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
    [ "$status" -ne 0 ]
    [[ "$output" == *Invalid*JSON* || "$output" == *Invalid*exclusion* ]]
    [ "$before" = "$(snapshot)" ]
  done
}

@test "file context refresh only changes known old default and preserves custom shortcuts and fields" {
  printf '{"openShortcut":"ctrl+shift+x","extra":true}\n' >"$AGENT/pi-file-context.json"
  migration refresh_pi_file_context "$AGENT/pi-file-context.json" "$REPO_ROOT/ai/pi/config/file-context.json"
  [ "$status" -eq 0 ]
  [ "$(jq -r .openShortcut "$AGENT/pi-file-context.json")" = ctrl+shift+x ]
  export PI_AI_REFRESH_PREFERENCES=1
  migration refresh_pi_file_context "$AGENT/pi-file-context.json" "$REPO_ROOT/ai/pi/config/file-context.json"
  [ "$status" -eq 0 ]
  jq -e '.openShortcut == "f8" and .extra == true' "$AGENT/pi-file-context.json"
  local before
  before=$(snapshot)
  migration refresh_pi_file_context "$AGENT/pi-file-context.json" "$REPO_ROOT/ai/pi/config/file-context.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
  printf '{"openShortcut":"alt+o","extra":true}\n' >"$AGENT/pi-file-context.json"
  before=$(snapshot)
  migration refresh_pi_file_context "$AGENT/pi-file-context.json" "$REPO_ROOT/ai/pi/config/file-context.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}

@test "check mode evaluates each pending migration without files backups or directories" {
  seed_preferences
  printf '{"maxConcurrent":2,"excludedExtensionPackages":["npm:pi-web-access@old"]}\n' >"$AGENT/subagents.json"
  printf '{"openShortcut":"ctrl+shift+x"}\n' >"$AGENT/pi-file-context.json"
  export PI_AI_REFRESH_PREFERENCES=1 TEST_MODE=check
  local before
  before=$(snapshot)
  refresh
  [ "$status" -eq 0 ]
  migration reconcile_child_exclusions "$AGENT/subagents.json" "$REPO_ROOT/ai/pi/config/subagents.json"
  [ "$status" -eq 0 ]
  migration refresh_pi_file_context "$AGENT/pi-file-context.json" "$REPO_ROOT/ai/pi/config/file-context.json"
  [ "$status" -eq 0 ]
  [ "$before" = "$(snapshot)" ]
}
