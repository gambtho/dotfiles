#!/usr/bin/env bats

load test_helper

setup() {
  setup_dotfiles_test
  source "$REPO_ROOT/config/versions.env"
}

@test "README documents Kubernetes channel as operator-selected" {
  run rg -n 'pins-update.*report.*[Kk]ubernetes|[Kk]ubernetes channel.*drift|reports.*[Kk]ubernetes.*drift' \
    "$REPO_ROOT/README.md"
  [ "$status" -eq 0 ]
  run rg -n 'refresh.*Git refs and the Kubernetes channel|automatically.*[Kk]ubernetes channel' "$REPO_ROOT/README.md"
  [ "$status" -eq 1 ]
}

@test "versions list shows mise and non-mise pins" {
  run bash "$REPO_ROOT/libexec/versions" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"mise go 1.26"* ]]
  [[ "$output" == *"git prezto $PREZTO_REF"* ]]
  [[ "$output" == *"git zsh-defer $ZSH_DEFER_REF"* ]]
  [[ "$output" == *"channel kubernetes $KUBERNETES_CHANNEL"* ]]
  [[ "$output" == *"artifact mise v2026.7.18"* ]]
  [[ "$output" == *"artifact krew v0.5.0"* ]]
  [[ "$output" == *"artifact yq v4.45.1"* ]]
  [[ "$output" == *"artifact win32yank v0.1.1"* ]]
  [[ "$output" == *"artifact herdr v0.9.5"* ]]
  [[ "$output" == *"artifact rex 1.0.1"* ]]
  [[ "$output" == *"artifact uv $UV_VERSION"* ]]
  [[ "$output" == *"artifact neovim $NVIM_VERSION"* ]]
  [[ "$output" == *"artifact tree-sitter-cli $TREE_SITTER_VERSION"* ]]
  [[ "$output" == *"artifact codex $CODEX_VERSION"* ]]
  [[ "$output" == *"artifact coderabbit $CODERABBIT_CLI_VERSION"* ]]
  [[ "$output" == *"artifact agy $AGY_VERSION"* ]]
  [[ "$output" == *"artifact jq $JQ_VERSION"* ]]
  [[ "$output" == *"artifact git-lfs $GIT_LFS_VERSION"* ]]
  [[ "$output" == *"artifact kind $KIND_VERSION"* ]]
  [[ "$output" == *"artifact kubectl $KUBECTL_VERSION"* ]]
  [[ "$output" == *"pypi azure-cli $AZURE_CLI_VERSION"* ]]
  [[ "$output" == *"artifact go $GO_VERSION"* ]]
  [[ "$output" != *"herdr-devcontainer"* ]]
  [[ "$output" != *"paseo"* ]]
  [[ "$output" != *"npm "* ]]
  [[ "$output" != *"pi-webui-runtime"* ]]
  [[ "$output" != *"pi-queue-steer"* ]]
  [[ "$output" != *"pi-web-access"* ]]
  [[ "$output" != *"pi-lsp"* ]]
  [[ "$output" != *"pi-subagents"* ]]
  [[ "$output" != *"pi-permission-system"* ]]
  [[ "$output" != *"pi-sandbox"* ]]
  [[ "$output" == *"artifact nerd-fonts v3.4.0"* ]]
  [[ "$output" == *"artifact nerd-font-cascadia-mono v3.4.0 $NERD_FONT_CASCADIA_MONO_SHA256"* ]]
  [[ "$output" == *"artifact nerd-font-hack v3.4.0 $NERD_FONT_HACK_SHA256"* ]]
  [[ "$output" == *"artifact nerd-font-meslo v3.4.0 $NERD_FONT_MESLO_SHA256"* ]]
}

@test "versions check fails when mise cannot check pins" {
  stub_command mise 'exit 1'
  stub_command git 'printf "unrelated-ref\\n"'
  stub_command curl 'printf "v1.28.0\\n"'

  run bash "$REPO_ROOT/libexec/versions" check
  [ "$status" -ne 0 ]
}

@test "non-mise pins have one canonical manifest" {
  run rg -l '^(PREZTO_REF|ZSH_DEFER_REF|KUBERNETES_CHANNEL|HERDR_VERSION|HERDR_RELEASE_BASE|HERDR_LINUX_(X86_64|AARCH64)_SHA256|REX_VERSION|REX_COMMIT|REX_RELEASE_BASE|REX_LINUX_(AMD64|ARM64)_SHA256)=' "$REPO_ROOT" \
    --glob '!docs/**' --glob '!tests/**'
  [ "$status" -eq 0 ]
  [ "$output" = "$REPO_ROOT/config/versions.env" ]

  # The alternation above is an OR, so a missing key family cannot fail it —
  # any one surviving family still resolves to versions.env. Assert the new
  # family on its own so the manifest guarantee actually covers it.
  run rg -l '^HERDR_(VERSION|RELEASE_BASE|LINUX_(X86_64|AARCH64)_SHA256)=' "$REPO_ROOT" \
    --glob '!docs/**' --glob '!tests/**'
  [ "$status" -eq 0 ]
  [ "$output" = "$REPO_ROOT/config/versions.env" ]
}

@test "canonical pin manifest omits retired Pi sandbox" {
  run rg '^PI_SANDBOX_REF=' "$REPO_ROOT/config/versions.env"
  [ "$status" -eq 1 ]
}

@test "main Pi remotes float except the reviewed editor, skills and permission releases" {
  run jq -e --arg editor 'git:github.com/gambtho/pi-file-editor@v0.1.0' '
    [.packages[] | if type == "string" then . else .source end] as $sources
    | all($sources[];
        if startswith("npm:") then test("^npm:(@[^/]+/)?[^@]+$")
          or test("^npm:@gotgenes/pi-permission-system@[0-9]+[.][0-9]+[.][0-9]+$")
        elif startswith("git:") then . == $editor
          or test("^git:github.com/gambtho/gambtho-skills@v[0-9]+[.][0-9]+[.][0-9]+$")
          or test("^git:github.com/[^@]+$")
        else false end)
    and ($sources | map(select(startswith("git:github.com/gambtho/gambtho-skills@"))) | length == 1)
    and ($sources | map(select(. == $editor)) | length == 1)
    and ($sources | map(select(startswith("npm:@gotgenes/pi-permission-system"))) | length == 1)
    and ($sources | map(select(contains("pi-sandbox"))) | length == 0)
  ' "$REPO_ROOT/ai/pi/settings.json"
  [ "$status" -eq 0 ]
}

permission_pin() {
  jq -r '.packages[] | if type == "string" then . else .source end
    | select(startswith("npm:@gotgenes/pi-permission-system@")) | sub(".*@"; "")' "$1/ai/pi/settings.json"
}

@test "Pi installs an exact permission evaluator release" {
  # 44.0.0 places each scope's rules after earlier scopes', so the read-only
  # agents' bash catch-all overrides the global printenv and env asks.
  # Move this pin only together with agent policies that keep those asks.
  run permission_pin "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  run grep -F 'pi-permission-system@latest' "$REPO_ROOT/.github/workflows/check.yml"
  [ "$status" -eq 1 ]
}

skills_pins() {
  jq -r '.packages[] | if type == "string" then . else .source end
    | select(startswith("git:github.com/gambtho/gambtho-skills@")) | sub(".*@"; "")' "$1/ai/pi/settings.json"
  sed -n 's/^SKILLS_TAG=//p' "$1/ai/claude/install.sh"
}

@test "Pi and Claude Code pin the same skills release" {
  run skills_pins "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[0]}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  [ "${lines[0]}" = "${lines[1]}" ]
}

@test "skills-pin rewrites both pins and keeps the Claude installer executable" {
  local fixture="$TEST_ROOT/pin"
  mkdir -p "$fixture/ai/pi" "$fixture/ai/claude"
  cp "$REPO_ROOT/Makefile" "$fixture/"
  cp "$REPO_ROOT/ai/pi/settings.json" "$fixture/ai/pi/"
  cp -p "$REPO_ROOT/ai/claude/install.sh" "$fixture/ai/claude/"
  cp "$fixture/ai/pi/settings.json" "$TEST_ROOT/settings-before.json"

  run make -C "$fixture" skills-pin VERSION=v1.2.3
  [ "$status" -eq 0 ]
  run skills_pins "$fixture"
  [ "$output" = $'v1.2.3\nv1.2.3' ]
  [ -x "$fixture/ai/claude/install.sh" ]
  # Only the skills source changed in the Pi settings.
  run diff "$TEST_ROOT/settings-before.json" "$fixture/ai/pi/settings.json"
  [ "$(printf '%s\n' "$output" | grep -c '^[<>]')" -eq 2 ]

  for bad in "" 1.2.3 v1.2 v1.2.3.4 'v1.2.3;x'; do
    run make -C "$fixture" skills-pin VERSION="$bad"
    [ "$status" -ne 0 ]
  done
  run skills_pins "$fixture"
  [ "$output" = $'v1.2.3\nv1.2.3' ]
}

@test "CI provisions isolated current candidates before SDK checks and fails on runtime regression" {
  local fixture="$TEST_ROOT/ci-repo" steps="$TEST_ROOT/steps.json"
  export RUNNER_TEMP="$TEST_ROOT/runner" GITHUB_ENV="$TEST_ROOT/github-env" GITHUB_PATH="$TEST_ROOT/github-path"
  mkdir -p "$fixture/libexec/lib" "$fixture/config" "$fixture/ai/pi" "$RUNNER_TEMP"
  cp "$REPO_ROOT/libexec/lib/pi-runtime.sh" "$REPO_ROOT/libexec/lib/artifacts.sh" "$fixture/libexec/lib/"
  # CI installs the permission evaluator the installer pins; a fixture pin proves where it reads it.
  jq '.packages |= map(if type == "string" and startswith("npm:@gotgenes/pi-permission-system@")
    then "npm:@gotgenes/pi-permission-system@30.0.0" else . end)' \
    "$REPO_ROOT/ai/pi/settings.json" >"$fixture/ai/pi/settings.json"
  [ "$(permission_pin "$fixture")" = 30.0.0 ]
  printf '#!/bin/sh\nexit 0\n' >"$TEST_ROOT/ci-yq-payload"
  export CI_YQ_PAYLOAD="$TEST_ROOT/ci-yq-payload"
  source "$REPO_ROOT/libexec/lib/artifacts.sh"
  local yq_digest
  yq_digest=$(sha256_file "$CI_YQ_PAYLOAD")
  printf 'YQ_RELEASE_BASE=https://example.test/yq\nYQ_LINUX_AMD64_SHA256=%s\nYQ_LINUX_ARM64_SHA256=%s\n' "$yq_digest" "$yq_digest" >"$fixture/config/versions.env"
  stub_command curl '
    while (($#)); do
      if [[ "$1" == --output ]]; then cp "$CI_YQ_PAYLOAD" "$2"; exit; fi
      shift
    done
    exit 91'
  yq -o=json '.' "$REPO_ROOT/.github/workflows/check.yml" >"$steps"
  printf '' >"$GITHUB_ENV"
  stub_command npm '
    [[ "$*" == *"--global"* && "$*" == *"--ignore-scripts"* ]] || exit 81
    [[ "$*" == *"@earendil-works/pi-coding-agent@latest"* && " $* " == *" @gotgenes/pi-permission-system@30.0.0 "* ]] || exit 82
    [[ "$*" == *"@gotgenes/pi-subagents@latest"* && "$*" == *"@narumitw/pi-lsp@latest"* ]] || exit 82
    [[ "$*" == *"--prefix $RUNNER_TEMP/"* && "$npm_config_cache" == "$RUNNER_TEMP/"* ]] || exit 83
    prefix=""
    while [[ $# -gt 0 ]]; do if [[ "$1" == --prefix ]]; then prefix=$2; break; fi; shift; done
    modules="$prefix/lib/node_modules"
    core="$modules/@earendil-works/pi-coding-agent"
    permission="$modules/@gotgenes/pi-permission-system"
    subagents="$modules/@gotgenes/pi-subagents"
    lsp="$modules/@narumitw/pi-lsp"
    mkdir -p "$core/dist" "$permission" "$subagents" "$lsp" "$modules/jiti/lib" "$prefix/bin"
    printf "#!/bin/sh\nexit 99\n" >"$prefix/bin/pi"
    chmod +x "$prefix/bin/pi"
    printf "export {};\n" >"$core/dist/index.js"
    touch "$modules/jiti/lib/jiti-cli.mjs"
    printf "{\"name\":\"@earendil-works/pi-coding-agent\",\"version\":\"%s\"}\n" "$CI_PI_VERSION" >"$core/package.json"
    printf "{\"name\":\"@gotgenes/pi-permission-system\",\"version\":\"30.0.0\"}\n" >"$permission/package.json"
    printf "{\"name\":\"@gotgenes/pi-subagents\",\"version\":\"23.4.0\"}\n" >"$subagents/package.json"
    printf "{\"name\":\"@narumitw/pi-lsp\",\"version\":\"0.49.9\"}\n" >"$lsp/package.json"
    printf "provision\n" >>"$TEST_ROOT/ci-events"
  '
  # The skills checkout clones the tag the Claude installer pins.
  mkdir -p "$fixture/ai/claude"
  cp "$REPO_ROOT/ai/claude/install.sh" "$fixture/ai/claude/install.sh"
  export CI_SKILLS_TAG
  CI_SKILLS_TAG=$(sed -n 's/^SKILLS_TAG=//p' "$REPO_ROOT/ai/claude/install.sh")
  stub_command git '
    [[ "$*" == "clone -q --depth 1 --branch $CI_SKILLS_TAG https://github.com/gambtho/gambtho-skills.git $RUNNER_TEMP/gambtho-skills" ]] || exit 89
    mkdir -p "${!#}"'
  # Gate targets run the real Makefile recipe against the fixture's stub validator.
  REAL_MAKE=$(command -v make)
  export REAL_MAKE FIXTURE_ROOT="$fixture" MAKEFILE_UNDER_TEST="$REPO_ROOT/Makefile"
  stub_command make '
    [[ -f "$PI_TEST_HOST_ROOT/dist/index.js" ]] || { printf "SDK host not provisioned before checks\n" >&2; exit 84; }
    [[ "$(command -v pi)" == "$RUNNER_TEMP/pi-security-gate/bin/pi" ]] || { printf "selected Pi executable not on PATH before checks\n" >&2; exit 86; }
    [[ "$SKILLS_PACKAGE_ROOT" == "$RUNNER_TEMP/gambtho-skills" && -d "$SKILLS_PACKAGE_ROOT" ]] || { printf "skills package not checked out before checks\n" >&2; exit 88; }
    for target in "$@"; do
      case "$target" in
        syntax | lint | validate | test | python-test) printf "%s\n" "$target" >>"$TEST_ROOT/ci-events" ;;
        pi-security-gate) "$REAL_MAKE" -s -C "$FIXTURE_ROOT" -f "$MAKEFILE_UNDER_TEST" pi-security-gate || exit ;;
        pi-runtime-test)
          [[ -f "$PI_TEST_PERMISSION_ROOT/package.json" && -f "$PI_TEST_SUBAGENTS_ROOT/package.json" && -f "$PI_TEST_LSP_ROOT/package.json" ]] || exit 87
          printf "native\n" >>"$TEST_ROOT/ci-events"
          [[ "${CI_NATIVE_FAIL:-0}" == 0 ]] || exit "$CI_NATIVE_FAIL" ;;
        *) exit 84 ;;
      esac
    done
  '
  printf '%s\n' '#!/usr/bin/env bash' \
    '[[ "$*" == *"--package-root $RUNNER_TEMP/"* && "$*" == *"--pi-package-root $PI_TEST_HOST_ROOT"* ]] || exit 85' \
    'printf "gate\n" >>"$TEST_ROOT/ci-events"' \
    'exit "${CI_GATE_FAIL:-0}"' >"$fixture/libexec/validate-pi-security-runtime"
  chmod +x "$fixture/libexec/validate-pi-security-runtime"

  # Together the legs run every make check target plus both installed-Pi gates.
  local legs check_targets target
  legs=$(jq -r '.jobs.checks.strategy.matrix.include[] | "\(.suite)=\(.targets)"' "$steps")
  check_targets=$(sed -n 's/^check: *//p' "$REPO_ROOT/Makefile")
  for target in $check_targets pi-security-gate pi-runtime-test; do
    printf '%s\n' "$legs" | cut -d= -f2 | tr ' ' '\n' | grep -Fxq "$target"
  done

  replay_leg() {
    unset PI_TEST_HOST_ROOT PI_TEST_PERMISSION_ROOT PI_TEST_SUBAGENTS_ROOT PI_TEST_LSP_ROOT SKILLS_PACKAGE_ROOT
    rm -f "$TEST_ROOT/ci-events"
    printf '' >"$GITHUB_ENV"
    printf '' >"$GITHUB_PATH"
    CHECK_TARGETS=$1 run bash -c '
      set -euo pipefail
      cd "$1"
      while IFS= read -r block; do
        bash -e -c "$(printf "%s" "$block" | base64 --decode)"
        set -a; source "$GITHUB_ENV"; set +a
        while IFS= read -r directory; do export PATH="$directory:$PATH"; done <"$GITHUB_PATH"
      done < <(jq -r '\''.jobs.checks.steps[] | select(has("run") and .name != "Install shell tooling") | .run | @base64'\'' "$2")
    ' _ "$fixture" "$steps"
  }

  local leg suite targets
  export CI_GATE_FAIL=0 CI_NATIVE_FAIL=0 CI_PI_VERSION=1.1.0
  while IFS= read -r leg; do
    suite=${leg%%=*} targets=${leg#*=}
    replay_leg "$targets"
    [ "$status" -eq 0 ]
    [ "$(<"$TEST_ROOT/ci-events")" = "$(printf 'provision\n%s' "$(printf '%s\n' $targets | sed 's/^pi-security-gate$/gate/; s/^pi-runtime-test$/native/')")" ]
  done <<<"$legs"

  local failure gate_leg
  gate_leg=$(printf '%s\n' "$legs" | sed -n 's/^pi-runtime=//p')
  [ "$gate_leg" = "pi-security-gate pi-runtime-test" ]
  for failure in 0 43 44 1.2.3 2.0.0 0.9.0 1.0.9 NaN.1.0 1.NaN.0 .1.0 2..0 2 2.1e2.0 0x2.1.0 2.-1.0 2.Infinity.0 2.+1.0 9007199254740992.1.0 2.9007199254740992.0 "" "2. .0"; do
    export CI_GATE_FAIL=0 CI_NATIVE_FAIL=0 CI_PI_VERSION=1.1.0
    if [[ "$failure" == 43 ]]; then export CI_GATE_FAIL=43; fi
    if [[ "$failure" == 44 ]]; then export CI_NATIVE_FAIL=44; fi
    case "$failure" in
      0 | 43 | 44) ;;
      1.2.3 | 2.0.0)
        CI_PI_VERSION=$failure
        failure=0
        ;;
      *)
        CI_PI_VERSION=$failure
        failure=1
        ;;
    esac
    replay_leg "$gate_leg"
    case "$failure" in
      0)
        [ "$status" -eq 0 ]
        [ "$(<"$TEST_ROOT/ci-events")" = $'provision\ngate\nnative' ]
        jq -e --arg version "$CI_PI_VERSION" '.pi.version == $version and .permission.version == "30.0.0" and .subagents.version == "23.4.0" and .lsp.version == "0.49.9"' "$RUNNER_TEMP/pi-candidates.json"
        ;;
      43)
        # make reports the failed gate recipe; native checks never start.
        [ "$status" -ne 0 ]
        [ "$(<"$TEST_ROOT/ci-events")" = $'provision\ngate' ]
        ;;
      44)
        [ "$status" -eq 44 ]
        [ "$(<"$TEST_ROOT/ci-events")" = $'provision\ngate\nnative' ]
        ;;
      1)
        [ "$status" -eq 1 ]
        [[ "$output" == *"Pi SDK 1.1+ required; resolved $CI_PI_VERSION"* ]]
        [ "$(<"$TEST_ROOT/ci-events")" = provision ]
        ;;
    esac
  done

  # The required summary passes only when every leg passed.
  [ "$(jq -r '.jobs.validate.needs' "$steps")" = checks ]
  [ "$(jq -r '.jobs.validate.if' "$steps")" = 'always()' ]
  [ "$(jq -r '.jobs.validate.steps[0].env.CHECKS_RESULT' "$steps")" = '${{ needs.checks.result }}' ]
  local summary result
  summary=$(jq -r '.jobs.validate.steps[0].run' "$steps")
  for result in success failure cancelled skipped ""; do
    CHECKS_RESULT=$result run bash -e -c "$summary"
    if [[ "$result" == success ]]; then [ "$status" -eq 0 ]; else [ "$status" -ne 0 ]; fi
  done
}

@test "versions rejects unknown commands" {
  run bash "$REPO_ROOT/libexec/versions" unknown
  [ "$status" -eq 2 ]
  [[ "$output" == *"Usage:"* ]]
}

@test "Neovim lockfile is tracked and pins lazy bootstrap" {
  local lock="$REPO_ROOT/config/nvim/lazy-lock.json"

  [ -f "$lock" ]
  run git -C "$REPO_ROOT" check-ignore config/nvim/lazy-lock.json
  [ "$status" -eq 1 ]
  [ "$(jq -r '.["lazy.nvim"].commit' "$lock")" = 306a05526ada86a7b30af95c5cc81ffba93fef97 ]
  run rg -n '306a05526ada86a7b30af95c5cc81ffba93fef97' "$REPO_ROOT/config/nvim/init.lua"
  [ "$status" -eq 0 ]
  run rg -n -- '--branch=stable|--branch[[:space:]]*=[[:space:]]*stable' "$REPO_ROOT/config/nvim/init.lua"
  [ "$status" -eq 1 ]
}

@test "routine Neovim convergence restores without updating the lock" {
  run rg -n 'Lazy![[:space:]]+restore' "$REPO_ROOT/bin/dot-install"
  [ "$status" -eq 0 ]
  run rg -n 'Lazy![[:space:]]+(sync|update)' "$REPO_ROOT/bin/dot-install"
  [ "$status" -eq 1 ]
}

@test "versions check reports every pinned artifact release" {
  stub_command mise 'exit 0'
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *zsh-defer*) printf '%s\tHEAD\n' '$ZSH_DEFER_REF' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*) printf 'v1.28.0\n' ;;
  *jdx/mise*) printf '{"tag_name":"v2026.7.18"}\n' ;;
  *kubernetes-sigs/krew*) printf '{"tag_name":"v0.5.0"}\n' ;;
  *mikefarah/yq*) printf '{"tag_name":"v4.45.1"}\n' ;;
  *equalsraf/win32yank*) printf '{"tag_name":"v0.1.1"}\n' ;;
  *ryanoasis/nerd-fonts*) printf '{"tag_name":"v3.4.0"}\n' ;;
  *herdrdev/herdr*) printf '{"tag_name":"v0.9.5"}\n' ;;
  *blob.superlogical.com/api/releases/rex/stable*) printf "{\"version\":\"1.0.1\"}\n" ;;
  *astral-sh/uv*) printf '{"tag_name":"0.13.8"}\n' ;;
  *neovim/neovim*) printf '{"tag_name":"v0.12.4"}\n' ;;
  *tree-sitter/tree-sitter*) printf '{"tag_name":"v0.26.11"}\n' ;;
  *openai/codex*) printf '{"tag_name":"rust-v0.169.0"}\n' ;;
  *google-antigravity/antigravity-cli*) printf '{"tag_name":"1.5.23"}\n' ;;
  *jqlang/jq*) printf '{"tag_name":"jq-1.8.2"}\n' ;;
  *git-lfs/git-lfs*) printf '{"tag_name":"v3.7.1"}\n' ;;
  *kubernetes-sigs/kind*) printf '{"tag_name":"v0.33.0"}\n' ;;
  *cli.coderabbit.ai/releases/latest/VERSION) printf '0.9.7\n' ;;

  *tmustier/pi-queue-steer*|*registry.npmjs.org/pi-web-access/*|*registry.npmjs.org/@narumitw/pi-lsp/*|*registry.npmjs.org/@gotgenes/pi-subagents/*|*registry.npmjs.org/@gotgenes/pi-permission-system/*) exit 91 ;;
  *registry.npmjs.org*) exit 92 ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env PATH="$PATH" bash "$REPO_ROOT/libexec/versions" check

  [ "$status" -eq 0 ]
  [[ "$output" == *"current artifact mise v2026.7.18"* ]]
  [[ "$output" == *"current artifact krew v0.5.0"* ]]
  [[ "$output" == *"current artifact yq v4.45.1"* ]]
  [[ "$output" == *"current artifact win32yank v0.1.1"* ]]
  [[ "$output" == *"current artifact herdr v0.9.5"* ]]
  [[ "$output" == *"current artifact rex 1.0.1"* ]]
  [[ "$output" == *"current artifact uv 0.13.8"* ]]
  [[ "$output" == *"current artifact neovim v0.12.4"* ]]
  [[ "$output" == *"current artifact tree-sitter-cli v0.26.11"* ]]
  [[ "$output" == *"current artifact codex rust-v0.169.0"* ]]
  [[ "$output" == *"current artifact agy 1.5.23"* ]]
  [[ "$output" == *"current artifact jq jq-1.8.2"* ]]
  [[ "$output" == *"current artifact git-lfs v3.7.1"* ]]
  [[ "$output" == *"current artifact kind v0.33.0"* ]]
  [[ "$output" == *"current artifact coderabbit 0.9.7"* ]]
  [[ "$output" != *"herdr-devcontainer"* ]]
  [[ "$output" == *"current artifact nerd-fonts v3.4.0"* ]]
  [[ "$output" != *"paseo"* ]]
  [[ "$output" != *"npm "* ]]
  [[ "$output" != *"pi-webui-runtime"* ]]
  [[ "$output" != *"pi-queue-steer"* ]]
  [[ "$output" != *"pi-web-access"* ]]
  [[ "$output" != *"pi-lsp"* ]]
  [[ "$output" != *"pi-subagents"* ]]
  [[ "$output" != *"pi-permission-system"* ]]
  [[ "$output" != *"pi-sandbox"* ]]
}

@test "versions check reports new pin drift and lookup failures" {
  stub_command mise 'exit 0'
  stub_command git 'printf "0000000000000000000000000000000000000000\tHEAD\n"'
  stub_command curl '
    url="${@: -1}"
    case "$url" in
      "https://api.github.com/repos/$PIN_LOOKUP_REPO/releases/latest")
        case "$PIN_LOOKUP_RESULT" in
          outdated) printf "{\"tag_name\":\"v9.9.9\"}\n" ;;
          transport) exit 22 ;;
          response) printf "{}\n" ;;
        esac
        ;;
      *dl.k8s.io*) printf "v1.37.0\n" ;;
      *blob.superlogical.com/api/releases/rex/stable*) printf "{\"version\":\"1.0.1\"}\n" ;;
      *cli.coderabbit.ai*) printf "0.9.7\n" ;;
      *registry.npmjs.org*) exit 92 ;;
      *api.github.com*) printf "{\"tag_name\":\"v0.0.0\"}\n" ;;
      *) exit 91 ;;
    esac
  '

  local name repository kind current result
  while read -r name repository kind current; do
    for result in outdated transport response; do
      run bash -c 'export PIN_LOOKUP_REPO="$1" PIN_LOOKUP_RESULT="$2"; bash "$3/libexec/versions" check' \
        _ "$repository" "$result" "$REPO_ROOT"
      if [[ "$result" == outdated ]]; then
        [ "$status" -eq 0 ]
        [[ "$output" == *"outdated $kind $name $current -> v9.9.9"* ]]
      else
        [ "$status" -ne 0 ]
        [[ "$output" == *"error $kind $name: unable to query latest release for $repository"* ]]
        [[ "$output" != *"outdated $kind $name"* ]]
      fi
    done
  done <<'PINS'
neovim neovim/neovim artifact v0.12.4
tree-sitter-cli tree-sitter/tree-sitter artifact v0.26.11
codex openai/codex artifact rust-v0.169.0
agy google-antigravity/antigravity-cli artifact 1.5.23
jq jqlang/jq artifact jq-1.8.2
PINS
}

@test "versions check reports CodeRabbit release drift and lookup failures" {
  stub_command mise 'exit 0'
  stub_command git 'printf "0000000000000000000000000000000000000000\tHEAD\n"'
  stub_command curl '
    url="${@: -1}"
    case "$url" in
      *cli.coderabbit.ai*)
        case "$CODERABBIT_RESULT" in
          outdated) printf "9.9.9\n" ;;
          transport) exit 22 ;;
          response) printf "<html>\n" ;;
        esac
        ;;
      *dl.k8s.io*) printf "v1.37.0\n" ;;
      *blob.superlogical.com/api/releases/rex/stable*) printf "{\"version\":\"1.0.1\"}\n" ;;
      *api.github.com*) printf "{\"tag_name\":\"v0.0.0\"}\n" ;;
      *) exit 91 ;;
    esac
  '

  local result
  for result in outdated transport response; do
    run env CODERABBIT_RESULT="$result" bash "$REPO_ROOT/libexec/versions" check
    if [[ "$result" == outdated ]]; then
      [ "$status" -eq 0 ]
      [[ "$output" == *"outdated artifact coderabbit $CODERABBIT_CLI_VERSION -> 9.9.9"* ]]
    else
      [ "$status" -ne 0 ]
      [[ "$output" == *"error artifact coderabbit: unable to query latest release"* ]]
    fi
  done
}

@test "versions check reports artifact release lookup failures clearly" {
  local failure
  stub_command mise 'exit 0'
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *zsh-defer*) printf '%s\tHEAD\n' '$ZSH_DEFER_REF' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*) printf 'v1.28.0\n' ;;
  *api.github.com*)
    if [[ "$VERSION_LOOKUP_FAILURE" == transport ]]; then
      exit 22
    fi
    printf '{}\n'
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  for failure in transport response; do
    run env PATH="$PATH" VERSION_LOOKUP_FAILURE="$failure" bash "$REPO_ROOT/libexec/versions" check

    [ "$status" -ne 0 ]
    [[ "$output" == *"error artifact mise: unable to query latest release for jdx/mise"* ]]
    [[ "$output" != *"outdated artifact mise"* ]]
  done
}

@test "versions check rejects a malformed Kubernetes channel instead of reporting it" {
  stub_command mise 'exit 0'
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *zsh-defer*) printf '%s\tHEAD\n' '$ZSH_DEFER_REF' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  # A successful transfer of the wrong body: an interstitial or error page from
  # the CDN exits 0, so only the shape check can catch it. Reporting it verbatim
  # would announce the pin as outdated against a value nothing upstream moved to.
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*) printf '<!doctype html>\n' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env PATH="$PATH" bash "$REPO_ROOT/libexec/versions" check

  [ "$status" -ne 0 ]
  [[ "$output" == *"error channel kubernetes: unable to query upstream stable channel"* ]]
  [[ "$output" != *"outdated channel kubernetes"* ]]
}

@test "versions check fails when the Kubernetes channel lookup fails" {
  stub_command mise 'exit 0'
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *zsh-defer*) printf '%s\tHEAD\n' '$ZSH_DEFER_REF' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  # Emit a plausible channel *and* exit non-zero, the shape a truncated or
  # redirected transfer takes. Output alone must not be enough to pass.
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*)
    printf 'v1.34.0\n'
    exit 22
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run env PATH="$PATH" bash "$REPO_ROOT/libexec/versions" check

  [ "$status" -ne 0 ]
  [[ "$output" == *"error channel kubernetes: unable to query upstream stable channel"* ]]
  [[ "$output" != *"outdated channel kubernetes"* ]]
}

@test "versions update writes no pins when the Kubernetes channel lookup fails" {
  local fixture="$TEST_ROOT/fixture"
  mkdir -p "$fixture"
  cp -R "$REPO_ROOT/libexec" "$fixture/libexec"
  cp -R "$REPO_ROOT/config" "$fixture/config"

  stub_command mise 'exit 0'
  stub_command make 'exit 0'
  stub_command git 'printf "deadbeef\tHEAD\n"'
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*)
    printf 'v9.99.0\n'
    exit 22
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run bash "$fixture/libexec/versions" update

  [ "$status" -ne 0 ]
  [[ "$output" == *"no pins were updated"* ]]
  # The Git pins are written after the lookup, so an unnoticed failure would
  # show up here as a repo half-updated against an unverified channel.
  [ "$(grep '^PREZTO_REF=' "$fixture/config/versions.env")" = "PREZTO_REF=$PREZTO_REF" ]
  [ "$(grep '^ZSH_DEFER_REF=' "$fixture/config/versions.env")" = "ZSH_DEFER_REF=$ZSH_DEFER_REF" ]
}

@test "versions update keeps artifact bumps behind checksum review" {
  run rg -n 'checksum-reviewed manual update required' "$REPO_ROOT/libexec/versions"

  [ "$status" -eq 0 ]
}

@test "versions update leaves the Kubernetes channel operator-owned" {
  local fixture="$TEST_ROOT/fixture"
  # Copy whole directories rather than a hand-maintained file list: libexec/versions
  # sources siblings, and naming them individually makes an unrelated new
  # dependency fail this test for a reason that has nothing to do with the
  # Kubernetes channel.
  mkdir -p "$fixture"
  cp -R "$REPO_ROOT/libexec" "$fixture/libexec"
  cp -R "$REPO_ROOT/config" "$fixture/config"

  stub_command mise 'exit 0'
  stub_command make 'exit 0'
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *ls-remote*prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *ls-remote*zsh-defer*) printf '%s\tHEAD\n' '$ZSH_DEFER_REF' ;;
  *diff*) exit 0 ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*) printf 'v9.99.0\n' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run bash "$fixture/libexec/versions" update

  [ "$status" -eq 0 ]
  [ "$(grep '^KUBERNETES_CHANNEL=' "$fixture/config/versions.env")" = \
    "KUBERNETES_CHANNEL=$KUBERNETES_CHANNEL" ]
  [[ "$output" == *"operator-managed Kubernetes channel"* ]]
  [[ "$output" == *"current: $KUBERNETES_CHANNEL"* ]]
  [[ "$output" == *"upstream: v9.99"* ]]
}

@test "versions update writes no pins when a remote HEAD cannot be resolved" {
  local fixture="$TEST_ROOT/fixture"
  mkdir -p "$fixture"
  cp -R "$REPO_ROOT/libexec" "$fixture/libexec"
  cp -R "$REPO_ROOT/config" "$fixture/config"

  stub_command mise 'exit 0'
  stub_command make 'exit 0'
  # prezto resolves; zsh-defer answers with a ref-less error line, the shape a
  # renamed or unreachable remote takes. `git ls-remote | awk` reports awk's
  # status, so nothing about this is visible from the pipeline's exit code.
  cat >"$STUB_BIN/git" <<SCRIPT
#!/usr/bin/env bash
case "\$*" in
  *ls-remote*prezto*) printf '%s\tHEAD\n' '$PREZTO_REF' ;;
  *ls-remote*zsh-defer*)
    printf 'fatal: repository not found\n' >&2
    exit 128
    ;;
  *diff*) exit 0 ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/git"
  cat >"$STUB_BIN/curl" <<'SCRIPT'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in
  *dl.k8s.io*) printf 'v9.99.0\n' ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/curl"

  run bash "$fixture/libexec/versions" update

  [ "$status" -ne 0 ]
  [[ "$output" == *"no pins were updated"* ]]
  # Neither pin may move: PREZTO_REF resolved fine, but writing it alone leaves
  # versions.env half-advanced with ZSH_DEFER_REF blank.
  [ "$(grep '^PREZTO_REF=' "$fixture/config/versions.env")" = "PREZTO_REF=$PREZTO_REF" ]
  [ "$(grep '^ZSH_DEFER_REF=' "$fixture/config/versions.env")" = "ZSH_DEFER_REF=$ZSH_DEFER_REF" ]
}
