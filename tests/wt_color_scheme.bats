#!/usr/bin/env bats

load test_helper

SCRIPT_PATH() { printf '%s\n' "$REPO_ROOT/platforms/windows/wt-color-scheme.sh"; }

setup() {
  setup_dotfiles_test
  export PATH="$STUB_BIN:/usr/local/bin:/usr/bin:/bin:$SANDBOX_TOOL_BIN"
  SETTINGS="$TEST_ROOT/settings.json"
}

# A settings.json with no schemes and no profile default -- the shape Windows
# Terminal ships, and the one this repo's own machine started from.
write_bare_settings() {
  cat >"$SETTINGS" <<'JSON'
{"profiles":{"defaults":{},"list":[{"name":"Ubuntu"}]},"schemes":[]}
JSON
}

@test "WSL kernel is recognized without distro environment inherited by a service terminal" {
  stub_command uname 'printf "Linux\n"'
  stub_command grep 'if [[ "${@: -1}" == /proc/version ]]; then exit 0; fi; exec /usr/bin/grep "$@"'
  local missing_user='__dotfiles_test_no_windows_user__'
  [ ! -e "/mnt/c/Users/$missing_user" ]
  run bash -c 'unset WSL_DISTRO_NAME WT_SETTINGS_PATH; exec bash "$1" --check --win-user "$2"' _ "$(SCRIPT_PATH)" "$missing_user"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No such Windows user directory"* ]]
  [[ "$output" != *"Not inside WSL"* ]]
}

@test "distro environment alone does not make a non WSL kernel eligible" {
  stub_command uname 'printf "Linux\n"'
  stub_command grep 'if [[ "${@: -1}" == /proc/version ]]; then exit 1; fi; exec /usr/bin/grep "$@"'
  run bash -c 'unset WT_SETTINGS_PATH; export WSL_DISTRO_NAME=Ubuntu; exec bash "$1" --check --win-user __dotfiles_test_no_windows_user__' _ "$(SCRIPT_PATH)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not inside WSL"* ]]
}

@test "the scheme is installed and made the profile default" {
  write_bare_settings

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)"
  [ "$status" -eq 0 ]

  run jq -r '.profiles.defaults.colorScheme' "$SETTINGS"
  [[ "$output" == "Tokyo Night" ]]
  run jq -r '[.schemes[] | select(.name == "Tokyo Night")] | length' "$SETTINGS"
  [[ "$output" == "1" ]]
}

@test "re-running is idempotent and rewrites nothing" {
  write_bare_settings
  env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" >/dev/null

  # jq reformats the whole document, so a byte-wise idempotence check would
  # report drift forever and cut a backup on every run. Assert the file is not
  # touched at all on the second pass.
  local before after
  before="$(md5sum <"$SETTINGS")"
  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Already applied"* ]]
  after="$(md5sum <"$SETTINGS")"
  [[ "$before" == "$after" ]]
}

@test "--check reports state without writing" {
  write_bare_settings
  local before
  before="$(md5sum <"$SETTINGS")"

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not applied"* ]]
  [[ "$(md5sum <"$SETTINGS")" == "$before" ]]

  env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" >/dev/null
  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"Already applied"* ]]
}

@test "duplicate entries of the same name collapse to exactly one" {
  # Windows Terminal does not write duplicates itself, but a hand-edited or
  # merged settings.json can hold two entries with the same name, and which one
  # wins is not something to leave to chance. Replacing in place would keep
  # both; `any`-based detection would then call it applied and never normalise.
  cat >"$SETTINGS" <<'JSON'
{"profiles":{"defaults":{},"list":[{"name":"Ubuntu"}]},
 "schemes":[{"name":"Keepme","background":"#000000"},
            {"name":"Tokyo Night","background":"#BADBAD"},
            {"name":"Tokyo Night","background":"#0FF1CE"}]}
JSON

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --check
  [ "$status" -eq 1 ]

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)"
  [ "$status" -eq 0 ]

  run jq -r '[.schemes[] | select(.name == "Tokyo Night")] | length' "$SETTINGS"
  [[ "$output" == "1" ]]
  run jq -r '.schemes[] | select(.name == "Tokyo Night") | .background' "$SETTINGS"
  [[ "$output" == "#1A1B26" ]]

  # Unrelated schemes survive.
  run jq -r '[.schemes[] | select(.name == "Keepme")] | length' "$SETTINGS"
  [[ "$output" == "1" ]]

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --check
  [ "$status" -eq 0 ]
}

@test "profiles with an explicit colorScheme keep it" {
  cat >"$SETTINGS" <<'JSON'
{"profiles":{"defaults":{},"list":[{"name":"Ubuntu"},{"name":"Tmux","colorScheme":"Ubuntu"}]},"schemes":[]}
JSON

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Tmux"* ]]

  run jq -r '.profiles.list[] | select(.name == "Tmux") | .colorScheme' "$SETTINGS"
  [[ "$output" == "Ubuntu" ]]
}

@test "a settings.json containing comments is refused rather than mangled" {
  # jq cannot parse JSONC. Rewriting such a file would silently drop every
  # comment the user wrote.
  cat >"$SETTINGS" <<'JSON'
{
  // keep me
  "profiles": {"defaults": {}, "list": []},
  "schemes": []
}
JSON
  local before
  before="$(md5sum <"$SETTINGS")"

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not plain JSON"* ]]
  [[ "$(md5sum <"$SETTINGS")" == "$before" ]]
}

@test "a missing WT_SETTINGS_PATH is refused" {
  run env WT_SETTINGS_PATH="$TEST_ROOT/nope.json" bash "$(SCRIPT_PATH)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not exist"* ]]
}

# ── Windows user discovery ───────────────────────────────────────────────────

WT_STORE_DIR='AppData/Local/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState'

# Pretend to be WSL, with a fake users root in place of /mnt/c/Users.
fake_windows_users() {
  stub_command uname 'printf "Linux\n"'
  stub_command grep 'if [[ "${@: -1}" == /proc/version ]]; then exit 0; fi; exec /usr/bin/grep "$@"'
  USERS_DIR="$TEST_ROOT/Users"
  mkdir -p "$USERS_DIR/Public" "$USERS_DIR/Default"
}

add_terminal_user() {
  mkdir -p "$USERS_DIR/$1/$WT_STORE_DIR"
  write_bare_settings
  cp "$SETTINGS" "$USERS_DIR/$1/$WT_STORE_DIR/settings.json"
}

run_discovery() {
  run env -u WT_SETTINGS_PATH -u WT_WINDOWS_USER WT_USERS_ROOT="$USERS_DIR" \
    bash "$(SCRIPT_PATH)" "$@" </dev/null
}

@test "service accounts without Windows Terminal do not make discovery ambiguous" {
  fake_windows_users
  add_terminal_user realuser
  mkdir -p "$USERS_DIR/CodexSandboxOffline" "$USERS_DIR/WsiAccount" "$USERS_DIR/host_WsiAccount_\$"
  # /mnt/c shows another account's profile as traversable but unreadable.
  chmod 111 "$USERS_DIR/WsiAccount"

  run_discovery
  chmod 755 "$USERS_DIR/WsiAccount"
  [ "$status" -eq 0 ]

  run jq -r '.profiles.defaults.colorScheme' "$USERS_DIR/realuser/$WT_STORE_DIR/settings.json"
  [[ "$output" == "Tokyo Night" ]]
}

@test "several Windows Terminal users still require a choice" {
  fake_windows_users
  add_terminal_user first
  add_terminal_user second
  mkdir -p "$USERS_DIR/WsiAccount"

  run_discovery --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Multiple Windows users found"* ]]
  [[ "$output" != *"WsiAccount"* ]]

  run_discovery --check --win-user second
  [ "$status" -eq 1 ]
  [[ "$output" == *"Users/second/"* ]]
  [[ "$output" == *"Not applied"* ]]
}

@test "no Windows Terminal user is reported plainly" {
  fake_windows_users
  mkdir -p "$USERS_DIR/realuser"

  run_discovery --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"No Windows user with a Windows Terminal settings.json"* ]]

  run_discovery --check --win-user realuser
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not find Windows Terminal settings.json for user realuser"* ]]
}

# ── Argument handling ────────────────────────────────────────────────────────
# The flag is accepted in both spellings, a missing value is caught rather than
# swallowing the next flag, and the help text stays in sync with the header.

@test "--win-user is accepted in both spellings" {
  write_bare_settings

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user someone --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not applied"* ]]

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user=someone --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not applied"* ]]
}

@test "--win-user without a value is rejected" {
  # Without the arity check the following flag becomes the username, and the
  # script goes looking for /mnt/c/Users/--check.
  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires a value"* ]]
}

@test "--win-user rejects an empty value rather than ignoring the flag" {
  # An empty username silently fell through to host discovery, behaving as if
  # the flag had never been passed.
  write_bare_settings

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user "" --check
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires a value"* ]]

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user= --check
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires a value"* ]]
}

@test "--win-user rejects an option-like value instead of swallowing the flag" {
  # The sharp case: `--win-user --check` consumed --check as the username, so
  # the run lost its read-only flag and wrote settings.json instead. Assert the
  # file is untouched, not merely that the exit status is non-zero.
  write_bare_settings
  local before
  before="$(md5sum <"$SETTINGS")"

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user --check
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires a value"* ]]
  [[ "$(md5sum <"$SETTINGS")" == "$before" ]]

  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --win-user=--dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires a value"* ]]
  [[ "$(md5sum <"$SETTINGS")" == "$before" ]]
}

@test "an unknown argument is still rejected" {
  run env WT_SETTINGS_PATH="$SETTINGS" bash "$(SCRIPT_PATH)" --nonsense
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unknown argument"* ]]
}

@test "--help documents --win-user" {
  # The help text is derived from the leading comment block rather than a fixed
  # line range, so a header edit cannot silently truncate it.
  run bash "$(SCRIPT_PATH)" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--win-user"* ]]
  [[ "$output" == *"WT_SETTINGS_PATH"* ]]
}
