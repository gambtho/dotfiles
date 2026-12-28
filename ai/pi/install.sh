#!/usr/bin/env bash

set -euo pipefail

source "$(dirname "$0")/../../libexec/common.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
# shellcheck source=libexec/lib/artifacts.sh
source "$ROOT/libexec/lib/artifacts.sh"
# shellcheck source=ai/pi/cleanup-legacy.sh
source "$ROOT/ai/pi/cleanup-legacy.sh"
# shellcheck source=ai/pi/migrate-security-stack.sh
source "$ROOT/ai/pi/migrate-security-stack.sh"
# shellcheck source=libexec/lib/pi-runtime.sh
source "$ROOT/libexec/lib/pi-runtime.sh"
# shellcheck source=ai/pi/migrate-runtime-config.sh
source "$ROOT/ai/pi/migrate-runtime-config.sh"
# shellcheck source=libexec/lib/tool-path.sh
source "$ROOT/libexec/lib/tool-path.sh"
# shellcheck source=libexec/lib/cli-version.sh
source "$ROOT/libexec/lib/cli-version.sh"
PI_PIN=$(
  source "$ROOT/config/versions.env"
  printf '%s\n' "$PI_VERSION"
)

MODE=apply
PI_HOST_ROOT=""
PERMISSION_PYTHON=""
PI_AI_RESET_MUTABLE_CONFIG="${PI_AI_RESET_MUTABLE_CONFIG:-0}"
PI_AI_REFRESH_PREFERENCES="${PI_AI_REFRESH_PREFERENCES:-0}"
PI_AI_APPLY_EFFICIENCY_PREFERENCES="${PI_AI_APPLY_EFFICIENCY_PREFERENCES:-0}"
PI_AGENT_DIR=""
PI_BINARY=""
WEB_CONFIG_PATH=""
AMP_SETTINGS_PATH=""
CANONICAL_DOTFILES_ROOT=""
MANAGED_SOURCE_ROOTS=()
managed_extensions=(pi-agent-state.ts pi-prompt-state.ts rex-agent-state.ts lane-native-editor.ts lane-permissions.ts worktree-guard.ts)

usage() {
  printf 'usage: %s [--check]\n' "$0"
}

require_permission_validation_dependencies() {
  if command_exists python3 && python3 -c 'import jsonschema' >/dev/null 2>&1; then
    PERMISSION_PYTHON=$(command -v python3)
  elif [[ -x /usr/bin/python3 ]] && /usr/bin/python3 -c 'import jsonschema' >/dev/null 2>&1; then
    PERMISSION_PYTHON=/usr/bin/python3
    log_info "Using /usr/bin/python3 for Pi permission validation; PATH python3 is unavailable or lacks jsonschema."
  else
    log_error "Python jsonschema is required for Pi permission validation; install the Python jsonschema module for PATH python3 or /usr/bin/python3 and rerun the installer."
  fi
}

resolve_pi_paths() {
  if [[ -n "${PI_CODING_AGENT_DIR:-}" && "$PI_CODING_AGENT_DIR" != /* ]]; then
    log_warning "PI_CODING_AGENT_DIR must be absolute: $PI_CODING_AGENT_DIR"
    return 1
  fi
  if [[ "/${PI_CODING_AGENT_DIR:-}/" == *'/./'* ||
    "/${PI_CODING_AGENT_DIR:-}/" == *'/../'* ]]; then
    log_warning "PI_CODING_AGENT_DIR must not contain dot segments: $PI_CODING_AGENT_DIR"
    return 1
  fi
  case "$PI_AI_RESET_MUTABLE_CONFIG" in
    0 | 1) ;;
    *)
      log_warning "PI_AI_RESET_MUTABLE_CONFIG must be 0 or 1."
      return 1
      ;;
  esac

  case "$PI_AI_REFRESH_PREFERENCES" in
    0 | 1) ;;
    *)
      log_warning "PI_AI_REFRESH_PREFERENCES must be 0 or 1."
      return 1
      ;;
  esac

  case "$PI_AI_APPLY_EFFICIENCY_PREFERENCES" in
    0 | 1) ;;
    *)
      log_warning "PI_AI_APPLY_EFFICIENCY_PREFERENCES must be 0 or 1."
      return 1
      ;;
  esac

  PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
  if [[ -n "${PI_CODING_AGENT_DIR:-}" ]]; then
    WEB_CONFIG_PATH="$PI_AGENT_DIR/web-search.json"
  elif [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
    WEB_CONFIG_PATH="$XDG_CONFIG_HOME/pi/web-search.json"
  else
    WEB_CONFIG_PATH="$HOME/.pi/web-search.json"
  fi
  AMP_SETTINGS_PATH="${XDG_CONFIG_HOME:-$HOME/.config}/amp/settings.json"
  export AMP_SETTINGS_PATH
  CANONICAL_DOTFILES_ROOT="${DOTFILES:-$HOME/.dotfiles}"

  MANAGED_SOURCE_ROOTS=("$ROOT")
  if [[ (-e "$CANONICAL_DOTFILES_ROOT" || -L "$CANONICAL_DOTFILES_ROOT") &&
    "$CANONICAL_DOTFILES_ROOT" != "$ROOT" ]]; then
    MANAGED_SOURCE_ROOTS+=("${CANONICAL_DOTFILES_ROOT%/}")
  fi
}

is_production_agent_dir() {
  local production="$HOME/.pi/agent" requested_real production_real
  [[ "$PI_AGENT_DIR" == "$production" ]] && return 0
  [[ -d "$PI_AGENT_DIR" && -d "$production" ]] || return 1
  requested_real=$(cd "$PI_AGENT_DIR" && pwd -P)
  production_real=$(cd "$production" && pwd -P)
  [[ "$requested_real" == "$production_real" ]]
}

assert_safe_pi_source() {
  [[ "$MODE" == apply ]] || return 0
  is_production_agent_dir || return 0
  [[ -d "$CANONICAL_DOTFILES_ROOT" ]] || return 0

  local canonical_real
  canonical_real=$(cd "$CANONICAL_DOTFILES_ROOT" && pwd -P)
  if [[ "$canonical_real" != "$ROOT" ]]; then
    log_warning "Refusing to publish production Pi configuration from a noncanonical checkout."
    log_warning "Use an isolated absolute PI_CODING_AGENT_DIR for pre-integration smoke tests, or rerun from the canonical checkout at $CANONICAL_DOTFILES_ROOT."
    return 1
  fi
}

is_recognized_source_link() {
  local destination=$1 suffix=$2 target root
  [[ -L "$destination" ]] || return 1
  target=$(readlink "$destination")
  for root in "${MANAGED_SOURCE_ROOTS[@]}"; do
    [[ "$target" == "${root%/}/$suffix" ]] && return 0
  done
  return 1
}

render_pi_baseline() {
  local source=$1 output=$2
  jq --arg token '__PI_AGENT_DIR__' --arg replacement "$PI_AGENT_DIR" '
    walk(
      if type == "object" then
        with_entries(.key |= gsub($token; $replacement))
      elif type == "string" then
        gsub($token; $replacement)
      else
        .
      end
    )
  ' "$source" >"$output"
  if [[ "$output" != /dev/stdout ]]; then
    jq empty "$output"
  fi
}

rendered_baseline_contents() {
  local source=$1
  render_pi_baseline "$source" /dev/stdout
}

atomic_publish_file() {
  local source=$1 destination=$2 file_mode=$3 staged
  staged=$(mktemp "${destination}.tmp.XXXXXX")
  if ! /usr/bin/install -m "$file_mode" "$source" "$staged"; then
    rm -f "$staged"
    return 1
  fi
  if ! mv -f "$staged" "$destination"; then
    rm -f "$staged"
    return 1
  fi
}

publish_pi_settings() {
  local source=$1 destination=$2 file_mode=$3
  shift 3
  if [[ -z "$PI_HOST_ROOT" ]]; then
    resolve_pi_runtime "${PI_BINARY:-$(command -v pi 2>/dev/null || true)}" || return 1
    PI_HOST_ROOT=$PI_RUNTIME_PACKAGE_ROOT
  fi
  node "$ROOT/libexec/pi-publish-settings.mjs" "$PI_HOST_ROOT" \
    "$source" "$destination" "$file_mode" "$@"
}

publish_rendered_baseline() {
  local source=$1 destination=$2 file_mode=$3 candidate
  candidate=$(mktemp "${destination}.candidate.XXXXXX")
  if ! render_pi_baseline "$source" "$candidate"; then
    rm -f "$candidate"
    return 1
  fi
  atomic_publish_file "$candidate" "$destination" "$file_mode"
  rm -f "$candidate"
}

backup_regular_contents() {
  local source=$1 destination=$2 backup
  backup=$(next_backup_path "$destination")
  if ! (umask 077 && cp -L -- "$source" "$backup") || ! chmod 0600 "$backup"; then
    rm -f "$backup"
    return 1
  fi
  printf '%s\n' "$backup"
}

permission_runtime_controls_are_valid() {
  local destination=$1
  jq -e '
    type == "object"
    and (.debugLog | type) == "boolean"
    and (.permissionReviewLog | type) == "boolean"
    and ((has("yoloMode") | not) or .yoloMode == false)
  ' "$destination" >/dev/null 2>&1
}

permission_candidate_contents() {
  local source=$1 destination=$2 rendered
  rendered=$(rendered_baseline_contents "$source") || return 1
  if [[ ! -f "$destination" ]] ||
    ! permission_runtime_controls_are_valid "$destination"; then
    printf '%s\n' "$rendered"
    return
  fi
  jq -s '
    .[0] as $baseline | .[1] as $runtime
    | $baseline + {debugLog: $runtime.debugLog}
  ' <(printf '%s\n' "$rendered") "$destination"
}

permission_destination_is_unchanged() {
  local destination=$1 kind=$2 expected_target=$3 expected_hash=$4 actual_hash
  case "$kind" in
    absent)
      [[ ! -e "$destination" && ! -L "$destination" ]]
      ;;
    file)
      [[ -f "$destination" && ! -L "$destination" ]] || return 1
      actual_hash=$(sha256_file "$destination") || return 1
      [[ "$actual_hash" == "$expected_hash" ]]
      ;;
    symlink)
      [[ -L "$destination" ]] || return 1
      [[ "$(readlink "$destination")" == "$expected_target" ]] || return 1
      if [[ "$expected_hash" == absent ]]; then
        [[ ! -e "$destination" ]]
      else
        [[ -f "$destination" ]] || return 1
        actual_hash=$(sha256_file "$destination") || return 1
        [[ "$actual_hash" == "$expected_hash" ]]
      fi
      ;;
    *)
      return 1
      ;;
  esac
}

validate_permission_before_publish_test_hook() {
  local hook=${PI_AI_TEST_PERMISSION_BEFORE_PUBLISH:-}
  local root_real hook_real home_real
  [[ -n "$hook" ]] || return 0
  if [[ -z ${BATS_TEST_TMPDIR:-} || -z ${BATS_TEST_NAME:-} ||
    -z ${BATS_TEST_FILENAME:-} ]]; then
    log_warning "Permission reconciliation test hook is unavailable outside Bats."
    return 1
  fi
  if [[ ! -d "$BATS_TEST_TMPDIR" || -L "$BATS_TEST_TMPDIR" ||
    ! -d "$hook" || -L "$hook" || ! -d "$HOME" || -L "$HOME" ]]; then
    log_warning "Permission reconciliation test hook requires real Bats directories."
    return 1
  fi
  root_real=$(cd "$BATS_TEST_TMPDIR" && pwd -P)
  hook_real=$(cd "$hook" && pwd -P)
  home_real=$(cd "$HOME" && pwd -P)
  if [[ "$hook_real" != "$root_real/"* || "$home_real" != "$root_real/"* ]]; then
    log_warning "Permission reconciliation test hook must stay below the Bats test root."
    return 1
  fi
}

run_permission_before_publish_test_hook() {
  local phase=$1 hook=${PI_AI_TEST_PERMISSION_BEFORE_PUBLISH:-}
  local hook_real attempt suffix
  [[ -n "$hook" ]] || return 0
  validate_permission_before_publish_test_hook || return 1
  hook_real=$(cd "$hook" && pwd -P)

  case "$phase" in
    before-compare) suffix='' ;;
    before-publish) suffix='-before-publish' ;;
    *)
      log_warning "Unknown permission reconciliation test-hook phase: $phase"
      return 1
      ;;
  esac

  : >"$hook_real/ready$suffix"
  chmod 0600 "$hook_real/ready$suffix"
  for ((attempt = 0; attempt < 1000; attempt++)); do
    if [[ -f "$hook_real/continue$suffix" && ! -L "$hook_real/continue$suffix" ]]; then
      return 0
    fi
    sleep 0.01
  done
  log_warning "Permission reconciliation test hook timed out during $phase."
  return 1
}

refuse_active_legacy_yolo() {
  if [[ -f "$1" ]] && jq -e 'type == "object" and .yoloMode == true' "$1" >/dev/null 2>&1; then
    log_warning "Refusing to replace the Pi permission policy while YOLO mode is active; disable YOLO in the legacy config and rerun the installer."
    return 1
  fi
}

reconcile_permission_policy() {
  local source=$1 destination=$2 package_root=$3 schema
  local kind=absent link_target='' snapshot_hash=absent candidate candidate_hash backup=''
  local rendered
  schema="$package_root/schemas/permissions.schema.json"

  jq empty "$source" >/dev/null
  if [[ -L "$destination" ]]; then
    if ! is_recognized_source_link "$destination" 'ai/pi/config/permission-system.json'; then
      log_warning "Refusing foreign mutable symlink for Pi permission policy at $destination"
      return 1
    fi
    kind=symlink
    link_target=$(readlink "$destination")
    if [[ -e "$destination" ]]; then
      [[ -f "$destination" ]] || {
        log_warning "Refusing non-file Pi permission policy link at $destination"
        return 1
      }
      snapshot_hash=$(sha256_file "$destination")
    fi
  elif [[ -e "$destination" ]]; then
    [[ -f "$destination" ]] || {
      log_warning "Refusing non-file mutable destination for Pi permission policy at $destination"
      return 1
    }
    kind='file'
    snapshot_hash=$(sha256_file "$destination")
  fi

  refuse_active_legacy_yolo "$destination" || return 1

  rendered=$(permission_candidate_contents "$source" "$destination") || return 1
  if [[ "$MODE" == check ]]; then
    if [[ "$kind" == file ]] && cmp -s <(printf '%s\n' "$rendered") "$destination"; then
      log_info "Pi permission policy already matches the authoritative tracked policy at $destination"
    else
      log_info "[dry-run] Would validate, back up if needed, and publish the authoritative Pi permission policy at $destination"
    fi
    return 0
  fi

  candidate=$(mktemp "${destination}.candidate.XXXXXX")
  if ! printf '%s\n' "$rendered" >"$candidate"; then
    rm -f "$candidate"
    return 1
  fi
  if [[ ! -d "$package_root" || -L "$package_root" ||
    ! -f "$schema" || -L "$schema" ]]; then
    log_warning "Cannot validate the Pi permission policy: exact installed schema is unavailable at $schema"
    rm -f "$candidate"
    return 1
  fi
  # Use the interpreter selected after package convergence, not the PATH shebang.
  if ! "$PERMISSION_PYTHON" "$ROOT/libexec/validate-pi-permission-config" \
    --schema "$schema" --config "$candidate"; then
    log_warning "Refusing to publish a Pi permission policy that fails the exact installed schema."
    rm -f "$candidate"
    return 1
  fi

  if ! run_permission_before_publish_test_hook before-compare; then
    rm -f "$candidate"
    return 1
  fi
  if ! permission_destination_is_unchanged \
    "$destination" "$kind" "$link_target" "$snapshot_hash"; then
    log_warning "Pi permission policy changed during reconciliation; preserving the runtime change and refusing publication."
    rm -f "$candidate"
    return 1
  fi
  if [[ "$kind" == file ]] && cmp -s "$candidate" "$destination"; then
    rm -f "$candidate"
    log_info "Pi permission policy already matches the authoritative tracked policy at $destination"
    return 0
  fi

  candidate_hash=$(sha256_file "$candidate")
  if [[ "$kind" != absent && "$snapshot_hash" != absent ]]; then
    backup=$(backup_regular_contents "$destination" "$destination") || {
      rm -f "$candidate"
      return 1
    }
  fi
  if ! run_permission_before_publish_test_hook before-publish; then
    rm -f "$candidate"
    return 1
  fi
  if ! permission_destination_is_unchanged \
    "$destination" "$kind" "$link_target" "$snapshot_hash"; then
    log_warning "Pi permission policy changed during reconciliation; preserving the runtime change and refusing publication."
    rm -f "$candidate"
    return 1
  fi
  if ! atomic_publish_file "$candidate" "$destination" 0644; then
    rm -f "$candidate"
    return 1
  fi
  rm -f "$candidate"
  log_success "Published authoritative Pi permission policy ($snapshot_hash -> $candidate_hash) at $destination${backup:+; backup: $backup}"
}

reconcile_mutable_file() {
  local source=$1 destination=$2 label=$3 file_mode=$4 legacy_suffix="${5:-}"
  local parent rendered backup candidate
  parent=$(dirname "$destination")

  jq empty "$source" >/dev/null
  rendered=$(rendered_baseline_contents "$source")

  if [[ -L "$destination" ]]; then
    if [[ -z "$legacy_suffix" ]] || ! is_recognized_source_link "$destination" "$legacy_suffix"; then
      log_warning "Refusing foreign mutable symlink for $label at $destination"
      return 1
    fi
    if [[ "$MODE" == check ]]; then
      if [[ -e "$destination" && "$PI_AI_RESET_MUTABLE_CONFIG" == 0 ]]; then
        log_info "[dry-run] Would convert $label to a regular file preserving current contents: $destination"
      else
        log_info "[dry-run] Would replace recognized $label link with baseline: $destination"
      fi
      return 0
    fi

    mkdir -p "$parent"
    if [[ -e "$destination" ]]; then
      backup=$(backup_regular_contents "$destination" "$destination")
      if [[ "$PI_AI_RESET_MUTABLE_CONFIG" == 0 ]]; then
        candidate=$(mktemp "${destination}.candidate.XXXXXX")
        cat -- "$destination" >"$candidate"
        rm -- "$destination"
        atomic_publish_file "$candidate" "$destination" "$file_mode"
        rm -f "$candidate"
        log_success "Converted $label to a regular file; preserved legacy contents and backed them up at $backup"
        return 0
      fi
      rm -- "$destination"
      publish_rendered_baseline "$source" "$destination" "$file_mode"
      log_success "Reset $label from baseline; backup: $backup"
      return 0
    fi

    rm -- "$destination"
    publish_rendered_baseline "$source" "$destination" "$file_mode"
    log_success "Replaced dangling managed $label link with baseline at $destination"
    return 0
  fi

  if [[ -e "$destination" && ! -f "$destination" ]]; then
    log_warning "Refusing non-file mutable destination for $label at $destination"
    return 1
  fi

  if [[ -f "$destination" ]]; then
    if cmp -s <(printf '%s\n' "$rendered") "$destination"; then
      log_info "$label already matches its baseline at $destination"
      return 0
    fi
    if [[ "$PI_AI_RESET_MUTABLE_CONFIG" == 0 ]]; then
      log_info "$label preserved at $destination; set PI_AI_RESET_MUTABLE_CONFIG=1 to replace it with the tracked baseline."
      return 0
    fi
    if [[ "$MODE" == check ]]; then
      log_info "[dry-run] Would back up and reset $label at $destination"
      return 0
    fi
    backup=$(backup_regular_contents "$destination" "$destination")
    publish_rendered_baseline "$source" "$destination" "$file_mode"
    log_success "Reset $label from baseline; backup: $backup"
    return 0
  fi

  if [[ "$MODE" == check ]]; then
    log_info "[dry-run] Would install $label baseline at $destination"
    return 0
  fi
  mkdir -p "$parent"
  publish_rendered_baseline "$source" "$destination" "$file_mode"
  log_success "Installed $label baseline at $destination"
}

reset_permission_policy_for_sandbox_retirement() {
  local source=$1 destination=$2 settings=$3 sandbox_source backup rendered
  sandbox_source='git:github.com/carderne/pi-sandbox@53bd1d64d896d4a6bfab3769023201891e76ba72'
  [[ -f "$settings" ]] || return 0
  jq -e 'type == "object"' "$settings" >/dev/null || {
    log_warning "Cannot safely inspect Pi package inventory at $settings"
    return 1
  }
  jq -e 'has("packages")' "$settings" >/dev/null || return 0
  jq -e '
    (.packages | type) == "array"
    and all(.packages[];
      (type == "string" and length > 0)
      or (type == "object" and (.source | type) == "string" and (.source | length) > 0)
    )
  ' "$settings" >/dev/null || {
    log_warning "Cannot safely inspect Pi package inventory at $settings"
    return 1
  }
  jq -e --arg source "$sandbox_source" '
    [.packages[] | if type == "string" then . else .source end] | index($source) != null
  ' "$settings" >/dev/null || return 0

  if [[ -L "$destination" ]]; then
    if ! is_recognized_source_link "$destination" 'ai/pi/config/permission-system.json'; then
      log_warning "Refusing foreign mutable symlink for Pi permission policy at $destination"
      return 1
    fi
  elif [[ -e "$destination" && ! -f "$destination" ]]; then
    log_warning "Refusing non-file mutable destination for Pi permission policy at $destination"
    return 1
  fi

  refuse_active_legacy_yolo "$destination" || return 1
  rendered=$(rendered_baseline_contents "$source")
  if [[ -f "$destination" ]] && cmp -s <(printf '%s\n' "$rendered") "$destination"; then
    return 0
  fi
  if [[ "$MODE" == check ]]; then
    log_info "[dry-run] Would reset Pi permission policy before retiring pi-sandbox at $destination"
    return 0
  fi

  if [[ -f "$destination" ]]; then
    backup=$(backup_regular_contents "$destination" "$destination")
  fi
  publish_rendered_baseline "$source" "$destination" 0644
  log_success "Reset Pi permission policy before retiring pi-sandbox${backup:+; backup: $backup}"
}

remove_retired_sandbox_exclusion() {
  local destination=$1 backup candidate source
  source='git:github.com/carderne/pi-sandbox@53bd1d64d896d4a6bfab3769023201891e76ba72'
  [[ -f "$destination" ]] || return 0
  jq -e --arg source "$source" '
    (.excludedExtensionPackages // []) | index($source) != null
  ' "$destination" >/dev/null || return 0

  if [[ "$MODE" == check ]]; then
    log_info "[dry-run] Would remove the retired pi-sandbox child exclusion from $destination"
    return 0
  fi

  backup=$(backup_regular_contents "$destination" "$destination")
  candidate=$(mktemp "${destination}.candidate.XXXXXX")
  jq --arg source "$source" '
    .excludedExtensionPackages = [
      .excludedExtensionPackages[] | select(. != $source)
    ]
  ' "$destination" >"$candidate"
  atomic_publish_file "$candidate" "$destination" 0600
  rm -f "$candidate"
  log_success "Removed retired pi-sandbox child exclusion; backup: $backup"
}

settings_candidate_contents() {
  local source=$1 destination=$2 use_runtime=$3
  if [[ "$use_runtime" == true ]]; then
    jq -s '.[0] as $runtime | .[1] as $baseline | $runtime + {packages: $baseline.packages, selfUpdateCommand: $baseline.selfUpdateCommand}' \
      "$destination" "$source"
  else
    cat "$source"
  fi
}

reconcile_pi_settings() {
  local source=$1 destination=$2 parent use_runtime=false backup raw
  local kind link_target snapshot_hash identity
  parent=$(dirname "$destination")
  jq -e 'type == "object"' "$source" >/dev/null

  if [[ -L "$destination" ]]; then
    if ! is_recognized_source_link "$destination" 'ai/pi/settings.json'; then
      log_warning "Refusing foreign mutable symlink for Pi settings at $destination"
      return 1
    fi
    if [[ -e "$destination" && "$PI_AI_RESET_MUTABLE_CONFIG" == 0 ]]; then
      jq -e 'type == "object"' "$destination" >/dev/null || {
        log_warning "Existing Pi settings must be a JSON object: $destination"
        return 1
      }
      use_runtime=true
    fi
  elif [[ -e "$destination" ]]; then
    [[ -f "$destination" ]] || {
      log_warning "Refusing non-file Pi settings destination at $destination"
      return 1
    }
    jq -e 'type == "object"' "$destination" >/dev/null || {
      log_warning "Existing Pi settings must be a JSON object: $destination"
      return 1
    }
    [[ "$PI_AI_RESET_MUTABLE_CONFIG" == 0 ]] && use_runtime=true
  fi

  if [[ -f "$destination" && ! -L "$destination" ]] &&
    cmp -s <(settings_candidate_contents "$source" "$destination" "$use_runtime") "$destination"; then
    log_info "Managed Pi settings already match the tracked baseline at $destination"
    return 0
  fi

  if [[ "$MODE" == check ]]; then
    if [[ -L "$destination" ]]; then
      log_info "[dry-run] Would convert Pi settings to a regular file at $destination"
    elif [[ -e "$destination" ]]; then
      log_info "[dry-run] Would reconcile Pi packages and host update policy at $destination"
    else
      log_info "[dry-run] Would install Pi settings baseline at $destination"
    fi
    return 0
  fi

  mkdir -p "$parent"
  pi_migration_snapshot "$destination" 'ai/pi/settings.json' 1 || return 1
  if [[ -e "$destination" && (-L "$destination" || "$PI_AI_RESET_MUTABLE_CONFIG" == 1) ]]; then
    backup=$(backup_regular_contents "$destination" "$destination")
    log_info "Backed up Pi settings to $backup"
  fi

  raw=$(mktemp "${destination}.candidate.XXXXXX")
  settings_candidate_contents "$source" "$destination" "$use_runtime" >"$raw"
  if ! publish_pi_settings "$raw" "$destination" 0644 "$kind" "$link_target" "$snapshot_hash" "$identity"; then
    rm -f "$raw"
    return 1
  fi
  rm -f "$raw"
  log_success "Reconciled Pi packages and host update policy at $destination"
}

reconcile_private_runtime_directory() {
  local destination=$1
  if [[ -L "$destination" || (-e "$destination" && ! -d "$destination") ]]; then
    log_warning "Refusing non-directory or symlinked private Pi runtime directory at $destination"
    return 1
  fi
  if [[ "$MODE" == check ]]; then
    if [[ ! -d "$destination" ]]; then
      log_info "[dry-run] Would create private Pi runtime directory at $destination"
    fi
    return 0
  fi
  mkdir -p "$destination"
  chmod 0700 "$destination"
}

reconcile_extension_directory() {
  local destination=$1
  if [[ -L "$destination" ]]; then
    if ! is_recognized_source_link "$destination" 'ai/pi/extensions'; then
      log_warning "Refusing foreign Pi extension-directory symlink at $destination"
      return 1
    fi
    if [[ "$MODE" == check ]]; then
      log_info "[dry-run] Would convert the managed Pi extension link to a real directory: $destination"
      return 0
    fi
    rm -- "$destination"
    mkdir -p "$destination"
    log_success "Converted the Pi extension link to a real directory at $destination"
    return 0
  fi
  if [[ -e "$destination" && ! -d "$destination" ]]; then
    log_warning "Refusing non-directory Pi extensions destination at $destination"
    return 1
  fi
  if [[ ! -d "$destination" ]]; then
    if [[ "$MODE" == check ]]; then
      log_info "[dry-run] Would create Pi extensions directory at $destination"
    else
      mkdir -p "$destination"
    fi
  fi
}

is_managed_extension_name() {
  local candidate=$1 name
  for name in "${managed_extensions[@]}"; do
    [[ "$candidate" == "$name" ]] && return 0
  done
  return 1
}

is_owned_extension_target() {
  local target=$1 root
  for root in "${MANAGED_SOURCE_ROOTS[@]}"; do
    [[ "$target" == "${root%/}/ai/pi/extensions/"* ]] && return 0
  done
  return 1
}

reconcile_authored_extensions() {
  local destination=$1 entry target basename
  reconcile_extension_directory "$destination"

  if [[ -d "$destination" ]]; then
    while IFS= read -r -d '' entry; do
      target=$(readlink "$entry")
      basename=$(basename "$entry")
      if is_owned_extension_target "$target" && ! is_managed_extension_name "$basename"; then
        if [[ "$MODE" == check ]]; then
          log_info "[dry-run] Would prune retired managed Pi extension link: $entry"
        else
          rm -- "$entry"
          log_info "Pruned retired managed Pi extension link: $entry"
        fi
      fi
    done < <(find "$destination" -mindepth 1 -maxdepth 1 -type l -print0)
  fi

  for entry in "${managed_extensions[@]}"; do
    reconcile_link "$ROOT/ai/pi/extensions/$entry" "$destination/$entry" \
      "Pi extension $entry" backup "$MODE"
  done
}

reconcile_authored_directory() {
  local destination=$1 label=$2
  if [[ -L "$destination" || (-e "$destination" && ! -d "$destination") ]]; then
    log_warning "Refusing non-directory or symlinked $label at $destination"
    return 1
  fi
  if [[ "$MODE" == check ]]; then
    if [[ ! -d "$destination" ]]; then
      log_info "[dry-run] Would create $label at $destination"
    fi
    return 0
  fi
  mkdir -p "$destination"
}

reconcile_authored_links() {
  local destination="$PI_AGENT_DIR/agents" entry
  reconcile_authored_directory "$destination" "Pi agents directory"

  reconcile_link "$ROOT/ai/pi/AGENTS.md" "$PI_AGENT_DIR/AGENTS.md" \
    "Pi global AGENTS.md" backup "$MODE"
  reconcile_link "$ROOT/ai/pi/keybindings.json" "$PI_AGENT_DIR/keybindings.json" \
    "Pi keybindings" backup "$MODE"

  for entry in rush smart inspector deep review; do
    reconcile_link "$ROOT/ai/pi/agents/$entry.md" "$destination/$entry.md" \
      "Pi agent $entry" backup "$MODE"
  done
}

reconcile_ui_drive() {
  grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease 2>/dev/null || return 0
  reconcile_authored_directory "$PI_AGENT_DIR/bin" "Pi launcher directory"
  reconcile_link "$ROOT/libexec/ui-drive" "$PI_AGENT_DIR/bin/ui-drive" \
    "WSL desktop driver" backup "$MODE"
}

managed_pi_launcher_agent() {
  local launcher=$1 resolved target directory marker links=0
  [[ -n "$launcher" && -x "$launcher" ]] || return 1
  resolved=$launcher
  while [[ -L "$resolved" ]]; do
    ((++links <= 40)) || return 1
    target=$(readlink "$resolved") || return 1
    if [[ "$target" == /* ]]; then
      resolved=$target
    else
      resolved="${resolved%/*}/$target"
    fi
  done
  [[ -f "$resolved" && -x "$resolved" && "${resolved##*/}" == pi ]] || return 1
  directory=$(cd -P "$(dirname "$resolved")" && pwd -P) || return 1
  [[ "$directory" == */bin ]] || return 1
  marker="${directory%/bin}/install/managed-install.json"
  [[ -f "$marker" && ! -L "$marker" ]] &&
    jq -e '.kind == "pi-managed-install" and .schemaVersion == 1 and .layout == "releases-v1"' \
      "$marker" >/dev/null 2>&1 || return 1
  printf '%s\n' "${directory%/bin}"
}

managed_pi_launcher_is_ready() {
  managed_pi_launcher_agent "$1" >/dev/null && "$1" --version >/dev/null 2>&1
}

managed_pi_is_ready() {
  local active_pi
  PI_BINARY=""
  if managed_pi_launcher_is_ready "$PI_AGENT_DIR/bin/pi"; then
    PI_BINARY="$PI_AGENT_DIR/bin/pi"
    return 0
  fi
  # Do not bypass an unrecognized launcher at the intended destination.
  [[ ! -e "$PI_AGENT_DIR/bin/pi" && ! -L "$PI_AGENT_DIR/bin/pi" ]] || return 1
  if [[ -e "$HOME/.local/bin/pi" || -L "$HOME/.local/bin/pi" ]] &&
    ! managed_pi_launcher_is_ready "$HOME/.local/bin/pi"; then
    return 1
  fi
  active_pi=$(command -v pi || true)
  if managed_pi_launcher_is_ready "$active_pi"; then
    PI_BINARY="$active_pi"
    return 0
  fi
  return 1
}

require_working_npm() {
  local npm_path local_npm="$HOME/.local/bin/npm"
  npm_path=$(command -v npm) || npm_path=""
  if [[ -n "$npm_path" ]] && "$npm_path" --version >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$npm_path" == "$local_npm" ]] || [[ -z "$npm_path" && -L "$local_npm" ]]; then
    log_warning "npm is not working at $local_npm. If this is the lane-worker wrapper, run 'make lane-worker' from your dotfiles checkout, then retry."
  elif [[ -n "$npm_path" ]]; then
    log_warning "npm is not working at $npm_path. Repair that Node/npm installation before rerunning."
  else
    log_warning "npm is required for managed Pi but was not found on PATH. Install Node with npm before rerunning."
  fi
  return 1
}

install_pi() {
  local legacy_path="$HOME/.local/bin/pi" existing_pi installer_path have install_agent=$PI_AGENT_DIR
  installer_path="${PI_BINARY:+${PI_BINARY%/*}:}$HOME/.local/bin:$PI_AGENT_DIR/bin:$PATH"
  existing_pi=$(PATH="$installer_path" command -v pi || true)
  if [[ -n "$existing_pi" && "$existing_pi" != "$legacy_path" ]] &&
    ! managed_pi_launcher_is_ready "$existing_pi"; then
    log_warning "Refusing to migrate unrelated Pi at $existing_pi; remove or update it explicitly first."
    return 1
  fi
  if ! command_exists curl; then
    log_warning "curl is required to install managed Pi."
    return 1
  fi
  PATH="$installer_path" require_working_npm || return 1
  if [[ -n "$PI_BINARY" ]]; then
    install_agent=$(managed_pi_launcher_agent "$PI_BINARY") || return
  elif [[ "$existing_pi" == "$legacy_path" ]]; then
    have=$(cli_version "$existing_pi") || return
    if cli_version_is_newer "$have" "$PI_PIN"; then
      log_warning "Leaving legacy Pi $have in place; not downgrading to $PI_PIN. Migrate it explicitly before rerunning."
      return 1
    fi
  fi
  local stage installer status=0 selector='"$PI_INSTALLER_API_BASE/latest"'
  stage=$(mktemp -d "${TMPDIR:-/tmp}/pi-managed-installer.XXXXXX") || return 1
  installer="$stage/upstream.sh"
  # Upstream only offers a latest selector. Change just that metadata request,
  # otherwise keep upstream's locked npm ci, validation and migration logic.
  if ! curl -fsSL https://pi.dev/install.sh -o "$installer" ||
    [[ $(grep -Fc "$selector" "$installer") != 1 ]] ||
    ! sed 's|"\$PI_INSTALLER_API_BASE/latest"|"$PI_INSTALLER_API_BASE/'"$PI_PIN"'"|' \
      "$installer" >"$stage/install.sh"; then
    log_warning "Could not prepare Pi's installer for the exact $PI_PIN release."
    rm -rf -- "$stage"
    return 1
  fi
  (
    unset PI_MANAGED_INSTALL_ROOT PI_LEGACY_INSTALL
    export PATH="$installer_path" PI_CODING_AGENT_DIR="$install_agent"
    PI_INSTALLER_API_BASE=https://pi.dev/api/installer/releases sh "$stage/install.sh"
  ) || status=$?
  rm -rf -- "$stage"
  ((status == 0)) || return "$status"
  managed_pi_is_ready || {
    log_warning "Pi's installer did not create a managed launcher at $PI_AGENT_DIR/bin/pi."
    return 1
  }
  have=$(cli_version "$PI_BINARY") || return
  if [[ "$have" != "$PI_PIN" ]]; then
    log_warning "Pi installer left version $have at $PI_BINARY; expected $PI_PIN."
    return 1
  fi
  log_success "Installed managed Pi $PI_PIN at $PI_BINARY."
}

converge_pi() {
  local have prefix=""
  [[ "$MODE" != check ]] || prefix='[dry-run] Would '
  if managed_pi_is_ready; then
    have=$(cli_version "$PI_BINARY") || return
    if [[ "$have" == "$PI_PIN" ]]; then
      log_info "Managed Pi $have is at the pin: $PI_BINARY."
      return 0
    elif cli_version_is_newer "$have" "$PI_PIN"; then
      log_warning "Leaving managed Pi $have in place; not downgrading to $PI_PIN."
      return 0
    fi
    log_info "${prefix}upgrade managed Pi from $have to $PI_PIN at $PI_BINARY."
  else
    if [[ -e "$PI_AGENT_DIR/bin/pi" || -L "$PI_AGENT_DIR/bin/pi" ]]; then
      log_warning "Refusing to replace an unrecognized Pi launcher at $PI_AGENT_DIR/bin/pi."
      return 1
    fi
    log_info "${prefix}install or migrate managed Pi $PI_PIN to $PI_AGENT_DIR/bin/pi."
  fi
  [[ "$MODE" == check ]] || install_pi
}

update_pi_extensions() {
  local cwd status=0
  # Never approve or discover packages from the checkout invoking the installer.
  cwd=$(mktemp -d "${TMPDIR:-/tmp}/pi-package-update.XXXXXX") || return 1
  (cd "$cwd" && PI_CODING_AGENT_DIR="$PI_AGENT_DIR" \
    "$PI_BINARY" update --extensions --no-approve) || status=$?
  rmdir -- "$cwd" || return 1
  if ((status != 0)); then
    log_warning "Native Pi extension update failed; inspect the output and repair packages with pi install <source> before rerunning."
  fi
  return "$status"
}

# Exact-version npm sources in the package baseline, such as the permission
# evaluator tested against the tracked policy and agent precedence rules.
pinned_npm_sources() {
  jq -r '
    .packages[] | if type == "object" then .source else . end
    | select(test("^npm:(@[^/@]+/)?[^/@]+@[0-9]+\\.[0-9]+\\.[0-9]+$"))
  ' "$ROOT/ai/pi/settings.json"
}

permission_package_source() {
  grep -m1 '^npm:@gotgenes/pi-permission-system@' < <(pinned_npm_sources) ||
    printf 'npm:@gotgenes/pi-permission-system\n'
}

# `pi update` skips exact-version npm sources, so a copy that is missing or was
# installed before the pin stays as it is. Install each pin that differs.
install_pinned_npm_packages() {
  local source spec name want have cwd status
  while IFS= read -r source; do
    spec=${source#npm:}
    name=${spec%@*}
    want=${spec##*@}
    have=$(jq -r '.version // empty' "$PI_AGENT_DIR/npm/node_modules/$name/package.json" 2>/dev/null || true)
    [[ "$have" != "$want" ]] || continue
    log_info "Installing pinned $source (installed: ${have:-none})"
    cwd=$(mktemp -d "${TMPDIR:-/tmp}/pi-package-install.XXXXXX") || return 1
    status=0
    (cd "$cwd" && PI_CODING_AGENT_DIR="$PI_AGENT_DIR" "$PI_BINARY" install "$source") || status=$?
    rmdir -- "$cwd" || return 1
    if ((status != 0)); then
      log_warning "Installing pinned $source failed; inspect the output and rerun."
      return "$status"
    fi
  done < <(pinned_npm_sources)
}

preflight_destinations() {
  # Dynamic scope makes existing reconcilers inspect their destinations without writes.
  local MODE=check
  [[ "$PI_AGENT_DIR" == /* && "$WEB_CONFIG_PATH" == /* && "$AMP_SETTINGS_PATH" == /* ]] || {
    log_warning "Pi configuration roots must be absolute."
    return 1
  }
  node "$ROOT/libexec/pi-managed-paths.mjs" "$PI_AGENT_DIR" \
    "$(dirname "$WEB_CONFIG_PATH")" "$(dirname "$AMP_SETTINGS_PATH")"
  reconcile_authored_extensions "$PI_AGENT_DIR/extensions"
  reconcile_ui_drive
  reconcile_authored_directory "$PI_AGENT_DIR/agents" "Pi agents directory"
  reconcile_private_runtime_directory "$PI_AGENT_DIR/extensions/pi-permission-system"
  reconcile_pi_settings "$ROOT/ai/pi/settings.json" "$PI_AGENT_DIR/settings.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/modes.json" "$PI_AGENT_DIR/modes.json" "Pi modes" 0644 'ai/pi/modes.json'
  retire_astra_override "$PI_AGENT_DIR/models.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/subagents.json" "$PI_AGENT_DIR/subagents.json" "Pi subagent settings" 0600
  remove_retired_subagent_grace_turns "$PI_AGENT_DIR/subagents.json"
  reconcile_child_exclusions "$PI_AGENT_DIR/subagents.json" "$ROOT/ai/pi/config/subagents.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/file-context.json" "$PI_AGENT_DIR/pi-file-context.json" "Pi file context" 0644 'ai/pi/config/file-context.json'
  refresh_pi_preferences "$PI_AGENT_DIR/settings.json" "$PI_AGENT_DIR/modes.json" "$ROOT/ai/pi/settings.json" "$ROOT/ai/pi/config/modes.json"
  refresh_pi_file_context "$PI_AGENT_DIR/pi-file-context.json" "$ROOT/ai/pi/config/file-context.json"
  apply_pi_efficiency_preferences "$PI_AGENT_DIR/settings.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/web-search.json" "$WEB_CONFIG_PATH" "Pi web access settings" 0600
  # Preserve the approved legacy sandbox reset, not a general YOLO bypass.
  if [[ -f "$PI_AGENT_DIR/settings.json" ]] &&
    jq -e 'any(.packages[]?; (if type == "object" then .source else . end) == "git:github.com/carderne/pi-sandbox@53bd1d64d896d4a6bfab3769023201891e76ba72")' "$PI_AGENT_DIR/settings.json" >/dev/null; then
    reset_permission_policy_for_sandbox_retirement \
      "$ROOT/ai/pi/config/permission-system.json" \
      "$PI_AGENT_DIR/extensions/pi-permission-system/config.json" \
      "$PI_AGENT_DIR/settings.json"
    return
  fi
  reconcile_permission_policy "$ROOT/ai/pi/config/permission-system.json" \
    "$PI_AGENT_DIR/extensions/pi-permission-system/config.json" \
    "$PI_AGENT_DIR/npm/node_modules/@gotgenes/pi-permission-system"
}

validate_selected_runtime() {
  # Preflight may have cached a mise interpreter removed during tool convergence.
  # Clear Bash's command cache before probing the current PATH or the system fallback.
  hash -r
  require_permission_validation_dependencies
  if ! bash "$ROOT/libexec/validate-pi-security-runtime" \
    --package-root "$PI_AGENT_DIR/npm/node_modules/@gotgenes/pi-permission-system" \
    --pi-package-root "$PI_HOST_ROOT" --python "$PERMISSION_PYTHON"; then
    log_warning "Installed Pi permission runtime is incompatible or incomplete; repair with pi install $(permission_package_source) and rerun before starting Pi."
    return 1
  fi
}

main() {
  if [[ $# == 1 && "$1" == --check ]]; then
    MODE=check
  elif [[ $# != 0 ]]; then
    usage >&2
    return 2
  fi
  resolve_pi_paths
  prepend_managed_tool_path
  [[ "$MODE" == check ]] || require_working_npm
  check_pi_tool
  validate_permission_before_publish_test_hook
  require_permission_validation_dependencies
  assert_safe_pi_source
  preflight_destinations
  converge_pi
  if [[ "$MODE" == apply ]]; then
    # Protect the directory holding auth.json before updating packages.
    node "$ROOT/libexec/pi-managed-paths.mjs" --ensure-private-dir "$PI_AGENT_DIR"
  fi

  if [[ "$MODE" == check ]]; then
    log_info "[dry-run] Would remove positively identified Vekil, Claude, and Codex integration remnants"
  else
    cleanup_legacy_ai
  fi
  migrate_pi_security_stack "$MODE" "$PI_AGENT_DIR" "$AMP_SETTINGS_PATH" "${MANAGED_SOURCE_ROOTS[@]}"

  # Legacy sandbox retirement resets before its declaration is removed. Normal
  # policy and authored resource publication wait for installed compatibility.
  reconcile_extension_directory "$PI_AGENT_DIR/extensions"
  reconcile_private_runtime_directory "$PI_AGENT_DIR/extensions/pi-permission-system"
  reset_permission_policy_for_sandbox_retirement \
    "$ROOT/ai/pi/config/permission-system.json" \
    "$PI_AGENT_DIR/extensions/pi-permission-system/config.json" \
    "$PI_AGENT_DIR/settings.json"
  reconcile_pi_settings "$ROOT/ai/pi/settings.json" "$PI_AGENT_DIR/settings.json"
  # Native update only reconciles declared packages; it leaves orphaned Git caches.
  cleanup_retired_pi_file_editor
  if [[ "$MODE" == apply ]]; then
    update_pi_extensions
    install_pinned_npm_packages
    resolve_pi_runtime "$PI_BINARY"
    PI_HOST_ROOT=$PI_RUNTIME_PACKAGE_ROOT
    validate_selected_runtime
  fi
  reconcile_authored_extensions "$PI_AGENT_DIR/extensions"
  reconcile_ui_drive
  reconcile_permission_policy \
    "$ROOT/ai/pi/config/permission-system.json" \
    "$PI_AGENT_DIR/extensions/pi-permission-system/config.json" \
    "$PI_AGENT_DIR/npm/node_modules/@gotgenes/pi-permission-system"

  reconcile_authored_links
  reconcile_mutable_file "$ROOT/ai/pi/config/modes.json" "$PI_AGENT_DIR/modes.json" \
    "Pi modes" 0644 'ai/pi/modes.json'
  retire_astra_override "$PI_AGENT_DIR/models.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/subagents.json" "$PI_AGENT_DIR/subagents.json" \
    "Pi subagent settings" 0600
  remove_retired_sandbox_exclusion "$PI_AGENT_DIR/subagents.json"
  remove_retired_subagent_grace_turns "$PI_AGENT_DIR/subagents.json"
  reconcile_child_exclusions "$PI_AGENT_DIR/subagents.json" "$ROOT/ai/pi/config/subagents.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/file-context.json" "$PI_AGENT_DIR/pi-file-context.json" \
    "Pi file context" 0644 'ai/pi/config/file-context.json'
  refresh_pi_preferences "$PI_AGENT_DIR/settings.json" "$PI_AGENT_DIR/modes.json" \
    "$ROOT/ai/pi/settings.json" "$ROOT/ai/pi/config/modes.json"
  refresh_pi_file_context "$PI_AGENT_DIR/pi-file-context.json" "$ROOT/ai/pi/config/file-context.json"
  apply_pi_efficiency_preferences "$PI_AGENT_DIR/settings.json"
  reconcile_mutable_file "$ROOT/ai/pi/config/web-search.json" "$WEB_CONFIG_PATH" \
    "Pi web access settings" 0600
  if [[ "$MODE" == check ]]; then
    log_info "[dry-run] Would reconcile Pi packages with pi update --extensions --no-approve and validate the installed runtime"
    return 0
  fi

  log_success "Pi configuration and packages are ready. Run /login and choose GitHub Copilot if this machine is not authenticated."
}

main "$@"
