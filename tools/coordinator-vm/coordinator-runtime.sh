#!/usr/bin/env bash
# Move one coordinator's Claude conversation between Herdr and Rex without
# allowing both runtimes to own it. Without --yes this prints the plan only.

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  coordinator-runtime.sh move --project NAME --cwd PATH --herdr-workspace ID \
    --claude-session UUID [--yes]
  coordinator-runtime.sh rollback --project NAME [--yes]
EOF
  exit 2
}

die() {
  printf 'coordinator-runtime.sh: %s\n' "$*" >&2
  exit 1
}

command=${1:-}
[[ -n "$command" ]] || usage
shift
project=
cwd=
herdr_workspace=
claude_session=
herdr_pid=
herdr_pid_start=
rex_pid=
rex_pid_start=
rex_block=
rex_window=
rex_create_requested=false
yes=false
while (($#)); do
  case "$1" in
    --project | --cwd | --herdr-workspace | --claude-session)
      (($# >= 2)) || usage
      option=$1
      value=$2
      shift 2
      case "$option" in
        --project) project=$value ;;
        --cwd) cwd=$value ;;
        --herdr-workspace) herdr_workspace=$value ;;
        --claude-session) claude_session=$value ;;
      esac
      ;;
    --yes)
      yes=true
      shift
      ;;
    -h | --help) usage ;;
    *) usage ;;
  esac
done

[[ "$project" =~ ^[a-z0-9][a-z0-9._-]*$ ]] ||
  die '--project must be a lowercase single-word name containing only a-z, 0-9, dot, underscore and dash'
[[ "$project" != coordinators || "$command" == rollback ]] ||
  die 'coordinators is the reserved Rex session label'
state_root="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/coordinator-runtime"
state_file="$state_root/$project.json"

acquire_project_lock() {
  mkdir -p "$state_root"
  chmod 0700 "$state_root"
  exec 9>"$state_root/$project.lock"
  chmod 0600 "$state_root/$project.lock"
  flock -n 9 || die 'another coordinator-runtime command owns this project'
}

acquire_coordinator_lock() {
  exec 7>"$state_root/.shared-rex-session.lock"
  chmod 0600 "$state_root/.shared-rex-session.lock"
  flock -n 7 || die 'another coordinator-runtime command owns the shared Rex session'
}

acquire_session_lock() {
  exec 8>"$state_root/session-$claude_session.lock"
  chmod 0600 "$state_root/session-$claude_session.lock"
  flock -n 8 || die 'another coordinator-runtime command owns this Claude session'
}

valid_session_id() {
  [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

resume_processes() {
  local pattern pid_count
  pattern="claude.*--resume[ =]$claude_session"
  pid_count=$(pgrep -f -- "$pattern" 2>/dev/null | awk 'NF { n++ } END { print n + 0 }')
  printf '%s\n' "$pid_count"
}

wait_for_processes() {
  local expected=$1 count attempt
  for ((attempt = 0; attempt < 10; attempt += 1)); do
    count=$(resume_processes)
    [[ "$count" == "$expected" ]] && return 0
    sleep 1
  done
  return 1
}

pid_start_time() {
  local pid=$1
  [[ -r "/proc/$pid/stat" ]] || return 1
  sed 's/^[^)]*) //' "/proc/$pid/stat" | awk '{print $20}'
}

pid_matches() {
  local pid=$1 start=$2 current
  kill -0 "$pid" 2>/dev/null || return 1
  current=$(pid_start_time "$pid") || return 1
  [[ "$current" == "$start" ]]
}

wait_for_pid_exit() {
  local pid=$1 start=$2 attempt
  for ((attempt = 0; attempt < 10; attempt += 1)); do
    pid_matches "$pid" "$start" || return 0
    sleep 1
  done
  return 1
}

herdr_process_present() {
  local pane=$1 process_info process_pids pid
  process_info=$(herdr pane process-info --pane "$pane" 2>/dev/null) || return 1
  process_pids=$(jq -ce '
    [.result.process_info.foreground_processes[]?
      | select((.name == "claude") or ((.cmdline // "") | contains("claude")))
      | .pid]
  ' <<<"$process_info") || return 1
  process_count=$(jq -r 'length' <<<"$process_pids")
  ((process_count <= 1)) || die 'multiple Claude processes are foreground in the Herdr pane'
  [[ "$process_count" == 1 ]] || return 1
  pid=$(jq -r '.[0]' <<<"$process_pids")
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  herdr_pid_start=$(pid_start_time "$pid") || return 1
  herdr_pid=$pid
}

wait_for_herdr_process() {
  local pane=$1 attempt process_info process_pids pid
  for ((attempt = 0; attempt < 10; attempt += 1)); do
    if process_info=$(herdr pane process-info --pane "$pane" 2>/dev/null); then
      process_pids=$(jq -ce '
        [.result.process_info.foreground_processes[]?
          | select((.name == "claude") or ((.cmdline // "") | contains("claude")))
          | .pid]
      ' <<<"$process_info") || process_pids='[]'
      if [[ "$(jq -r 'length' <<<"$process_pids")" == 1 ]]; then
        pid=$(jq -r '.[0]' <<<"$process_pids")
        if [[ "$pid" =~ ^[0-9]+$ ]] && herdr_pid_start=$(pid_start_time "$pid"); then
          herdr_pid=$pid
          return 0
        fi
      elif [[ "$(jq -r 'length' <<<"$process_pids")" -gt 1 ]]; then
        die 'multiple Claude processes are foreground in the Herdr pane'
      fi
    fi
    sleep 1
  done
  return 1
}

wait_for_rex_process() {
  local session=$1 block=$2 attempt args process_info process_cwd
  args=$(jq -cn --arg block_id "$block" '{block_id: $block_id}')
  for ((attempt = 0; attempt < 10; attempt += 1)); do
    if process_info=$(rex api call -s "$session" com.superlogical.terminal.process "$args" 9>&- 8>&- 7>&- 2>/dev/null); then
      rex_pid=$(jq -r '.foreground.pid // .child.pid // empty' <<<"$process_info")
      process_cwd=$(jq -r '.foreground.cwd // .child.cwd // empty' <<<"$process_info")
      process_is_claude=$(jq -er '(.foreground // .child) as $p |
        (($p.name // "") == "claude") or
        (($p.argv0 // "" | split("/")[-1]) == "claude") or
        (($p.script // "" | split("/")[-1]) == "claude") or
        (($p.path // "" | split("/")[-1]) == "claude")
      ' <<<"$process_info") || process_is_claude=false
      if [[ "$process_is_claude" == true && "$rex_pid" =~ ^[0-9]+$ && -n "$process_cwd" && -d "$process_cwd" ]]; then
        process_cwd=$(cd "$process_cwd" && pwd -P)
        if [[ "$process_cwd" == "$cwd" ]] && rex_pid_start=$(pid_start_time "$rex_pid"); then
          [[ "$rex_pid_start" =~ ^[0-9]+$ ]] && return 0
        fi
      fi
    fi
    sleep 1
  done
  return 1
}

herdr_workspaces() {
  local data
  data=$(herdr workspace list) || return 1
  jq -e 'if ((.result.workspaces | type) == "array") then .result.workspaces else error("missing workspace array") end' <<<"$data"
}

herdr_workspace_present() {
  local id=$1 workspaces
  workspaces=$(herdr_workspaces) || return 1
  jq -er --arg id "$id" 'any(.[]; .workspace_id == $id) | tostring' <<<"$workspaces"
}

herdr_session_present() {
  local id=$1 data
  data=$(herdr agent list) || return 1
  jq -er --arg workspace "$id" --arg session "$claude_session" '
    if ((.result.agents | type) == "array") then
      ([.result.agents[]
        | select(.workspace_id == $workspace and .agent == "claude")
        | select([.. | scalars] | index($session) != null)] | length == 1) | tostring
    else error("missing agent array") end
  ' <<<"$data"
}

rex_sessions() {
  local data
  data=$(rex session ls --json) || return 1
  jq -e 'if ((type == "object") and ((.sessions | type) == "array") and
    all(.sessions[]; (type == "object") and (((.session_id // .id) | type) == "string") and
      ((.label == null) or ((.label | type) == "string"))))
    then .sessions else error("invalid Rex sessions array") end' <<<"$data"
}

rex_windows() {
  local session=$1 data
  data=$(rex window ls -s "$session" --json) || return 1
  jq -e 'if ((type == "object") and ((.windows | type) == "array") and
    all(.windows[]; (type == "object") and (((.window_id // .id) | type) == "string") and
      ((.label == null) or ((.label | type) == "string"))))
    then .windows else error("invalid Rex windows array") end' <<<"$data"
}

refuse_other_pending_rex_create() {
  local record pending
  [[ -d "$state_root" ]] || return 0
  for record in "$state_root"/*.json; do
    [[ -e "$record" ]] || continue
    [[ "$record" != "$state_file" ]] || continue
    jq -e 'type == "object"' "$record" >/dev/null ||
      die "could not verify recovery record $record before a shared Rex create"
    pending=$(jq -r '
      select(.runtime == "rex-window-moving" and .rex_create_requested == true and
        ((.rex_session // "") == "")) | .project // empty
    ' "$record")
    [[ -z "$pending" ]] ||
      die "another project has a pending Rex create for $pending; roll it back before moving this project"
  done
}

require_no_active_project_session() {
  local sessions=$1 unchanged_message=$2 windows
  mapfile -t project_sessions < <(jq -r --arg label "$project" '
    .[] | select((.label // "") == $label) | (.session_id // .id // empty)
  ' <<<"$sessions")
  ((${#project_sessions[@]} <= 1)) ||
    die "Rex has more than one legacy session for this project; $unchanged_message"
  if ((${#project_sessions[@]} == 1)); then
    windows=$(rex_windows "${project_sessions[0]}") ||
      die "could not inspect the legacy project session; $unchanged_message"
    [[ "$(jq -r 'length' <<<"$windows")" == 0 ]] ||
      die "Rex already has an active session with this project label; $unchanged_message"
  fi
}

adopt_recorded_window_elsewhere() {
  local sessions=$1 session windows matches count=0 found_session found_window
  while IFS= read -r session; do
    [[ -n "$session" && "$session" != "$rex_session" ]] || continue
    windows=$(rex_windows "$session") || die 'could not search another Rex session for the recorded window'
    if [[ -n "$rex_window" ]]; then
      matches=$(jq -ce --arg id "$rex_window" \
        '[.[] | select((.window_id // .id // "") == $id)]' <<<"$windows")
    elif [[ -n "$rex_block" ]]; then
      matches=$(jq -ce --arg block "$rex_block" '
        [.[] as $window
          | select([$window | .. | objects | (.block_id? // empty)] | any(. == $block))
          | $window]
      ' <<<"$windows")
    else
      matches='[]'
    fi
    if [[ "$(jq -r 'length' <<<"$matches")" -gt 1 ]]; then
      die 'recorded Rex terminal appears in more than one window; refusing rollback'
    fi
    if [[ "$(jq -r 'length' <<<"$matches")" == 1 ]]; then
      ((count += 1))
      found_session=$session
      found_window=$(jq -ce '.[0]' <<<"$matches")
    fi
  done < <(jq -r '.[] | (.session_id // .id // empty)' <<<"$sessions")
  ((count <= 1)) || die 'recorded Rex terminal appears in more than one session; refusing rollback'
  if ((count == 1)); then
    rex_session=$found_session
    matching_window=$found_window
    rex_window=$(jq -r '.window_id // .id // empty' <<<"$matching_window")
  fi
}

refuse_replacement_project_window() {
  local sessions=$1 session windows matches
  mapfile -t coordinator_sessions < <(jq -r --arg label coordinators '
    .[] | select((.label // "") == $label) | (.session_id // .id // empty)
  ' <<<"$sessions")
  for session in "${coordinator_sessions[@]}"; do
    windows=$(rex_windows "$session") || die 'could not inspect coordinators for a replacement project window'
    matches=$(jq -r --arg label "$project" \
      '[.[] | select((.label // "") == $label)] | length' <<<"$windows")
    ((matches == 0)) ||
      die 'a project-labelled Rex window exists but does not match the recovery record; refusing rollback'
  done
  mapfile -t legacy_sessions < <(jq -r --arg label "$project" '
    .[] | select((.label // "") == $label) | (.session_id // .id // empty)
  ' <<<"$sessions")
  for session in "${legacy_sessions[@]}"; do
    windows=$(rex_windows "$session") || die 'could not inspect a legacy session for a replacement project window'
    if [[ "$project" == coordinators ]] && [[ " ${coordinator_sessions[*]} " == *" $session "* ]]; then
      legacy_window_count=$(jq -r \
        'map(select((.label // "") == "coordinator · claude")) | length' <<<"$windows")
    else
      legacy_window_count=$(jq -r 'length' <<<"$windows")
    fi
    ((legacy_window_count == 0)) ||
      die 'a replacement legacy Rex project window exists; refusing rollback'
  done
}

write_state() {
  local runtime=$1 rex_session=$2 current_herdr=$3 pane=$4 temporary
  mkdir -p "$state_root"
  chmod 0700 "$state_root"
  temporary=$(mktemp "$state_root/.${project}.XXXXXX")
  jq -n \
    --arg project "$project" --arg cwd "$cwd" --arg claude_session "$claude_session" \
    --arg runtime "$runtime" --arg rex_session "$rex_session" \
    --arg herdr_workspace "$current_herdr" --arg pane_id "$pane" \
    --arg herdr_pid "$herdr_pid" --arg herdr_pid_start "$herdr_pid_start" \
    --arg rex_pid "$rex_pid" --arg rex_pid_start "$rex_pid_start" \
    --arg rex_block "$rex_block" --arg rex_window "$rex_window" \
    --argjson rex_create_requested "$rex_create_requested" '{
      project: $project,
      cwd: $cwd,
      claude_session: $claude_session,
      runtime: $runtime,
      rex_session: $rex_session,
      herdr_workspace: $herdr_workspace,
      pane_id: $pane_id,
      herdr_pid: $herdr_pid,
      herdr_pid_start: $herdr_pid_start,
      rex_pid: $rex_pid,
      rex_pid_start: $rex_pid_start,
      rex_block: $rex_block,
      rex_window: $rex_window,
      rex_create_requested: $rex_create_requested
    }' >"$temporary"
  chmod 0600 "$temporary"
  mv -f -- "$temporary" "$state_file"
}

case "$command" in
  move)
    [[ -d "$cwd" ]] || die "project directory does not exist: $cwd"
    cwd=$(cd "$cwd" && pwd -P)
    [[ -n "$herdr_workspace" ]] || die '--herdr-workspace is required for move'
    valid_session_id "$claude_session" || die '--claude-session must be a UUID'
    agents=$(herdr agent list) || die 'could not read Herdr agents'
    matches=$(jq -ce --arg workspace "$herdr_workspace" --arg session "$claude_session" '
      [.result.agents[]?
        | select(.workspace_id == $workspace and .agent == "claude")
        | select([.. | scalars] | index($session) != null)]
    ' <<<"$agents") || die 'could not verify the selected Herdr Claude session'
    [[ "$(jq -r 'length' <<<"$matches")" == 1 ]] ||
      die 'Claude session id is unknown in the selected Herdr workspace'
    herdr_cwd=$(jq -r '.[0].cwd // .[0].foreground_cwd // empty' <<<"$matches")
    [[ -n "$herdr_cwd" && -d "$herdr_cwd" ]] || die "could not read Herdr's coordinator folder"
    herdr_cwd=$(cd "$herdr_cwd" && pwd -P)
    [[ "$cwd" == "$herdr_cwd" ]] || die "--cwd does not match Herdr's coordinator folder"
    herdr_pane=$(jq -r '.[0].pane_id // empty' <<<"$matches")
    [[ -n "$herdr_pane" ]] || die 'could not identify the Herdr coordinator pane'
    process_info=$(herdr pane process-info --pane "$herdr_pane") || die 'could not inspect the Herdr coordinator process'
    herdr_pids=$(jq -ce '
      [.result.process_info.foreground_processes[]?
        | select((.name == "claude") or ((.cmdline // "") | contains("claude")))
        | .pid]
    ' <<<"$process_info") || die 'could not parse the Herdr coordinator process'
    [[ "$(jq -r 'length' <<<"$herdr_pids")" == 1 ]] || die 'could not identify one live Herdr Claude process'
    herdr_pid=$(jq -r '.[0]' <<<"$herdr_pids")
    [[ "$herdr_pid" =~ ^[0-9]+$ ]] || die 'Herdr returned an invalid Claude process id'
    herdr_pid_start=$(pid_start_time "$herdr_pid") || die 'the Herdr Claude process exited before its identity was recorded'
    [[ "$herdr_pid_start" =~ ^[0-9]+$ ]] || die 'Herdr returned an invalid Claude process start time'
    present=$(herdr_workspace_present "$herdr_workspace") || die 'could not verify the Herdr workspace'
    [[ "$present" == true ]] || die 'selected Herdr workspace is not present'
    mapfile -t resumed_pids < <(pgrep -f -- "claude.*--resume[ =]$claude_session" 2>/dev/null || true)
    for pid in "${resumed_pids[@]}"; do
      [[ "$pid" == "$herdr_pid" ]] ||
        die 'two copies of this Claude session would run; Herdr remains untouched'
    done
    if [[ -f "$state_file" ]]; then
      existing_record=$(jq -ce . "$state_file") || die 'existing move record is not valid JSON'
      existing_runtime=$(jq -r '.runtime // empty' <<<"$existing_record")
      [[ "$existing_runtime" == herdr ]] ||
        die 'a previous move is still active; run rollback before moving this project again'
    fi
    refuse_other_pending_rex_create
    sessions=$(rex_sessions) || die 'Rex server or session state could not be verified; check rex.service before moving this coordinator'
    require_no_active_project_session "$sessions" 'Herdr remains untouched'
    mapfile -t coordinator_sessions < <(jq -r --arg label coordinators '
      .[] | select((.label // "") == $label) | (.session_id // .id // empty)
    ' <<<"$sessions")
    ((${#coordinator_sessions[@]} <= 1)) || die 'Rex has more than one coordinators session'
    if ((${#coordinator_sessions[@]} == 0)); then
      planned_rex_session=
      rex_command=(rex session new coordinators --cwd "$cwd" --window "$project" --json -- claude --resume "$claude_session")
    else
      planned_rex_session=${coordinator_sessions[0]}
      windows=$(rex_windows "${coordinator_sessions[0]}") ||
        die 'could not inspect the coordinators Rex session'
      [[ "$(jq -r 'any(.[]; (.label // "") == "coordinator · claude") | tostring' <<<"$windows")" == false ]] ||
        die 'the coordinators session still belongs to a legacy project named coordinators; roll it back first'
      existing_window=$(jq -er --arg label "$project" \
        'any(.[]; (.label // "") == $label) | tostring' <<<"$windows")
      [[ "$existing_window" == false ]] || die 'Rex already has a coordinator window for this project'
      rex_command=(rex window new -s "${coordinator_sessions[0]}" "$project" --cwd "$cwd" --json -- claude --resume "$claude_session")
    fi
    if [[ "$yes" != true ]]; then
      printf 'DRY RUN: record %s for %s\n' "$claude_session" "$project"
      printf 'DRY RUN: herdr workspace close %s\n' "$herdr_workspace"
      printf 'DRY RUN: verify the Herdr restore record is absent\n'
      printf 'DRY RUN: '
      printf '%q ' "${rex_command[@]}"
      printf '\nDRY RUN: window label: %s\n' "$project"
      printf 'DRY RUN: verify exactly one resumed Claude process and record the Rex window\n'
      exit 0
    fi
    acquire_project_lock
    acquire_coordinator_lock
    acquire_session_lock
    sessions=$(rex_sessions) || die 'Rex became unreachable while acquiring the move locks'
    require_no_active_project_session "$sessions" 'nothing was closed'
    mapfile -t coordinator_sessions < <(jq -r --arg label coordinators '
      .[] | select((.label // "") == $label) | (.session_id // .id // empty)
    ' <<<"$sessions")
    ((${#coordinator_sessions[@]} <= 1)) || die 'Rex has more than one coordinators session; nothing was closed'
    if ((${#coordinator_sessions[@]} == 0)); then
      planned_rex_session=
      rex_command=(rex session new coordinators --cwd "$cwd" --window "$project" --json -- claude --resume "$claude_session")
    else
      planned_rex_session=${coordinator_sessions[0]}
      windows=$(rex_windows "${coordinator_sessions[0]}") ||
        die 'could not inspect the coordinators Rex session; nothing was closed'
      [[ "$(jq -r 'any(.[]; (.label // "") == "coordinator · claude") | tostring' <<<"$windows")" == false ]] ||
        die 'the coordinators session still belongs to a legacy project named coordinators; nothing was closed'
      existing_window=$(jq -er --arg label "$project" \
        'any(.[]; (.label // "") == $label) | tostring' <<<"$windows")
      [[ "$existing_window" == false ]] || die 'Rex already has a coordinator window for this project; nothing was closed'
      rex_command=(rex window new -s "${coordinator_sessions[0]}" "$project" --cwd "$cwd" --json -- claude --resume "$claude_session")
    fi
    if [[ -f "$state_file" ]]; then
      existing_record=$(jq -ce . "$state_file") || die 'existing move record is not valid JSON'
      existing_runtime=$(jq -r '.runtime // empty' <<<"$existing_record")
      [[ "$existing_runtime" == herdr ]] ||
        die 'a previous move is still active; run rollback before moving this project again'
    fi
    refuse_other_pending_rex_create
    mapfile -t resumed_pids < <(pgrep -f -- "claude.*--resume[ =]$claude_session" 2>/dev/null || true)
    for pid in "${resumed_pids[@]}"; do
      [[ "$pid" == "$herdr_pid" ]] || die 'a resumed copy appeared while acquiring the move locks; Herdr remains untouched'
    done
    # Persist recovery state before the first irreversible step. A failed Rex
    # command or lost response leaves enough information for rollback.
    write_state rex-window-moving '' "$herdr_workspace" "$herdr_pane"
    herdr workspace close "$herdr_workspace" 9>&- 8>&- 7>&-
    present=$(herdr_workspace_present "$herdr_workspace") ||
      die 'could not verify Herdr restore state after close; run rollback before retrying'
    [[ "$present" == false ]] ||
      die 'Herdr restore record is still present; Rex was not started; run rollback to resume Herdr'
    wait_for_pid_exit "$herdr_pid" "$herdr_pid_start" ||
      die 'the Herdr Claude process is still alive; Rex was not started; wait for it to exit, then retry rollback'
    copies=$(resume_processes)
    ((copies == 0)) ||
      die 'Herdr closed but a resumed Claude process still runs; Rex was not started; run rollback'
    rex_create_requested=true
    write_state rex-window-moving "$planned_rex_session" '' "$herdr_pane"
    if ! rex_json=$("${rex_command[@]}" 9>&- 8>&- 7>&-); then
      die 'Rex did not finish creating the session; recovery state is saved; run rollback before retrying'
    fi
    reported_rex_session=$(jq -r '.session_id // .id // empty' <<<"$rex_json")
    rex_session=${reported_rex_session:-$planned_rex_session}
    rex_window=$(jq -r '.window_id // .initial_windows[0].window_id // empty' <<<"$rex_json")
    rex_block=$(jq -r '.block_id // .block_ids[0] // .initial_windows[0].block_ids[0] // empty' <<<"$rex_json")
    created_window_confirmed=false
    if [[ -n "$rex_session" && -z "$rex_window" && -n "$rex_block" ]]; then
      write_state rex-window-moving "$rex_session" '' ''
    fi
    if [[ -n "$rex_session" && -z "$rex_window" ]]; then
      created_windows=$(rex_windows "$rex_session") ||
        die 'Rex omitted the window id and the new session cannot be inspected; run rollback'
      if [[ -n "$rex_block" ]]; then
        created_matches=$(jq -ce --arg block "$rex_block" '
          [.[] as $window
            | select([$window | .. | objects | (.block_id? // empty)] | any(. == $block))
            | $window]
        ' <<<"$created_windows")
      else
        created_matches=$(jq -ce --arg label "$project" \
          '[.[] | select((.label // "") == $label)]' <<<"$created_windows")
      fi
      if [[ "$(jq -r 'length' <<<"$created_matches")" == 1 ]]; then
        rex_window=$(jq -r '.[0].window_id // .[0].id // empty' <<<"$created_matches")
        created_window_confirmed=true
      fi
    fi
    if [[ -n "$rex_session" && -n "$rex_window" && -z "$rex_block" ]]; then
      created_windows=$(rex_windows "$rex_session") ||
        die 'Rex omitted the terminal id and the new window cannot be inspected; run rollback'
      created_window=$(jq -ce --arg id "$rex_window" \
        '[.[] | select((.window_id // .id // "") == $id)] | .[0] // empty' <<<"$created_windows") ||
        created_window=
      if [[ -n "$created_window" ]]; then
        created_window_confirmed=true
        created_blocks=$(jq -ce '[.. | objects | (.block_id? // empty) | select(type == "string")] | unique' \
          <<<"$created_window")
        if [[ "$(jq -r 'length' <<<"$created_blocks")" == 1 ]]; then
          rex_block=$(jq -r '.[0]' <<<"$created_blocks")
        fi
      fi
    fi
    if [[ -z "$rex_session" || -z "$rex_window" || -z "$rex_block" ]]; then
      if [[ "$created_window_confirmed" == true && -n "$rex_session" && -n "$rex_window" ]]; then
        write_state rex-window-moving "$rex_session" '' ''
      fi
      die 'Rex did not return a session, window and terminal id; recovery state is saved; run rollback before retrying'
    fi
    reported_rex_window=$rex_window
    rex_window=
    write_state rex-window-moving "$rex_session" '' ''
    rex_window=$reported_rex_window
    created_windows=$(rex_windows "$rex_session") ||
      die 'could not verify the reported Rex window and terminal; recovery state is saved; run rollback'
    reported_window=$(jq -ce --arg id "$rex_window" \
      '[.[] | select((.window_id // .id // "") == $id)]' <<<"$created_windows")
    identity_valid=false
    if [[ "$(jq -r 'length' <<<"$reported_window")" == 1 ]] &&
      [[ "$(jq -r --arg id "$rex_block" '
        [.. | objects | (.block_id? // empty) | select(type == "string")]
        | any(. == $id) | tostring
      ' <<<"$reported_window")" == true ]]; then
      identity_valid=true
    elif [[ -n "$planned_rex_session" && -n "$reported_rex_session" &&
      "$reported_rex_session" != "$planned_rex_session" ]]; then
      alternate_windows=$(rex_windows "$planned_rex_session") ||
        die 'could not verify the planned Rex session after a mismatched reply; recovery state is saved; run rollback'
      alternate_window=$(jq -ce --arg id "$rex_window" \
        '[.[] | select((.window_id // .id // "") == $id)]' <<<"$alternate_windows")
      if [[ "$(jq -r 'length' <<<"$alternate_window")" == 1 ]] &&
        [[ "$(jq -r --arg id "$rex_block" '
          [.. | objects | (.block_id? // empty) | select(type == "string")]
          | any(. == $id) | tostring
        ' <<<"$alternate_window")" == true ]]; then
        rex_session=$planned_rex_session
        reported_window=$alternate_window
        identity_valid=true
      fi
    fi
    if [[ "$identity_valid" != true ]]; then
      rex_window=
      write_state rex-window-moving "$rex_session" '' ''
      die 'the reported Rex window does not contain its terminal; recovery state is saved; run rollback'
    fi
    write_state rex-window-moving "$rex_session" '' ''
    if [[ -n "$planned_rex_session" && -n "$reported_rex_session" &&
      "$reported_rex_session" != "$planned_rex_session" ]]; then
      die 'Rex created the window in a different session; the actual recovery identity is saved; run rollback'
    fi
    wait_for_rex_process "$rex_session" "$rex_block" ||
      die 'Rex did not expose the resumed Claude process in the project folder; recovery state is saved; run rollback'
    copies=$(resume_processes)
    ((copies <= 1)) ||
      die 'two or more resumed Claude command lines appeared after starting Rex; recovery state is saved; run rollback'
    write_state rex-window "$rex_session" '' ''
    printf 'Moved %s to Rex session %s; exactly one Claude process is running.\n' "$project" "$rex_session"
    ;;
  rollback)
    [[ -f "$state_file" ]] || die "no move record exists for $project"
    [[ "$yes" != true ]] || acquire_project_lock
    record=$(jq -ce . "$state_file") || die 'move record is not valid JSON'
    cwd=$(jq -r '.cwd // empty' <<<"$record")
    claude_session=$(jq -r '.claude_session // empty' <<<"$record")
    rex_session=$(jq -r '.rex_session // empty' <<<"$record")
    rex_pid=$(jq -r '.rex_pid // empty' <<<"$record")
    rex_pid_start=$(jq -r '.rex_pid_start // empty' <<<"$record")
    rex_block=$(jq -r '.rex_block // empty' <<<"$record")
    rex_window=$(jq -r '.rex_window // empty' <<<"$record")
    herdr_workspace=$(jq -r '.herdr_workspace // empty' <<<"$record")
    pane_id=$(jq -r '.pane_id // empty' <<<"$record")
    herdr_pid=$(jq -r '.herdr_pid // empty' <<<"$record")
    herdr_pid_start=$(jq -r '.herdr_pid_start // empty' <<<"$record")
    rex_create_requested=$(jq -r '.rex_create_requested // false' <<<"$record")
    runtime=$(jq -r '.runtime // empty' <<<"$record")
    [[ -n "$cwd" && -d "$cwd" ]] || die 'move record has no usable project directory'
    valid_session_id "$claude_session" || die 'move record has no valid Claude session id'
    [[ "$herdr_pid" =~ ^[0-9]+$ && "$herdr_pid_start" =~ ^[0-9]+$ ]] ||
      die 'move record is missing the original Herdr process identity'
    [[ "$runtime" == rex || "$runtime" == moving ||
      "$runtime" == rex-window || "$runtime" == rex-window-moving ]] ||
      die 'move record is not waiting for Rex or an interrupted move'
    if [[ "$yes" != true ]]; then
      printf 'DRY RUN: recover %s from runtime %s\n' "$project" "$runtime"
      printf 'DRY RUN: close only the Rex window for %s when present\n' "$project"
      printf 'DRY RUN: reuse or create one Herdr workspace in %s\n' "$cwd"
      printf 'DRY RUN: ensure exactly one Claude process resumes %s\n' "$claude_session"
      exit 0
    fi
    acquire_coordinator_lock
    acquire_session_lock
    copies=$(resume_processes)
    ((copies < 2)) || die "two copies of Claude session $claude_session appear to be running"

    sessions=$(rex_sessions) ||
      die 'Rex server or session state could not be verified; check the keyring and rex.service before rollback'
    [[ "$rex_create_requested" == true || "$rex_create_requested" == false ]] ||
      die 'move record has an invalid Rex create marker'

    rex_session_present=false
    if [[ -n "$rex_session" ]]; then
      rex_session_present=$(jq -er --arg id "$rex_session" \
        'any(.[]; (.session_id // .id // "") == $id) | tostring' <<<"$sessions")
    fi
    matching_window=
    if [[ "$rex_session_present" == true ]]; then
      windows=$(rex_windows "$rex_session") || die 'could not inspect the recorded Rex session'
      if [[ -n "$rex_window" ]]; then
        matches=$(jq -ce --arg id "$rex_window" \
          '[.[] | select((.window_id // .id // "") == $id)]' <<<"$windows") ||
          die 'could not match the recorded Rex window'
      elif [[ -n "$rex_block" ]]; then
        matches=$(jq -ce --arg block "$rex_block" '
          [.[] as $window
            | select([$window | .. | objects | (.block_id? // empty)] | any(. == $block))
            | $window]
        ' <<<"$windows") || die 'could not match the recorded legacy Rex terminal'
      else
        matches=$(jq -ce --arg label "$project" \
          '[.[] | select((.label // "") == $label)]' <<<"$windows") ||
          die 'could not match the recorded legacy Rex window'
      fi
      match_count=$(jq -r 'length' <<<"$matches")
      if ((match_count == 0)); then
        adopt_recorded_window_elsewhere "$sessions"
        [[ -z "$matching_window" ]] || match_count=1
      fi
      if ((match_count == 1)); then
        if [[ -z "$matching_window" ]]; then
          matching_window=$(jq -ce '.[0]' <<<"$matches")
          rex_window=$(jq -r '.window_id // .id // empty' <<<"$matching_window")
        fi
      elif ((match_count == 0)) && [[ -z "$rex_pid" && -z "$rex_pid_start" ]]; then
        refuse_replacement_project_window "$sessions"
        rex_session=
        rex_window=
        rex_block=
        rex_create_requested=false
      elif ((match_count == 0)) && [[ "$rex_pid" =~ ^[0-9]+$ && "$rex_pid_start" =~ ^[0-9]+$ ]] &&
        ! pid_matches "$rex_pid" "$rex_pid_start"; then
        refuse_replacement_project_window "$sessions"
        rex_session=
        rex_window=
        rex_block=
        rex_create_requested=false
      else
        die 'recorded Rex session no longer identifies exactly one project window; refusing rollback'
      fi
    else
      mapfile -t coordinator_sessions < <(jq -r --arg label coordinators '
        .[] | select((.label // "") == $label) | (.session_id // .id // empty)
      ' <<<"$sessions")
      mapfile -t legacy_sessions < <(jq -r --arg label "$project" '
        .[] | select((.label // "") == $label) | (.session_id // .id // empty)
      ' <<<"$sessions")
      ((${#coordinator_sessions[@]} <= 1)) || die 'Rex has more than one coordinators session'
      ((${#legacy_sessions[@]} <= 1)) || die 'Rex has more than one legacy session for this project'
      if [[ "$project" == coordinators && ${#coordinator_sessions[@]} == 1 &&
        ${#legacy_sessions[@]} == 1 && "${coordinator_sessions[0]}" == "${legacy_sessions[0]}" ]]; then
        legacy_sessions=()
      fi
      coordinator_matches='[]'
      coordinator_session=
      if ((${#coordinator_sessions[@]} == 1)); then
        coordinator_session=${coordinator_sessions[0]}
        windows=$(rex_windows "$coordinator_session") ||
          die 'could not inspect the coordinators Rex session'
        if [[ -n "$rex_window" ]]; then
          coordinator_matches=$(jq -ce --arg id "$rex_window" \
            '[.[] | select((.window_id // .id // "") == $id)]' <<<"$windows")
        elif [[ -n "$rex_block" ]]; then
          coordinator_matches=$(jq -ce --arg block "$rex_block" '
            [.[] as $window
              | select([$window | .. | objects | (.block_id? // empty)] | any(. == $block))
              | $window]
          ' <<<"$windows")
        elif [[ "$project" == coordinators && "$(jq -r 'length' <<<"$windows")" == 1 ]] &&
          [[ "$(jq -r '.[0].label // empty' <<<"$windows")" == 'coordinator · claude' ]]; then
          coordinator_matches=$windows
        else
          coordinator_matches=$(jq -ce --arg label "$project" \
            '[.[] | select((.label // "") == $label)]' <<<"$windows")
        fi
      fi
      legacy_matches='[]'
      legacy_session=
      if ((${#legacy_sessions[@]} == 1)); then
        legacy_session=${legacy_sessions[0]}
        windows=$(rex_windows "$legacy_session") ||
          die 'could not inspect the legacy Rex project session'
        if [[ -n "$rex_window" ]]; then
          legacy_matches=$(jq -ce --arg id "$rex_window" \
            '[.[] | select((.window_id // .id // "") == $id)]' <<<"$windows")
        elif [[ -n "$rex_block" ]]; then
          legacy_matches=$(jq -ce --arg block "$rex_block" '
            [.[] as $window
              | select([$window | .. | objects | (.block_id? // empty)] | any(. == $block))
              | $window]
          ' <<<"$windows")
        elif [[ "$(jq -r 'length' <<<"$windows")" == 1 ]]; then
          legacy_matches=$windows
        elif [[ "$(jq -r 'length' <<<"$windows")" -gt 1 ]]; then
          die 'legacy Rex project session has more than one window; refusing rollback'
        fi
      fi
      coordinator_count=$(jq -r 'length' <<<"$coordinator_matches")
      legacy_count=$(jq -r 'length' <<<"$legacy_matches")
      ((coordinator_count + legacy_count <= 1)) ||
        die 'Rex exposes more than one possible project window; refusing rollback'
      if ((coordinator_count == 1)); then
        [[ "$rex_create_requested" == true || -n "$rex_session" || -n "$rex_window" ]] ||
          die 'an unrecorded Rex project window exists; refusing rollback'
        matching_window=$(jq -ce '.[0]' <<<"$coordinator_matches")
        rex_session=$coordinator_session
        rex_window=$(jq -r '.window_id // .id // empty' <<<"$matching_window")
      elif ((legacy_count == 1)); then
        [[ "$rex_create_requested" == true || -n "$rex_session" ]] ||
          die 'an unrecorded legacy Rex project window exists; refusing rollback'
        matching_window=$(jq -ce '.[0]' <<<"$legacy_matches")
        rex_session=$legacy_session
        rex_window=$(jq -r '.window_id // .id // empty' <<<"$matching_window")
      elif [[ -n "$rex_session" || -n "$rex_window" ]]; then
        refuse_replacement_project_window "$sessions"
        if [[ -z "$rex_pid" && -z "$rex_pid_start" ]]; then
          rex_session=
          rex_window=
          rex_block=
          rex_create_requested=false
        elif [[ "$rex_pid" =~ ^[0-9]+$ && "$rex_pid_start" =~ ^[0-9]+$ ]] &&
          ! pid_matches "$rex_pid" "$rex_pid_start"; then
          rex_session=
          rex_window=
          rex_block=
          rex_create_requested=false
        else
          die 'recorded Rex window is gone and no matching project window can be proven'
        fi
      fi
    fi
    if [[ -z "$matching_window" && (-n "$rex_pid" || -n "$rex_pid_start") ]]; then
      [[ "$rex_pid" =~ ^[0-9]+$ && "$rex_pid_start" =~ ^[0-9]+$ ]] ||
        die 'recorded Rex process identity is invalid; refusing rollback'
      wait_for_pid_exit "$rex_pid" "$rex_pid_start" ||
        die 'the recorded Rex Claude process is still alive without a project window'
      rex_pid=
      rex_pid_start=
    fi
    if [[ -n "$matching_window" ]]; then
      matching_blocks=$(jq -ce '[.. | objects | (.block_id? // empty) | select(type == "string")] | unique' \
        <<<"$matching_window")
      if [[ -n "$rex_block" ]]; then
        [[ "$(jq -r --arg id "$rex_block" 'any(.[]; . == $id) | tostring' <<<"$matching_blocks")" == true ]] ||
          die 'recorded Rex terminal is no longer in the project window'
      else
        [[ "$(jq -r 'length' <<<"$matching_blocks")" == 1 ]] ||
          die 'could not identify one terminal in the legacy Rex project window'
        rex_block=$(jq -r '.[0]' <<<"$matching_blocks")
      fi
    else
      rex_session=
      rex_window=
      rex_block=
    fi

    # A move can fail before Herdr closes. In that case the original workspace
    # is still the sole known owner, so no new layout is needed.
    reuse_workspace=false
    force_resume=false
    if [[ -n "$herdr_workspace" ]]; then
      present=$(herdr_workspace_present "$herdr_workspace") || die 'could not verify Herdr restore state'
      if [[ "$present" == true ]]; then
        if [[ -n "$rex_session" ]]; then
          present=$(jq -er --arg id "$rex_session" 'any(.[]; (.session_id // .id // "") == $id) | tostring' <<<"$sessions")
          [[ "$present" == false ]] || die 'both Herdr and Rex restore records are present'
        fi
        known=$(herdr_session_present "$herdr_workspace") || die 'could not verify the Herdr Claude session'
        if [[ "$known" == true ]]; then
          if pid_matches "$herdr_pid" "$herdr_pid_start"; then
            write_state herdr '' "$herdr_workspace" "$pane_id"
            printf 'Herdr still owns %s in workspace %s; no rollback change was needed.\n' "$project" "$herdr_workspace"
            exit 0
          fi
          if wait_for_herdr_process "$pane_id"; then
            copies=$(resume_processes)
            ((copies <= 1)) || die 'multiple resumed command lines are running in the rollback workspace'
            write_state herdr '' "$herdr_workspace" "$pane_id"
            printf 'Recovered %s in Herdr workspace %s after the interrupted rollback.\n' "$project" "$herdr_workspace"
            exit 0
          fi
          ((copies == 0)) || die 'the rollback Herdr session is listed with multiple resumed processes'
          force_resume=true
        fi
        [[ -n "$pane_id" ]] || die 'the Herdr workspace exists but its Claude session and pane are not known'
        reuse_workspace=true
      fi
    fi

    if pid_matches "$herdr_pid" "$herdr_pid_start"; then
      die 'the original Herdr Claude process is still alive; refusing to create a second owner'
    fi

    if [[ -n "$rex_session" ]]; then
      present=$(jq -er --arg id "$rex_session" 'any(.[]; (.session_id // .id // "") == $id) | tostring' <<<"$sessions")
      if [[ "$present" == false && -n "$rex_pid" && -n "$rex_pid_start" ]] && pid_matches "$rex_pid" "$rex_pid_start"; then
        die 'the Rex session is missing but its Claude process is still alive'
      fi
      if [[ "$present" == true ]]; then
        if [[ -n "$rex_pid" && -n "$rex_pid_start" ]] && ! pid_matches "$rex_pid" "$rex_pid_start"; then
          rex_pid=
          rex_pid_start=
        fi
        if [[ -z "$rex_pid" || -z "$rex_pid_start" ]]; then
          wait_for_rex_process "$rex_session" "$rex_block" ||
            die 'could not identify the Rex Claude process before rollback'
          write_state rex-window-moving "$rex_session" '' ''
        fi
        [[ -z "$rex_pid" || "$rex_pid" =~ ^[0-9]+$ ]] || die 'move record has an invalid Rex process id'
        [[ -z "$rex_pid_start" || "$rex_pid_start" =~ ^[0-9]+$ ]] || die 'move record has an invalid Rex process start time'
        write_state rex-window-moving "$rex_session" '' ''
        closed_rex_session=$rex_session
        closed_rex_window=$rex_window
        if ! rex window close "$closed_rex_window" -s "$closed_rex_session" 9>&- 8>&- 7>&-; then
          die 'Rex did not finish closing the project window; recovery state is saved; run rollback again'
        fi
        sessions=$(rex_sessions) || die 'could not verify Rex restore state after closing the window'
        present=$(jq -er --arg id "$closed_rex_session" \
          'any(.[]; (.session_id // .id // "") == $id) | tostring' <<<"$sessions")
        if [[ "$present" == true ]]; then
          windows=$(rex_windows "$closed_rex_session") || die 'could not verify the Rex window restore state'
          present=$(jq -er --arg id "$closed_rex_window" \
            'any(.[]; (.window_id // .id // "") == $id) | tostring' <<<"$windows")
          [[ "$present" == false ]] || die 'Rex project window is still present; Herdr was not started'
        fi
        if [[ -n "$rex_pid" && -n "$rex_pid_start" ]]; then
          wait_for_pid_exit "$rex_pid" "$rex_pid_start" ||
            die 'the Rex Claude process is still alive after its window was closed'
        fi
        rex_session=
        rex_pid=
        rex_pid_start=
        rex_block=
        rex_window=
        rex_create_requested=false
        write_state moving '' '' ''
      fi
    fi
    wait_for_processes 0 || die 'Rex closed but a resumed Claude process still runs; Herdr was not started'
    exec 7>&-

    if [[ "$reuse_workspace" != true ]]; then
      workspaces=$(herdr_workspaces) || die 'could not verify Herdr restore state'
      mapfile -t matching_workspaces < <(jq -r --arg label "$project" '.[] | select(.label == $label) | .workspace_id' <<<"$workspaces")
      ((${#matching_workspaces[@]} <= 1)) || die 'Herdr has more than one restore record for this project'
      if ((${#matching_workspaces[@]} == 1)); then
        herdr_workspace=${matching_workspaces[0]}
        pane_data=$(herdr pane list --workspace "$herdr_workspace") ||
          die 'could not inspect the existing Herdr rollback workspace'
        matching_panes=$(jq -ce --arg cwd "$cwd" '
          [.result.panes[]? | select((.cwd // .foreground_cwd // "") == $cwd) | .pane_id]
        ' <<<"$pane_data") || die 'could not parse the existing Herdr rollback panes'
        [[ "$(jq -r 'length' <<<"$matching_panes")" == 1 ]] ||
          die 'could not identify one pane in the existing Herdr rollback workspace'
        pane_id=$(jq -r '.[0]' <<<"$matching_panes")
        write_state moving '' "$herdr_workspace" "$pane_id"
      else
        herdr_json=$(herdr workspace create --cwd "$cwd" --label "$project" --no-focus 9>&- 8>&- 7>&-) ||
          die 'Herdr did not create a rollback workspace; recovery state is saved'
        herdr_workspace=$(jq -r '.result.workspace.workspace_id // empty' <<<"$herdr_json")
        pane_id=$(jq -r '.result.root_pane.pane_id // .result.pane.pane_id // empty' <<<"$herdr_json")
        [[ -n "$herdr_workspace" && -n "$pane_id" ]] ||
          die 'Herdr did not return its new workspace and pane; recovery state is saved'
        write_state moving '' "$herdr_workspace" "$pane_id"
      fi
    fi

    if [[ "$force_resume" == true ]]; then
      known=false
    else
      known=$(herdr_session_present "$herdr_workspace") || die 'could not verify the Herdr Claude session'
    fi
    if [[ "$known" == false ]] && herdr_process_present "$pane_id"; then
      die 'the Herdr pane already runs Claude, but it is not the recorded session'
    fi
    if [[ "$known" == false ]]; then
      [[ -n "$pane_id" ]] || die 'move record has no pane id for the existing rollback workspace'
      agent_name="coordinator-${project}"
      agent_name=${agent_name:0:32}
      herdr agent start "$agent_name" --kind claude --pane "$pane_id" --timeout 30000 -- --resume "$claude_session" 9>&- 8>&- 7>&- ||
        die 'Herdr did not resume Claude; recovery state is saved'
    fi
    wait_for_herdr_process "$pane_id" ||
      die 'Herdr did not expose the resumed Claude process; recovery state is saved'
    copies=$(resume_processes)
    ((copies <= 1)) || die 'multiple resumed command lines are running in the rollback workspace; recovery state is saved'
    write_state herdr '' "$herdr_workspace" "$pane_id"
    printf 'Rolled back %s to Herdr workspace %s; exactly one Claude process is running.\n' "$project" "$herdr_workspace"
    ;;
  *) usage ;;
esac
