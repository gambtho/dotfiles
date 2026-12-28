# Pi configuration

This directory contains the repository-managed configuration for Pi and the standalone Copilot CLI bootstrap.

`make ai` and the full install bootstrap Copilot CLI to `~/.local/bin/copilot` with the official installer only when missing, on Linux and macOS. First installation requires the existing remote-installer opt-in (`ALLOW_REMOTE_INSTALLERS=1 make ai`) after reviewing the upstream script. Open a fresh terminal afterward so the managed shell PATH includes `~/.local/bin`. Later upgrades belong to the CLI (`copilot update`), not mise or VS Code; Pi authenticates independently.

## Provider and models

Pi connects directly to the GitHub Copilot subscription; no model proxy is required.

- Authenticate interactively with `/login` and choose **GitHub Copilot**.
- Select an enabled model with `/model`; Ctrl+S saves the highlighted model as the startup default.
- Keep OAuth credentials in `~/.pi/agent/auth.json`. Never commit or link that file.

### Review model routing

Repository review workflows use the private `libexec/review-model` helper included in
this repository. `claude`, `codex` and `pi` are optional route executables on `PATH`.
Authenticate only the routes you intend to use: `claude auth login`,
`codex login --device-auth`, and `pi auth login github-copilot`. A missing executable
or missing authentication falls through to the next eligible route. The helper never
creates credentials. Put one `.review-model.json` at the repository root:

```json
{"mode":"open-source"}
```

Supported modes are `open-source` and `microsoft`. If the file is absent, the mode
defaults to `microsoft`. If present, the file must be a JSON object with exactly one
property, `"mode"`, whose value is `open-source` or `microsoft`; malformed JSON, `{}`,
an extra property or another value is an error. For Git repositories, the helper reads this declaration from the merge-base with
`origin/HEAD`, not from the feature branch. If that trusted ref or its merge-base is
unavailable, it uses the Copilot-only `microsoft` default instead of reading `HEAD`.
Dirty, staged or untracked policy changes therefore cannot broaden provider access
before that policy lands. `--mode`
may assert the effective value; a different value is rejected before dispatch.
Open-source mode tries Claude Opus 5.5, Codex GPT-6.1 Sol, then Copilot Sol, Astra and MAI-Code-2.
Microsoft mode permits only the three Copilot routes. Here, “author” means the model
that produced the work under review. Use `gpt`, `claude`, `mai`, `gemini`, `grok` or
`human`. Aliases for `gpt` are `openai`, `sol`, `astra`, `gpt-6`, `gpt-6-astra` and
`gpt-6.1-sol`;
for `claude`, `opus`, `claude-opus-5.5` and `claude-opus-5-5`; for `mai`, `mai-code`
and `mai-code-2`. Every route in that family is removed before the first attempt.
`human` removes none. The argument accepts one author. For mixed-authored work, the
maintainer chooses the family responsible for the substantive changes before invoking
the helper; the helper does not determine primary authorship. Unknown authorship is an
error; do not guess. This repository uses the `open-source` declaration shown above.

| Order | Adapter | Provider | Model ID | Family | Cold-read |
|---|---|---|---|---|---|
| 1 | Claude | Anthropic | `claude-opus-5-5` | `claude` | no |
| 2 | Codex | OpenAI | `gpt-6.1-sol` | `gpt` | no |
| 3 | Pi | GitHub Copilot | `github-copilot/gpt-6.1-sol` | `gpt` | yes |
| 4 | Pi | GitHub Copilot | `github-copilot/gpt-6-astra` | `gpt` | yes |
| 5 | Pi | GitHub Copilot | `github-copilot/mai-code-2` | `mai` | yes |

Microsoft mode contains rows 3–5 only. The default profile is `review`. For `cold-read`,
eligible routes are the intersection of the selected mode, rows 3–5 and the routes left
after author-family exclusion. It applies no additional adapter-type rule.

The helper sends prompts on stdin, prefixes review prompts with a rule forbidding reads
outside the repository and credential access, and constrains each adapter to read-only
tools. Read-only is not an OS-level path sandbox: Pi and Codex can still read other local
files unless their instructions and provider behavior are respected. Do not use the
helper with an untrusted checkout when ambient files contain secrets. It falls forward only when a binary is absent or an adapter's structured terminal error
field reports unavailable, usage cap, rate limit, quota or missing authentication. Text in the
review body, tool output or unrelated stderr cannot trigger fallback. Sandbox denial,
cancellation, malformed output, unsupported flags, model mismatch or an ordinary
failure stops the review. Claude must return a successful terminal result with the
selected model, Codex must return a completed turn after exact model selection, and Pi
must end with `stopReason: "stop"` plus the selected provider/model. Otherwise the
helper exits as `review incomplete`; Copilot is the only provider used by Microsoft
mode. Every `review incomplete` run exits 70 with no `REVIEW_MODEL_RECORD`; this covers
empty eligibility, exhausted unavailable routes and hard stop failures. An existing body
file stays unchanged.

```sh
review_state="${XDG_STATE_HOME:-$HOME/.local/state}/review-model"
mkdir -p "$review_state"
chmod 700 "$review_state"
printf '%s\n' 'Review the intended change against the repository rules.' \
  >"$review_state/prompt.md"
libexec/review-model resolve --repo-root . --author-family mai
libexec/review-model run --repo-root . --author-family mai \
  --prompt-file "$review_state/prompt.md" --body-file "$review_state/body.md"
```

`resolve` performs no provider call and prints the remaining ordered routes as a JSON
array. `run` writes the review body only to `--body-file`, after a route completes; a
failed attempt leaves an existing body unchanged. Each adapter has a 600-second default
bound; `--timeout-seconds` changes it for one run. Its sole stdout line is a public-safe
metadata record such as:

```text
REVIEW_MODEL_RECORD={"author_family":"mai","complete":true,"evidence":"Claude terminal success with matching model","fallback_count":0,"family":"claude","mode":"open-source","model":"claude-opus-5-5","model_observed":true,"profile":"review","provider":"anthropic","route":"claude"}
```

Codex's current JSON output does not report an effective model. Its record names the
exact `--model` request and sets `model_observed` to `false`; Claude and Pi records set it
to `true` only after matching structured model evidence. When publicly reporting this helper's result, use only information contained in
`REVIEW_MODEL_RECORD`; never quote, paraphrase or summarize the private review body or
provider diagnostics. This does not restrict independently produced maintainer
commentary. `fallback_count` counts skipped missing binaries and unavailable/cap/auth-absent attempts; routes removed by mode,
profile or author-family filtering do not count. The body and provider diagnostics stay
private review evidence; don't publish them or quote them in public text. A cold-read
is the separate no-tools flow that checks how a fresh reader understands a document.
Use `--profile cold-read`: it applies the eligibility intersection above (all current
cold-read routes use Pi), replaces the system prompt, passes `--no-tools` to Pi, and
runs outside the checkout with repository skills, extensions, MCP and discovered
context disabled. The helper supplies the fresh-reader feedback questions; the prompt
file must contain the audience description and document text. Exclude private notes that state the
author's intended meaning, expected reader response or desired evaluation outcome;
those notes are the sealed intent.
Relative `--repo-root`, `--prompt-file` and `--body-file` paths are resolved from the
invoking shell before the adapter process changes directories. Other CLIs are not
substituted into that narrower contract. Both `resolve` and `run` accept the profile,
so this previews the same eligible set without contacting a provider:

```sh
libexec/review-model resolve --repo-root . --author-family human \
  --profile cold-read
```

### Machine-local MAI-Code-2 entries

Until Pi's native catalog includes them, hosts need machine-local `mai-code-2` and `mai-code-2-flash` entries under `providers.github-copilot.models` in `~/.pi/agent/models.json`. These owner-managed entries are not installed by `make ai` or versioned here; use verified model definitions, not edits to the generated `models-store.json` catalog. The `review` child uses `github-copilot/mai-code-2`, not Flash. Check `pi --list-models mai-code-2` and a throwaway subagent's actual resolved model before using the role. Start a fresh Pi session after adding entries if the running session's registry does not see them; an unavailable named-child model blocks that workflow rather than silently substituting a different family. The `review-model` helper follows the separate ordered fallback table above, including its route/model completion record.

### Astra override retirement

The tested Pi 1.1.0 catalog provides `github-copilot/gpt-6-astra` natively through `openai-responses` with a 1M context window. The old authored transport override is retired. On the first successful migration, the installer backs up runtime `models.json`, removes only the Copilot `gpt-6-astra` entry, and preserves other models, providers, and root metadata. It removes the file only if the result is empty. An owner-only `dotfiles-migrations.json` receipt prevents later deliberate overrides from being removed again. Invalid JSON, foreign links, and concurrent changes fail without claiming completion.

This migration does not read or rewrite the generated `models-store.json` catalog, credentials, or session history. Restore the matching receipt as well as model configuration during recovery; otherwise a retried migration could retire the restored override again.

## Capability stack

Generic runtime behavior comes from floating npm and Git declarations, reconciled by Pi's native package CLI. Normal installation may advance packages, including unreleased Git changes according to Pi's tracking/ref behavior. Resource filters remain repository-owned. Personal review and implementation workflows come from `gambtho/gambtho-skills`, pinned to a release tag (see [Skills package](#skills-package)).

| Capability | Implementation | Notes |
|---|---|---|
| Queue and steer messages during a response | `pi-queue-steer` | Adds streaming-time queue/steer behavior without a model-facing tool |
| Keyless search and local content extraction | `pi-web-access` | Routes search through Exa then DuckDuckGo and fetches through the local HTTP provider |
| Code-block actions and `/code run` | `code-actions` from `tmustier/pi-extensions` | Enables reviewed code actions; see the containment exception below |
| Diagnostics and preview/apply fixes | `@narumitw/pi-lsp` | Provides `lsp_diagnostics` and `lsp_fix`; mutating fixes remain worktree-guarded |
| Named child agents | `@gotgenes/pi-subagents` | One `subagent` call starts one agent; background calls return IDs for later polling |
| Allow/ask/deny policy | `@gotgenes/pi-permission-system` | Gates model-facing tools, paths, shell commands, and forwarded child requests |
| Main-session modes, handoff, BTW, and session query | filtered `pi-amplike` | Amp permissions, subagents, prompts, themes, and legacy web skills are not loaded |
| Structured development methods | `obra/superpowers` | Full package, including the session bootstrap and all 15 skills in the tested candidate |
| Security and performance checklists | filtered `addyosmani/agent-skills` | Only `security-and-hardening` and `performance-optimization`; its `using-agent-skills` router and commands are not loaded because they conflict with Superpowers routing |
| Long-running iterations | `pi-ralph-wiggum` | Used by the custom `overnight-improve` workflow |
| Model/context/cost UI | `pi-powerline-footer`, `usage-extension`, `session-recap` | Display and away recaps; the state/prompt bridges own lifecycle status rather than tab-title heuristics |
| Pi activity state | `ai/pi/extensions/pi-agent-state.ts`, `ai/pi/extensions/pi-prompt-state.ts` | Publish shared lifecycle and prompt state without a terminal transport |
| Rex activity state | `ai/pi/extensions/rex-agent-state.ts` | Emits working, blocked/question, blocked/permission, and done through OSC 7501 only in a Rex TTY |
| Lane Pi frame and bash environment | `ai/pi/extensions/lane-native-editor.ts` | Restores the native lane editor and removes Pi agent/session-directory variables from lane bash children without changing ordinary sessions |
| Worktree create/switch/remove UI | `@narumitw/pi-worktree` | Parent-only; uses normal Git worktrees and preserves the active conversation on switch |
| File selection, quotes and edit scope | `@narumitw/pi-files` | Parent-only; F8 or `/files` opens the picker without taking native copy shortcuts. Replaces the deprecated `pi-file-context` and still reads `pi-file-context.json`. An edit scope is off until you apply one; while active it also blocks shell, codemode and delegation, and `/files off` ends it |
| Personal prompts and skills | `gambtho/gambtho-skills` at its pinned tag | Unfiltered; the same tag is installed for Claude Code as a plugin |
| Native tool orchestration | Pi Codemode | Additive `+codemode`, mode `on`; ordinary tools remain available |
| Primary-checkout write enforcement | `ai/pi/extensions/worktree-guard.ts` | Covers built-in writes and mutating `lsp_fix` with rooted path resolution |

`make rex-pi-state-test` uses the installed `rex` CLI to start a disposable
server and check all four transitions through its API. It needs no Pi sign-in
and does not connect to the running worker server.

Interactive browser automation remains opt-in rather than a default dependency.

Pi reads `PI_CODING_AGENT_DIR` as its configuration root and `PI_CODING_AGENT_SESSION_DIR` as an optional session root. The lane-native extension replaces Bash with Pi's own tool definition in lane sessions and child agent sessions, using a spawn hook to remove both variables before the shell starts. Ordinary Pi sessions keep the native Bash definition and inherited values. This protects shell children, not Pi itself or other subprocess entry points.

A Pi session manager chooses its session directory at startup, so an extension cannot move a running session safely. The lane launcher owns per-lane persistence. It must set `--session-dir` or `PI_CODING_AGENT_SESSION_DIR` at launch and reuse the same outside-agent-root directory on restart. Use `<project-folder>/sessions/<lane-alias>/pi-sessions`, so a fresh unnamed session is still bound to its lane without treating arbitrary numeric directory names as lane identities.

## Named agents and routing

`ai/pi/config/modes.json` is the first-install/reset baseline for retained main-session modes. Gotgenes child routing is defined by five files under `ai/pi/agents/` (the four main-session modes remain unchanged):

| `subagent_type` | Model | Thinking | Use |
|---|---|---|---|
| `rush` | GitHub Copilot GPT-6 Luna | low | Bounded searches, inventories, and mechanical checks |
| `smart` | GitHub Copilot GPT-6.1 Sol | medium | Investigation and implementation subtasks; startup default |
| `inspector` | GitHub Copilot GPT-6.1 Sol | medium | Ordinary read-oriented review and routine specialist analysis |
| `deep` | GitHub Copilot GPT-6 Astra | high | Architecture, security, diagnosis, and broad analysis |
| `review` | GitHub Copilot MAI-Code-2 | high | Independent cross-family second opinions |

The named `review` child is separate from the retained main-session `review` mode, which still selects Claude Opus 5.5. Its existing chat compaction override is unchanged. Review workflows treat MAI as a distinct family: GPT/Gemini/Grok use the MAI `review` child; Claude/MAI use the GPT `deep` child. Always verify the resolved model's family, including explicit overrides.

Each `subagent` invocation supplies one self-contained `prompt`, a 3–5 word `description`, and a `subagent_type`. Parallel work uses sibling calls with `run_in_background: true`; record each returned ID and poll with `get_subagent_result({ agent_id, wait: false })`. An explicit `model` is reserved for a user request or deliberate cross-family review.

`rush`, `inspector`, `deep`, and `review` omit write/edit tools and allow routine inspection and verification silently. They inherit global rules rather than repeating them: later scopes win even over specific global denies. For Git they deny `*git *` except for listed reads, direct or with literal `git -C .`. Ordinary inspections such as `git diff HEAD -- README.md` and `git -C . log -3 --oneline` take arguments. Later denies exclude execution/output options and possible global ask/deny overlaps, including some inert search text and paths. Branch and config reads use exact forms. The security gate checks that each argument rule has covering denies and tests exact exceptions against the global evaluator. These are lexical tripwires, not a Git option parser or sandbox. Their explicit rules deny selected repository and remote mutations; other recognized risky operations follow the composed permission policy instead of an absolute read-only guarantee. `smart` otherwise inherits the permissive global attention policy. Every named child hard-denies Bash commands containing unresolved `$` expansion so a curated reader cannot hide a sensitive operand from path extraction. Children cannot recursively dispatch more children. Worktree and file-context UI packages are excluded from children; permission-system, worktree-guard, and the selected skills remain inherited. Full Superpowers is the process router; the filtered agent-skills router and commands are not loaded. The pinned `gambtho-skills` package provides prompts and skills, with no extensions; its README lists them.

### Exact runtime metadata queries

The parent and all five named children silently allow the following exact
`printenv` operands, with either `printenv` or `/usr/bin/printenv` as the command:

| Metadata | Exact operand strings |
|---|---|
| Pi model selection | `PI_PROVIDER`; `PI_MODEL`; `PI_REASONING_LEVEL`; `PI_PROVIDER PI_MODEL`; `PI_PROVIDER PI_MODEL PI_REASONING_LEVEL` |
| Pi configuration locations | `XDG_CONFIG_HOME PI_CODING_AGENT_DIR` |

These exceptions apply only to the listed operand strings. Bare environment
dumps, other variable names, and extra secret operands still require approval. Every child's blanket `*$*` denial
remains unchanged: variable-based queries and even literal regex/jq dollars can
still be denied. Use the reviewed literal query forms instead of weakening that
guard. An unset variable may make `printenv` exit 1 without a permission failure.

The slash-qualified `*/printenv*` ask rule matches each command's full text,
including operands, not just the executable name. A path such as `/tmp/printenv-fixture` can
therefore trigger it even in a command that does not invoke `printenv`. Avoid
that name in worktree paths; the exact metadata exceptions do not narrow this
catch-all rule.

### Context and turn budgets

The four exact chat model IDs are `github-copilot/gpt-6-luna`, `github-copilot/gpt-6.1-sol`, `github-copilot/gpt-6-astra`, and `github-copilot/claude-opus-5.5`. Each has a `650000` reserve / `60000` recent-token compaction override. Global fallback is `16384` / `20000`, so other models, including 200K/400K-context choices, do not inherit the large reserve. Selected SDK catalog and compaction behavior were checked without paid requests; catalog checks do not prove provider availability or response quality.

The fresh subagent baseline has a hard `defaultMaxTurns: 50` ceiling and `wrapUpTurns: 5`, warning five turns **before** that ceiling. This is not the old `graceTurns: 5` behavior, which allowed five turns **after** soft limit 50 (hard limit 55). In subagents 23.4, the deprecated `graceTurns` was ignored and the default wrap-up was two turns when `wrapUpTurns` was omitted. The installed inventory now reports subagents 27.0.0; recheck turn-budget behavior against the selected runtime after reconciliation. Normal `make ai` privately backs up and removes the ignored top-level `graceTurns` key to stop upstream warnings; `make ai-check` reports pending cleanup without writing. All other subagent settings are preserved: cleanup does not set `wrapUpTurns` or change the turn ceiling, and selective preference refresh does **not** migrate these turn knobs. Choose `wrapUpTurns` deliberately before starting a fresh session; do not assume an existing file acquired the new baseline.

Superpowers planning is a development process, not a read-only UI/security mode. The entire Shitty clipboard/memory/planner package and caffeinate are no longer selected. Old `--plan` and planning shortcuts are not part of this stack. User plans are untouched, not imported into a replacement planner. Package caches follow native Pi reconciliation. Start a fresh session after rollout rather than resuming legacy planning state.

## Permission and containment model

`ai/pi/config/permission-system.json` is a permissive attention and tripwire layer, not a sandbox:

- routine tools, unmatched parent Bash commands, non-destructive local Git subcommands, ordinary fetch/pull, read-only GitHub API calls, `lsp_fix`, ordinary `curl` GETs, and loopback HTTP probes are allowed; named lane sessions additionally use `lane-owned-operations` only when their session identity, linked worktree and `lane/<session-name>` branch agree. It proves a conventional own-branch push still reaches the exact effective origin URL captured when the lane session started; permits only an own-head PR create and current-branch PR edit; recognizes a fast-forward from the bound default branch, branch recreation from that base, known read-only shell wrappers and the installed `pr-closeout` snapshot script; and allows a plain switch to an existing non-default branch. A bounded deletion must resolve below the same lexical and canonical worktree boundary, a current-user-owned conventional root named exactly or prefixed by the full lane identity under `/tmp` or `~/lanes-test`, a numbered `/tmp/lanes-<lane-number>` root for that same lane, or an exact registered scratch root; bare lane numbers are intentionally not shared between projects. `rm`, `mkdir`, `uv venv`/`python -m venv`, and pip installs also allow only proven operations in those owned roots, with package sources limited canonically to the worktree or temp paths. `uv pip install` requires an explicit owned `--python` target or an active owned `VIRTUAL_ENV`; traversal, globs, symlink escapes, unknown options and outside write targets keep asking. A pre-tool lane guard also blocks recognizable PR merges (including help), REST or GraphQL merge operations, opaque file-backed GraphQL requests, and pushes—including `--dry-run` pushes—whose effective destination is not the lane branch before permission prompts or session approvals can authorize them; normal interactive sessions retain their existing merge ask. Allowlisted literal prefixes retain the inner command's decision: `CI`, `CI_*`, `TERM`, `NO_COLOR`, `FORCE_COLOR`, `TZ`, `LANG`, `LC_*` and `PAGER`, either directly or through `env`; other environment names keep asking. Proven `git -C` invocations inherit that same decision, while parsed Bash asks may return `allow_units` only for independently safe units in a fully understood `&&` or `;` chain. Trusted Pi extensions register external scratch roots with `registerLaneScratchRoot({ sessionId, sessionName, rexBlock, repoRoot }, root)`; registration verifies the linked lane worktree and current-user ownership, checks that the supplied IDs are nonempty, and canonicalizes the existing directory. It does not prove those IDs are live; the authorizer later matches the full active session, Rex block and worktree identity. The returned disposer removes only its own grant, so overlapping trusted registrations remain active until their final disposer runs. Missing targets, symlink escapes, substitutions, interpreters, force/history commands, forwarded requests and paths outside registered roots keep asking or denying, except that the lane merge guard blocks recognizable forbidden operations even in forwarded or wrapped commands;
- unknown extension tools and MCP targets, publishing outside the proven lane PR paths (`gh` PR/issue create or edit, explicit-PR edits, comments and mutations), network writes and downloads to files, external copies/moves/extraction, shared/global installs, non-fast-forward pulls, destructive Git state/history operations, PR merges and issue closure, recognizable remote shell/network commands, opaque inline interpreters and bounded destructive deletion through `rm`/`git rm` ask; ordinary non-forced worktree removal retains its existing policy;
- bounded lexical `curl` tripwires ask for `--data`, `--data-raw`, `--data-binary`, `--data-urlencode`, or separate-token `-d`; `--form`/`-F`; `--upload-file`/`-T`; explicit `POST`, `PUT`, `PATCH`, or `DELETE` through `--request`/`-X`; and recognized authorization, user, cookie, certificate, key, or netrc arguments; uppercase `Authorization:` and lowercase `authorization:` literals are covered, while arbitrary mixed-case header spellings, aliases, interpreters, generated arguments, attached short-option values, and semantically equivalent requests are outside that coverage;
- policy denies recognized credential and browser-profile path access, persistent Git config writes, Git options that execute subprocesses, catastrophic deletion, force operations, subprocess-capable search flags, and privilege escalation; worktree guard separately denies direct model-facing write, edit, and mutating LSP operations in primary checkouts;
- common reader/output commands containing unresolved `$` expansion and direct environment-dump commands ask, while named children hard-deny all unresolved shell-variable indirection; direct `NAME=value command` and `env NAME=value command` behave alike for the lane authorizer's allowlisted names, but use the direct form when a different prefix must remain visibly inspectable;
- optional metadata inspection allows only the literal queries listed under [Exact runtime metadata queries](#exact-runtime-metadata-queries), with bare or `/usr/bin/printenv`; it is not a startup requirement or permission to add secret operands/dump the environment;
- the parent allows twenty literal Git HEAD queries: bare and `/usr/bin/git ls-remote https://github.com/OWNER/REPO.git HEAD` for the ten repositories explicitly listed in the policy. Other Git remote queries still ask. Read-oriented children retain their Git-query deny and use existing `gh api` read permissions: query `.default_branch`, then the verified literal branch ref. API mutation flags still ask; selected destructive/DELETE operations and child variable indirection remain denied;
- only the canonical `~/.dotfiles/config/versions.env` dependency inventory has a narrow read exception, after operator verification; writes stay denied and worktree copies remain denied unless explicitly authorized for that exact temporary file;
- external-directory read and write catch-alls allow ambiguous external paths to avoid false prompts; explicit protected-path denies remain later tripwires, not containment;
- Auto-approval is off by default. It answers eligible asks at the deciding session, not policy denies. Changes to live policy, agent definitions and forwarding state, and relaxed Pi launches require a human even with auto-approval. An operation of unknown write effect (including a Git diff against live policy) can trigger this protection.

### Important containment boundaries

Parent and child Bash processes are not OS-contained. They retain the invoking user's ambient filesystem, environment, network, and subprocess authority. Path and command rules reduce accidental access and route attention; they do not contain hostile or interpreter-generated behavior.

Gotgenes children inherit permission-system and worktree-guard, with restrictive agent policy and complete tool allowlists providing additional controls. Named children deny unresolved variable indirection, while common parent reader commands ask; neither parent nor child Bash is a safe execution boundary for untrusted commands. The lane authorizer rejects forwarded requests for allow decisions because it cannot prove a child's execution cwd, while the pre-tool lane merge guard still blocks recognizable merges in that forwarded path. Its canonical path check is still a pre-execution attention boundary: a same-user process could replace an ancestor between authorization and the later `rm` process. That is an OS-sandbox/race boundary, not a guarantee this permission layer can provide. Path rules do not recursively constrain operations performed inside an allowed shell command or extension:

- Codemode scripts run in QuickJS without direct Node/filesystem/network APIs. Nested `tools.*` calls pass through actual tool-call permissions and the worktree guard, including forwarded child decisions. This does not mediate every capability: `models.classify()` and `models.generateImages()` use session credential/model authority separately, may incur cost, and are not nested tool calls. Extension-internal model/network APIs likewise retain ambient authority.
- `/code run` executes through extension-internal `pi.exec()`.
- LSP server subprocesses are extension-internal. Permission-system still gates the model-facing LSP call, and worktree-guard blocks a mutating fix targeting a primary checkout.
- `pi-web-access network calls` are extension-internal. The tracked config disables cookie use, remote hosted fetch providers, clone/media/image features, environment proxy trust, and SSRF range exceptions.

Do not put secrets in the agent environment, run Pi against untrusted code, enable unattended approvals or unrestricted mode for interactive work, or describe these controls as a security boundary. Keep extension selection and installed compatibility under review.

### Staging the coordinator file policy

`ai/pi/coordinator/guard.ts` is a standalone library, not a Pi extension that
loads on startup. The installer does not copy or load it, and worker policy is
unchanged. For a coordinator deployment, stage the unmodified module from a
reviewed commit and the reviewed `lane-coordinator` skill bundle (including its
references) in the locations required by the trusted launcher. Pin and verify
the module and skill before loading them. Any skill tree exposed to the model's
file tools must be outside protected runtime directories.

Version 1 requires Linux procfs for directory-relative file access. The launcher
supplies canonical roots and protected paths; do not derive these from the
model, its current directory or worker metadata. The tools read text from the
approved roots and write only named Markdown/text data files or Markdown/text
files beneath approved, pre-created draft directories. They do not create
parent directories. The launcher must disable built-in tools, shell input and
unreviewed resource discovery, and refuse to start if it cannot verify the
active tool set. The library does not isolate other code running as the same
user.

## Deliberate efficiency preferences

Fresh installs enable Pi-native `showCacheMissNotices`, footer
`powerline.queue.compactPromptMode: "native"`, and
`powerline.cache_read.format: "both"`. The installed footer's default preset already
includes cache reads; formatting does not add a segment to custom/minimal layouts,
replace a layout or override `disabledSegments`. Cache figures depend on provider
reporting and are not measured performance guarantees.

This deliberately changes `/compact <text>`: text becomes Pi's custom compaction
instructions, not Powerline's next-prompt-after-success shorthand. Messages typed
during compaction use Pi's native queue and are delivered when compaction ends,
**including after failure**; Powerline's default `"queue"` mode holds them for its
post-compaction flow. This is an accepted behavior change, not merely a display
preference. Keep `"queue"` instead if success-only deferred prompting is desired.

Normal `make ai` preserves these runtime preferences. To apply only those three
approved paths on an existing host, integrate the changes into the canonical
checkout, stop Pi, then use this separate opt-in (not the older model refresh):

```bash
PI_AI_APPLY_EFFICIENCY_PREFERENCES=1 make ai-check
PI_AI_APPLY_EFFICIENCY_PREFERENCES=1 make ai
```

This privately backs up and merges nested keys, preserving other footer settings,
legacy string presets, compaction budgets and unrelated preferences. Malformed
footer objects or detected concurrent changes refuse publication. Reconciliation
still runs native extension updates, so record the installed graph and rerun the
compatibility gates before starting a fresh session. Neither this opt-in, normal
reconciliation nor selective refresh changes `wrapUpTurns` or turn/concurrency
ceilings. To choose five wrap-up turns globally, separately back up the stopped
runtime's `subagents.json` and set only `wrapUpTurns: 5` deliberately. Keep project
`.pi/subagents.json` sparse: duplicated exclusion arrays replace global arrays and
can mask later global updates. Preserve intentional local differences; do not
version a private project snapshot or reset every project automatically.

Keep session recap, but start it explicitly with the lightweight model when desired:

```bash
pi --recap-model github-copilot/gpt-6-luna
```

Installed recap automatically prefers old GPT-5.6 Luna only for an active GPT model
when its provider's available catalog contains that model; otherwise it uses the
active model (Anthropic has a separate preference). The flag is per launch, not a
persistent setting. An unknown/malformed override silently falls back; a found
model without usable authentication produces no recap rather than falling back.
No package-cache patch, shell wrapper or invented persistent JSON key is used.
Recap's standalone model calls retain ambient provider authority, not tool-call
permission containment. Selection/auth paths have a no-paid-provider
characterization test (skipped when no recap root is selected; an incomplete
explicit selection still fails):

```bash
PI_TEST_HOST_ROOT=/path/to/selected/pi-coding-agent \
PI_TEST_RECAP_ROOT=/path/to/selected/session-recap \
node --test tests/pi_recap_runtime.test.mjs
```

### LSP readiness

Mise manages Biome 2.5.15, Ty 0.0.89, Bash Language Server 5.8.1 and YAML Language
Server 2.0.0 alongside Ruff. npm lifecycle scripts stay disabled. Pi-lsp's default
adapters use `biome lsp-proxy`, `ty server`, `ruff server`,
`bash-language-server start`, and `yaml-language-server --stdio`; no replacement
server map is necessary. These provide intermediate diagnostics, not a substitute
for repository type/lint/test commands. Report missing/skipped routes as unchecked.

`tests/pi_lsp_readiness.test.mjs` is an opt-in installed-server exercise: explicitly
select the SDK/LSP roots and `PI_TEST_LSP_FIXTURE`, an owned `/tmp/pi-lsp-fixture-*`
root. HOME, agent configuration, caches, test workspaces and subprocess-local server
PATH must stay under that fixture (host Node/Python/Ruff are read-only prerequisites).
With no fixture selector it reports a skip, not a clean readiness result; an
incomplete selected fixture fails. Stage exact npm packages with `--ignore-scripts` and Ty as a pinned binary wheel in
a fixture venv; no host mise install/reshim, credentials or intentional schema/URL
fetching. The test downloads nothing and checks actual nonempty diagnostics for
invalid TS/Python/shell/YAML. This is fixture isolation, not an OS sandbox; host
readiness and interactive behavior still need stopped-session rollout verification.

## Private project knowledge across machines

Private repository review profiles and verified PR learnings can live in a separate
private GitHub repository. Its identity is machine-local, never an authored public
baseline. Git and `gh` must already be installed and authenticated for that repository.

After stopping Pi, opt in once on each computer from this dotfiles checkout:

```bash
DOTFILES_AGENT_KNOWLEDGE_REPO=OWNER/REPO make agent-knowledge
```

This validates private visibility and records the binding in
`${XDG_CONFIG_HOME:-~/.config}/dotfiles/agent-knowledge.json` (0600).
It prepares `${XDG_DATA_HOME:-~/.local/share}/agent-knowledge.git` and uses a regular
linked worktree at `~/.pi/pr-reviews` (0700), not a symlink or primary checkout.
The path deliberately does not follow `PI_CODING_AGENT_DIR`: profile readers use
`~/.pi/pr-reviews` independently. Authentication stays with the existing credential
manager and intentional `gh` identity shim; explicit `GH_CONFIG_DIR` is respected.

**`dot-install` and `dot-update` run the same idempotent ensure phase.** Missing safe
storage is provisioned; existing notes/history are not refreshed or rewritten. An
unconfigured computer skips without network access. A configured computer reports
pending, offline, behind or unsafe state as an optional-phase warning, while other
provisioning continues. Direct Make targets propagate nonzero attention status.
Normal full install/update still requires stopped Pi because it changes other linked
resources and packages. `make ai` reconciles Pi and bootstraps the standalone Copilot CLI, but does not run the agent-knowledge ensure phase.

| Action | Behavior |
|---|---|
| `make agent-knowledge` | Same ensure operation as install/update; no implicit migration or pull |
| `make agent-knowledge-check` | Read-only readiness check; no filesystem changes |
| `make agent-knowledge-adopt` | Explicit stopped-Pi legacy-store migration |
| `make agent-knowledge-sync` | Explicit stopped-Pi fast-forward and verified pending publication |

A populated existing store is preserved until explicit adoption. Adoption refuses
differing or local-only curated review/learning/config/source/alias records so they
can be imported/merged deliberately first. It archives the complete old root as a
private `pr-reviews.pre-git-*` sibling, then moves the existing cached branch worktree
or prepares one. It never checks out the same branch twice. On a detected migration failure it restores
the old root and worktree location/registration. Archives are retained, not pruned;
local-only research and workflow ledgers remain local. Follow their archived paths
when a profile references supporting material that is not versioned. Rename aliases
must be explicitly verified; folder names alone are not identity evidence.

### Profile workflow and retained helper capabilities

Reviewers now return candidates; only the coordinator writes profiles and commits/pushes
with plain Git in the existing private checkout. Existing private-store sync stays.
Standalone polish and batch review do not become writers. Plain Git does not inherit
the helper's CAS, backup, lock or pending-receipt guarantees. No installer or helper
implementation is removed by this workflow change.

The retained private publication helper, when invoked in configured active mode,
automatically commits/pushes only verified `OWNER/REPO/review.md` and `learnings.md`
updates. It is not a required reviewer step. It
checks effective Git fetch/push destinations (including URL rewriting and alternate
push URLs) and private visibility, pushes only the owned commit to the bound branch,
and does not bypass hooks. Repository lock precedes the per-store CAS lock. No
snapshot/read operation pushes; active publication never checks out remote changes.
GitHub metadata checks use the knowledge checkout's account context, not the product
repository's identity.

Offline or remote-ahead updates remain saved locally and **uncommitted**, with
owner-private pending state under `${XDG_STATE_HOME:-~/.local/state}/dotfiles/agent-knowledge`.
Exit 5 means attention is needed, not remotely backed up; publication JSON distinguishes
local saved from pushed. Run the indicated explicit sync after stopping Pi. Fast-forward
may preserve pending edits to unrelated files; same-file collisions or divergent
committed histories require reconciliation. A failed push retains its authorized
commit receipt for safe retry; manual edits/commits and unrelated staged files are
never swept into publication. No force, reset, stash or automatic Markdown merge.

Set the machine-local binding's `auto_publish` to `false` to keep publication local.
The same ensure operation will not overwrite that preference or retarget the store.
Broader curated files need deliberate commits; automatic publication excludes reports,
configs, aliases, imported checklists, backups and locks. Common credential-pattern
checks are a precaution, not a complete secret scanner: private Git is not secret
storage. Never commit auth, sessions, raw logs or Superpowers workflow artifacts.

## Worktree policy

Use the `using-git-worktrees` skill to create or reuse linked worktrees before repository writes. The custom guard blocks direct `write` and `edit` calls targeting a primary checkout and checks mutating `lsp_fix` paths. Its LSP resolver uses the process working directory; installed pi-lsp 0.49.15's changelog records that default and relative roots resolve against the active session working directory (0.49.10). Do not assume these bases remain equivalent after a session/worktree switch. Explicit absolute LSP roots avoid that particular ambiguity, but relative-root enforcement and the registered permission extractor need current-runtime verification before relying on them.

The guard cannot classify arbitrary extension-internal execution. Do not bypass it through shell redirection, generators, `/code run`, or another mutating extension. Repositories listed in `~/.pi/worktree-guard-allow` and the explicit `PI_WORKTREE_GUARD=off` switch are deliberate operator exceptions.

## Managed layout and mutable ownership

```text
ai/
  README.md
  agy/
    config/
      settings.json
    hooks/
      permission-guard.py
    install.sh
  pi/
    AGENTS.md
    settings.json
    keybindings.json
    agents/{rush,smart,inspector,deep,review}.md
    config/
      modes.json
      permission-system.json
      subagents.json
      file-context.json
      web-search.json
    extensions/
      pi-agent-state.ts
      pi-prompt-state.ts
      rex-agent-state.ts
      lane-native-editor.ts
      lane-native-editor-core.ts # shared helper, imported by the two lane extensions
      lane-permissions.ts
      worktree-guard.ts
    install.sh
    migrate-security-stack.sh
    migrate-runtime-config.sh
  claude/
    install.sh
  copilot/
    install.sh
```

Immutable guidance, keybindings, named agents, and the six authored extensions are individual links. The installer owns these **six mutable runtime files** as regular machine-local files:

| Tracked baseline | Runtime destination | Routine install behavior |
|---|---|---|
| `ai/pi/settings.json` | `~/.pi/agent/settings.json` | owns `.packages` and `.selfUpdateCommand`; preserves other runtime keys |
| `ai/pi/config/modes.json` | `~/.pi/agent/modes.json` | installs when missing; preserves drift |
| `ai/pi/config/permission-system.json` | `~/.pi/agent/extensions/pi-permission-system/config.json` | repository-owned permission map and permission-review logging are republished on `make ai`; valid runtime `debugLog` is preserved; normal publication refuses active legacy YOLO |
| `ai/pi/config/subagents.json` | `~/.pi/agent/subagents.json` | installs when missing; removes ignored top-level `graceTurns`; preserves turn/concurrency preferences; normalizes exact owned child exclusions |
| `ai/pi/config/file-context.json` | `~/.pi/agent/pi-file-context.json` | installs when missing; preserves custom shortcuts; explicit refresh changes only the known old Ctrl+Shift+X to F8 |
| `ai/pi/config/web-search.json` | `$PI_CODING_AGENT_DIR/web-search.json`, `$XDG_CONFIG_HOME/pi/web-search.json`, or `~/.pi/web-search.json` | installs when missing; preserves drift |

Use `/permission-system:settings` and `/subagents:settings` for intentional machine-local changes. Permission settings and saved rules can now live in global or trusted project `config.local.json` files. Those overrides survive `make ai` and may change effective permissions or logging. Review them separately. The managed `config.json` keeps `debugLog` but restores the tracked permission map and `permissionReviewLog` for weekly reporting. To back up differing files and reset the other runtime-owned mutable baselines explicitly:

```bash
PI_AI_RESET_MUTABLE_CONFIG=1 make ai
```

`PI_AI_RESET_MUTABLE_CONFIG=1` preserves permission-system `debugLog` and drops inactive legacy `yoloMode`, but authoritative reconciliation restores the repository-owned `permissionReviewLog` setting. During normal authoritative reconciliation, the same active-YOLO refusal applies with or without reset. Authentication, sessions, trust decisions, upstream-generated model catalogs, package caches, permission logs, grants, and runtime credentials remain machine-local and untracked. Runtime `models.json` is user-owned except for the one-time Astra retirement described above.

For selective preference refresh rather than a full reset, stop Pi and use `PI_AI_REFRESH_PREFERENCES=1` with `make ai`. It advances only known old Copilot role/startup IDs, moves the known old large global compaction values into missing selected-model overrides with safe global fallbacks, adds Codemode without replacing other tools/settings, sets its mode to `on`, and changes only the old file-context copy-key shortcut to F8. Other preferences, custom role choices, existing model overrides, and unrelated config fields survive. It does not translate `graceTurns` into `wrapUpTurns` or change `wrapUpTurns`, concurrency, or custom turn budgets; removal of the ignored `graceTurns` key is part of normal reconciliation, independent of this flag. F8 leaves native message copy on Ctrl+Shift+X and editor copy on Ctrl+C; no replacement clipboard extension is loaded.

When retiring a legacy `pi-sandbox` installation, the installer backs up and resets the permission policy to the tracked non-YOLO, unmatched-Bash-allows baseline before removing the package declaration. It removes the retired `pi-sandbox` child exclusion after native package reconciliation and installed-runtime validation. This transitional retirement path is the only exception to normal authoritative publication: it refuses active legacy YOLO like normal publication, but publishes the tracked baseline before the package schema is available so a permission layer remains present while the old containment package is retired. Normal reconciliation refuses active YOLO and validates the candidate against the exact installed schema before publication. A previous `~/.pi/agent/sandbox.json` and cached package checkout are preserved as inactive machine-local state; neither is loaded once the package source is absent from `settings.json`. They may be deleted manually after restarting Pi if rollback is not needed.

## Installation and rollout

Pi permission validation requires Python 3 with the `jsonschema` module. The composed Linux/WSL APT manifests install `python3-jsonschema`; mise-managed Python installations, including the macOS path, receive `jsonschema` through `languages/python/default-python-packages.symlink`. The manifests also install `ripgrep` for Pi search workflows. Pi does not install or require an OS sandbox runtime.

Preview without mutation:

```bash
make ai-check
```

Stop all Pi sessions before changing links/resources, including ordinary reconciliation. Apply from the canonical checkout:

```bash
make ai
```

The installer refuses a production-agent-dir apply—including one reached through a resolved path alias—when invoked from a different linked implementation worktree while the canonical checkout exists. Before integration, use an **isolated pre-integration smoke** with an absolute temporary `PI_CODING_AGENT_DIR`, separate HOME and XDG paths, and `DOTFILES` pointed at the reviewed checkout. Package installation and the installed-runtime gate pipeline do not require Copilot authentication. An agent command must not read or copy production `auth.json`; defer interactive model-facing smoke to canonical rollout unless the operator provisions isolated credentials outside the agent command. Canonical integration and rollout need separate authorization; do not apply from an implementation worktree or a running production Pi session.

### Native package convergence

`make ai` (or `bash ai/pi/install.sh`) validates arguments, the canonical source and owned destinations, installs or reuses managed Pi, performs positively identified legacy cleanup, and reconciles declarations. It then runs exactly one native `pi update --extensions --no-approve` with the selected agent directory from a private empty cwd. Project packages remain unapproved. The selected installed permission schema and evaluator must pass before authoritative policy and authored resources are published. The legacy sandbox reset remains the narrow pre-schema exception described above.

Packages may advance during ordinary installation. Pi owns npm installation, Git tracking/ref behavior, dependency locks and cache reconciliation; cached files may be replaced. There is no repository package-health manager, exact tested-graph promotion, custom default-branch tracking or automatic package recovery. Missing or incompatible permission artifacts fail nonzero with native `pi install npm:@gotgenes/pi-permission-system` repair advice. Never weaken a schema gate to make a new package compatible.

Pi installs or upgrades through its official managed installer using `PI_VERSION` from `config/versions.env`. A newer managed Pi is kept with a warning. The managed `selfUpdateCommand` tells `pi update` to use the dotfiles pin instead of replacing the host; `pi update --extensions` still works independently.

For standalone package updates, stop Pi sessions and use the supported native interface:

```bash
pi update --extensions --no-approve
```

This updates extensions, not Pi itself. Stop-session guidance is an operator responsibility, not automatic process detection. `--check` reports convergence without running package commands, downloading, generating settings locks or writing configuration. Normal apply and native package updates are **not atomic**: a failure can leave partial package/configuration changes. Per-file private configuration backups remain; they are not package rollback orchestration.

Before starting a fresh session, inspect declarations, preserved custom settings, Astra retirement/receipt, deliberately chosen turn knobs, model/compaction/Codemode preferences and F8. Selective refresh does not guarantee every existing preference matches a fresh baseline. Repeat installed schema/evaluator and relevant runtime verification after an update; isolated evidence does not guarantee an identical production package graph or provider availability.

Settings publication coordinates with the selected Pi runtime's `proper-lockfile`
4 protocol. Both package reconciliation and selective settings migrations stage
validated content, acquire the native settings-path lock, recheck the snapshot
(including bytes and inode), then atomically rename while holding that lock. Busy,
stale or incompatible-lock failures refuse publication without an unlocked fallback.
An owned legacy link is replaced, never unlinked first or written through to the
repository target. Dry-run does not acquire locks. Settings locks do not protect
against editors/extensions ignoring the protocol. Native first-file creation reads
absence before locking, so bootstrap remains offline-only; this does not make live
installation supported. Other configuration files retain their existing protection.
Selective refresh can still publish modes before settings fails: it is not a
multi-file transaction; preserve backups and rerun after resolving contention.

Permission publication uses best-effort compare-before-publish: it checks the runtime file identity before backup and again after backup immediately before the atomic rename. Because the permission-system UI writer shares no lock with the installer, an unavoidable race remains between the final check and rename; the extra check narrows but cannot eliminate it.

The migration converts the old whole-extension link to a real directory, preserves unrelated extension entries, and publishes the six authored links. It removes only exact managed Amp settings links and only the `.permissions` key from valid Amp state. The exact legacy Brave `brave-search` directory is moved intact below `disabled-skills`; sibling skills, mismatches, and collisions are preserved.

For an older installation, see [removing retired Herdr artifacts](../docs/guides/retired-herdr.md).

## Unattended operation

Before `overnight-improve`:

1. Work in a clean linked worktree.
2. Verify auto-approval and unrestricted mode are off. No managed job opts in.
3. Run a representative build/test gate and resolve every permission denial before leaving the workflow unattended.
4. Treat any permission denial or prompt timeout as blocked.
5. Review any blocked requests with a human. Headless operation alone never grants approval.

Do not substitute unrestricted mode: it can override denies. Parent and child commands are not OS-contained; direct write/edit and mutating LSP calls remain worktree-guarded, but approved Bash commands can mutate a primary checkout. Use unattended mode only for reviewed code and commands.

## Validation

Repository structure/check-mode checks do not fetch extension packages:

```bash
make validate
make ai-check
```

`make check` runs shell syntax, ShellCheck/shfmt, all Bats suites, Python tests, and AI validation. Installer/migration fixtures require the selected Pi 1.1+ public SDK (and its bundled Jiti) through `PI_TEST_HOST_ROOT` or an available `pi` executable; they do not download one automatically. Full checks also need a current Neovim for the existing `vim.system()`-based tree-sitter guard tests. Keep Git's global config fixture-owned under the isolated HOME, not an unwritable `/dev/null` override. Use an independent HOME/XDG/cache environment and remove shared candidate `PI_CODING_AGENT_DIR`, `DOTFILES`, and candidate `PI_TEST_*` selections before Bats/full checks. Fixtures must own their writable SDK/package roots; the original host SDK is a read-only prerequisite, not a fixture destination.

`make pi-runtime-test` is separate from `make check`. It requires the four explicitly selected `PI_TEST_HOST_ROOT`, `PI_TEST_PERMISSION_ROOT`, `PI_TEST_SUBAGENTS_ROOT`, and `PI_TEST_LSP_ROOT` roots. CI provisions current candidates and records their identities in four parallel legs that together run `make check`, the installed schema/evaluator (`make pi-security-gate`), and the native gate; the `validate` job passes only when every leg passes. The gate includes stock CLI missing npm/Git convergence and one bounded public-SDK resource-filter/pinned-skills/retired-source proof with isolated transport and allowlisted environments; it does not modify the selected SDK or shared package graph.

The last explicitly characterized Pi 1.3.0 graph exercises real Codemode nested tool calls, all five named child sessions, permission forwarding, inherited worktree enforcement, and current-layout fail-closed behavior; the separately pinned host version still requires the current-runtime gates above. Optional runtime probes use the public interactive frontend and actual upstream F8 picker/worktree commands with deterministic provider, terminal-transport and user-dialog boundaries. They verify file quote delivery, active branch entry/history preservation, cwd/service rebinding, primary-write denial and linked/switched relative writes, current/main exclusion, dirty-removal refusal before confirmation, and clean removal only after Yes (No preserves it; branch survives). This is native SDK/extension behavior, not paid model, human TTY or OS clipboard certification. macOS/Windows live behavior remains untested. Caffeinate 0.49.11 failed actual WSL default inhibition (systemd denied; ScreenSaver D-Bus service absent) and was removed by operator decision; that is not a supported-platform pass or a backend adaptation.

Use configured `lsp_diagnostics` for authored TypeScript when available; report missing server commands/configuration and install or change them only with operator approval. Standalone strict types and repository checks remain authoritative, not a substitute for unrun LSP diagnostics.

After isolated or production package installation, validate the tracked policy candidate against the selected installed permission schema and evaluator. This command does not validate whichever config is currently active in a running Pi session. Select isolated smoke roots explicitly, for example:

```bash
SMOKE_AGENT_DIR=/absolute/path/to/smoke-home/.pi/agent
SMOKE_PI_PACKAGE_ROOT=/absolute/path/to/selected/pi-coding-agent
libexec/validate-pi-security-runtime \
  --package-root "$SMOKE_AGENT_DIR/npm/node_modules/@gotgenes/pi-permission-system" \
  --pi-package-root "$SMOKE_PI_PACKAGE_ROOT"
```

For the normal installed roots, putting the intended `pi` first on `PATH` and setting `PI_CODING_AGENT_DIR` selects the same two dependencies implicitly.

### Routine lane checksums and Windows desktop actions

In an owned lane worktree, the Bash authorizer can waive `xargs` prompts for trusted system readers: `sha256sum`, `shasum -a 256`, `md5sum`, `ls`, `wc`, `stat`, `file`, `head`, `cat`, `grep`, and `rg`. For example, `find build -type f -print0 | xargs -0 -r sha256sum` passes filenames as data. Other pipeline producers, replacement mode (`-I`/`-i`), missing or unlisted programs, `rg` configurations or options that can run helpers, and `find -exec`/`-delete` do not get the exception.

On WSL, `make ai` links the checked-in `libexec/ui-drive` to the Pi agent's `bin/ui-drive`. Lanes should call the **absolute installed path**, for example `"$HOME/.pi/agent/bin/ui-drive" screenshot review.png --window 'Untitled - Notepad'` (use the configured `PI_CODING_AGENT_DIR` if different). Bare `ui-drive` asks because it might resolve to a different program on `PATH`. The driver also supports `list-windows`, `focus <title>`, `click <x> <y> [--window <title>]`, `type <text> [--window <title>]`, and `key <combo>` (for example, `Ctrl+A`). Window titles are full titles from `list-windows`; clicks use physical desktop pixels, or pixels relative to the named window. Screenshots create a new PNG and do not overwrite files. The driver needs WSL interop, an unlocked Windows desktop, and Windows PowerShell at `/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe`. It does not search `PATH` or use a configurable system-drive mount, and refuses symlinked or writable components of the executable path. Windows can refuse focus or input to elevated apps, and some apps do not support window capture. The driver passes data to fixed PowerShell code; inline `python3 -c` and manual `powershell.exe -EncodedCommand` still ask.

### Weekly permission report

After merging a Pi configuration change, stop Pi on each worker and run `make ai` from the canonical checkout. It sets the permission package's `permissionReviewLog` Boolean to `true`; later reconciliations restore that repository-owned value. No separate toggle is needed on a reconciled worker.

The package writes `${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions/pi-permission-system/logs/pi-permission-system-permission-review.jsonl`. It creates the log directory and file owner-only (`0700` and `0600` on POSIX hosts).

On each worker, run the weekly report from that worker's checkout while its Pi is stopped or otherwise idle. Each invocation reads only that worker's local log:

```bash
make pi-permission-report
```

The installed package has no time-based retention setting, so the report enforces a seven-day window. It atomically replaces the log with recent rows, removes expired or malformed rows, and restores mode `0600`. The report detects many concurrent changes, leaves the file unchanged, and prints a retention warning when that happens; rerun after Pi becomes idle. There is no shared writer lock: a process can still append between the final check and atomic replacement. Run this report with Pi stopped when retention matters; do not interpret a warning-free result from an active session as a concurrency guarantee. A run with a warning still shows recent shape counts, but retention is incomplete.

Each output row groups matching permission prompts by the tool surface, current configured action, and configured wildcard rule. For example:

```text
-    2  tool=bash rule=current:ask pattern=git push*  [user=2]
```

Here the leading `2` is the number of matching prompts, `bash` is the tool surface, `current:ask` is the action in the current configuration (not a historical claim), `git push*` is the configured wildcard, and `user=2` is the recorded final outcome. This is a command shape, not a command. The report never prints command, path, target, tool-input, session, or forwarding payload values. Unrecognized rules and patterns are shown as unavailable or redacted. A missing log or disabled logging is reported as unknown—not as zero prompts. Treat these files as sensitive: structured redaction is not secret detection, so keep the underlying log local and never copy or publish it.

### Live permission-policy smoke checklist

Status: **not yet recorded as run**. After the operator provisions authentication outside
agent-issued commands, use canonical Pi with the selected packages and real main/named-agent
sessions, without auto-approval or unrestricted mode. Confirm these routine calls complete without approval:

- [ ] Main: run a referenced skill script with `node`.
- [ ] Main: read Pi metadata with `jq`.
- [ ] Main: run `git diff` against an external file outside the protected roots.
- [ ] `deep`: inspect a file with `nl`.
- [ ] `deep`: run `make ai-check`.
- [ ] `deep`: run `bash libexec/validate-ai`.
- [ ] Main: make an ordinary `curl` GET.
- [ ] Confirm the [permission-policy tripwire matrix](pi/permissive-permission-policy-design.md#full-gate-pipeline-tests)
  still produces its expected prompts/denials; decline approvals and avoid real destructive effects.
- [ ] Record results and the deciding surface/rule for unexpected prompts; investigate before adding exceptions.

## Configuration backups

Stop Pi before restoring configuration. Preserve failure output and the private per-file backups printed by the installer. Restore only the matching owned configuration and, for Astra retirement, the matching migration receipt. Keep the real extensions directory and unrelated user files intact. Repair packages separately using Pi's supported install commands, then validate the installed policy/schema/evaluator and relevant runtime behavior before starting a fresh session.

Permission and migration publication use compare-before-publish guards and per-file atomic replacement, not a shared transaction/lock with runtime writers. Restore order matters, particularly the Astra receipt; stop on partial failures rather than treating backups as automatic rollback.

## Permission policy recovery

**Restore only the policy file.** Stop Pi and restore the exact permission-config backup printed by the publishing installer (a sibling of `~/.pi/agent/extensions/pi-permission-system/config.json` named `config.json.backup...`). Confirm the restored config has no active legacy `yoloMode`, preserve the permission directory's `0700` mode and config file's `0644` mode, and validate it against the installed evaluator before restarting Pi. If publication reported no backup, the installed policy was already identical or no prior runtime policy existed. The next `make ai` republishes the tracked policy unless you revert or amend it first.

**Roll back the 43 → 58 upgrade.** Restoring a file and restarting leaves evaluator 58 and the new reader definitions in place. To recover the earlier behavior:

1. Stop Pi. Revert the upgrade as a unit: restore the `@gotgenes/pi-permission-system@43.0.0` pin in `ai/pi/settings.json` together with the previous package declarations, tracked permission policy, agent definitions, installer and matching validation code.
2. Run `make ai` from the canonical checkout with those changes applied. A repository revert alone does not reconcile installed packages and configuration.
3. Verify the installed evaluator is 43.0.0 and run `make pi-security-gate` against the restored policy and agents before restarting Pi. If reconciliation or validation fails, keep Pi stopped.

## Historical security-stack rollback

This older procedure is for reverting the original Amp-to-gotgenes rollout, not recovering a current floating-extension update or rolling back the permission guard upgrade.

The broader original security-stack rollback is coupled and non-YOLO. Choose the last commit before that rollout as `PRE_ROLLOUT`, revert the rollout commits, and **do not run the reverted old installer**, because it would recreate the whole-directory extension link.

1. Extract the reverted `ai/pi/permissions.json` and copy it to `${XDG_CONFIG_HOME:-$HOME/.config}/amp/settings.json` as a regular file.
2. Merge `.packages` from the reverted `ai/pi/settings.json` into the current regular `~/.pi/agent/settings.json`, preserving all other settings.
3. Update `~/.pi/agent/amplike.json` so the resulting state is explicitly `permissions.mode: enabled`, never YOLO.
4. Run `pi update --extensions` with the intended agent directory.
5. Preserve the real extensions directory, unrelated extensions, machine-local configuration, grants, and logs.

A concrete staging sequence, after reverting the implementation commits, is:

```bash
set -euo pipefail

PRE_ROLLOUT=<last-commit-before-this-rollout>
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
AMP_SETTINGS="${XDG_CONFIG_HOME:-$HOME/.config}/amp/settings.json"
mkdir -p "$(dirname "$AMP_SETTINGS")"
[[ ! -L "$AMP_SETTINGS" && ( ! -e "$AMP_SETTINGS" || -f "$AMP_SETTINGS" ) ]] || {
  echo "refusing non-file Amp settings destination" >&2
  exit 1
}
[[ -f "$AGENT_DIR/settings.json" && ! -L "$AGENT_DIR/settings.json" ]] || exit 1
[[ ! -e "$AGENT_DIR/amplike.json" || ( -f "$AGENT_DIR/amplike.json" && ! -L "$AGENT_DIR/amplike.json" ) ]] || exit 1

amp_stage=$(mktemp "$(dirname "$AMP_SETTINGS")/.amp-settings.XXXXXX")
settings_baseline=$(mktemp "$AGENT_DIR/.settings-baseline.XXXXXX")
settings_stage=$(mktemp "$AGENT_DIR/.settings.XXXXXX")
amplike_stage=$(mktemp "$AGENT_DIR/.amplike.XXXXXX")
cleanup_rollback_stages() {
  rm -f -- "$amp_stage" "$settings_baseline" "$settings_stage" "$amplike_stage"
}
trap cleanup_rollback_stages EXIT

git show "$PRE_ROLLOUT:ai/pi/permissions.json" >"$amp_stage"
jq -e 'type == "object"' "$amp_stage" >/dev/null

git show "$PRE_ROLLOUT:ai/pi/settings.json" >"$settings_baseline"
jq -e 'type == "object"' "$settings_baseline" >/dev/null
jq -s '.[0] as $runtime | .[1] as $old | $runtime + {packages: $old.packages}' \
  "$AGENT_DIR/settings.json" "$settings_baseline" >"$settings_stage"
jq -e 'type == "object"' "$settings_stage" >/dev/null

if [[ -f "$AGENT_DIR/amplike.json" ]]; then
  jq '.permissions = ((.permissions // {}) + {mode: "enabled"})' \
    "$AGENT_DIR/amplike.json" >"$amplike_stage"
else
  printf '{}\n' | jq '.permissions.mode = "enabled"' >"$amplike_stage"
fi
jq -e 'type == "object"' "$amplike_stage" >/dev/null
jq -e '.permissions.mode == "enabled"' "$amplike_stage" >/dev/null

chmod 0644 "$amp_stage" "$settings_stage"
chmod 0600 "$amplike_stage"
mv -f "$amp_stage" "$AMP_SETTINGS"
mv -f "$settings_stage" "$AGENT_DIR/settings.json"
mv -f "$amplike_stage" "$AGENT_DIR/amplike.json"
rm -f "$settings_baseline"
trap - EXIT

PI_CODING_AGENT_DIR="$AGENT_DIR" pi update --extensions
```

Every restored JSON file is staged and validated before the first destination changes, and each destination is replaced through a same-directory atomic rename. No portable filesystem operation can commit all three destinations as one transaction, so keep Pi stopped and rerun the complete sequence if any publication fails. Amp subagents, the reverted Amp package inventory, the Amp policy file, and enabled permission state **must be restored together** before launching Pi. Restoring Amp subagents with a missing policy file or YOLO state is forbidden.

## Skills package

Personal prompts and skills live in [gambtho/gambtho-skills](https://github.com/gambtho/gambtho-skills). One release tag is pinned twice: as Pi's package source `git:github.com/gambtho/gambtho-skills@<tag>` in `ai/pi/settings.json`, and as `SKILLS_TAG` in `ai/claude/install.sh`. `make skills-pin VERSION=<tag>` rewrites both; `tests/dependency_pins.bats` fails if they differ. Pi keeps a pinned Git package at its tag through `pi update`, and `pi list` prints where it is checked out.

`ai/claude/install.sh` runs from `make ai`, `make ai-check` (as `--check`) and the full installer. It looks for `claude` on PATH and in `~/.local/bin`. A machine without `~/.claude` gets a notice and a clean exit; one with `~/.claude` but no `claude` fails with the command that fixes it, keeping the old links. Otherwise it first turns off Claude Code's commit trailer and pull request line: in `${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json` it sets `attribution` to `{"commit": "", "pr": "", "sessionUrl": false}`, the form the [settings reference](https://code.claude.com/docs/en/settings-reference#attribution) gives for hiding all attribution in files older versions also read. It creates the file when missing, keeps every other key, and leaves a file that is not a single JSON object alone with an error. Then it adds the `gambtho-skills` marketplace at the tag and installs `gambtho-skills@gambtho-skills` at user scope. When the marketplace points at another ref, it re-pins: `claude plugin marketplace remove gambtho-skills` (which also uninstalls the plugin), then add and install again. It then requires `claude plugin list` to show the plugin enabled at the tag's version; if not, it fails and changes nothing else. Only then does it remove every `~/.claude/skills` link that points into `~/.dotfiles`, after appending their names to `~/.local/state/dotfiles/claude-legacy-links.txt`. A second run changes nothing.

`bin/dot-update` and `bin/dot-install` need no login shell: they put mise's shims, `~/.local/bin` and `~/.pi/agent/bin` on PATH when those exist, so a plain `ssh host '~/.dotfiles/bin/dot-update'` works. Before pulling, `dot-update` stops with a fix command when Claude Code (`~/.claude`) or Pi (`~/.pi/agent/settings.json`) is set up but `claude` or `node` cannot be found; the pull could otherwise remove what old skill links point at. In `dot-install`, those AI phases are then required, not optional.

To update one machine: stop Pi, then run `bin/dot-update` (or the shorter `make skills-update`). Check that `pi list` shows `git:github.com/gambtho/gambtho-skills@<tag>`, `claude plugin list` shows `gambtho-skills@gambtho-skills` at that version, and no `~/.claude/skills` link points into `~/.dotfiles`.

To undo on one machine after reverting the pin change: run `make skills-update`, then `claude plugin marketplace remove gambtho-skills`, and recreate the old links from the recorded names if the old copy is back:

```bash
while read -r n; do ln -s "$HOME/.dotfiles/ai/marketplace/plugins/my/skills/$n" "$HOME/.claude/skills/$n"; done \
  < ~/.local/state/dotfiles/claude-legacy-links.txt
```

## Removed scope

This migration does not restore Claude project overlays, Claude agent teams, devcontainer seeding, the Vekil proxy, or Claude Code/Codex CLI installation on full machines (a lanes worker box gets a pinned Codex CLI from [tools/lane-worker](../tools/lane-worker/README.md), and the coordinator VM recipe installs Claude Code for its own sessions; see [tools/coordinator-vm](../tools/coordinator-vm/README.md)). Existing machine-local authentication, histories, and sessions outside positively identified retired links remain untouched.

## Antigravity CLI (`agy`)

On non-worker profiles, `make ai` and `dot-install` install and upgrade managed Antigravity CLI (`agy`) to `AGY_VERSION` using the SHA-256-verified release in `config/versions.env`. They do not downgrade a newer managed version. The launcher sets `AGY_CLI_DISABLE_AUTO_UPDATE=true`; upgrade by reviewing the weekly agent CLI drift issue, bumping the pin and checksums, then rerunning `make ai`. For Antigravity, `make ai-check` previews changes without downloading or writing anything. Run `bash ai/agy/install.sh` to converge Antigravity alone (requires Python 3.9 or newer).

The installer leaves external binaries and launchers untouched. To switch to the managed release, move an existing `~/.local/bin/agy` aside and remove other `agy` installations from `PATH` before rerunning the installer. The host and worker installers coordinate launcher publication; do not run other `agy` installers or move the launcher while convergence is running. Older managed releases stay on disk so in-flight sessions can finish. On the `worker` profile, `make lane-worker` alone manages the binary using the same pin; the policy installer skips when neither `agy` nor its configuration directory is present.

The installer preserves unrelated settings and hooks while converging three regular files:

- `ai/agy/config/settings.json` merges `enableTerminalSandbox` (`true`) and `permissions` (expanding `__HOME__` to `$HOME`) into `${AGY_CONFIG_DIR:-~/.gemini/antigravity-cli}/settings.json` (`0600`), preserving existing machine-local `deny` and `ask` rules alongside runtime keys such as `model`, `trustedWorkspaces`, and `gcp`. It intentionally omits a blanket `command(*)` allow rule so `agy` `auto` mode continues to gate unsandboxed commands.
- `ai/agy/hooks/permission-guard.py` installs to `${GEMINI_CONFIG_DIR:-~/.gemini/config}/hooks/dotfiles-permission-guard.py` (`0755`) and enforces flag-position-independent shell command rules and `*.env`/`*.pem`/`*.key` file-glob rules (keeping `*.env.example` and read-only `~/.dotfiles/config/versions.env` exceptions).
- `${GEMINI_CONFIG_DIR:-~/.gemini/config}/hooks.json` (`0600`) registers the `dotfiles-permission-guard` `PreToolUse` entry for `run_command|read_file|write_file|edit_file`, preserving other hook entries. Because `~/.gemini/config/hooks.json` is shared across Antigravity CLI, Antigravity App, and Antigravity IDE (there is no CLI-only global hooks file), this guard applies across all local Antigravity surfaces; set `"enabled": false` on `"dotfiles-permission-guard"` in `hooks.json` for a durable opt-out preserved across `make ai` and `dot-install` (removing the key outright is restored on the next run).

Before applying changes, quit the Antigravity CLI, App, and IDE and stop any editor or automation writing the managed files. Installer runs exclude each other, but Antigravity and other editors do not honor the installer's lock. Snapshot checks detect edits made before the final check; they cannot prevent a write between that check and publication or rollback. Before replacing existing settings or hook registry contents, the installer backs them up in an exclusively allocated `0600` timestamped file under `${XDG_STATE_HOME:-~/.local/state}/dotfiles/agy-backups/`. Relaunch Antigravity after convergence to load the updated settings and hooks.
