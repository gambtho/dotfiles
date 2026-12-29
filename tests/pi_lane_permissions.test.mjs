import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync, mkdtempSync, mkdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

for (const name of Object.keys(process.env)) {
  if (name.startsWith("GIT_")) delete process.env[name];
}

import installLanePermissions, {
  authorizeLaneBashCommand,
  authorizeLaneBashUnits,
  blockLaneForbiddenBash,
  permissionServiceModulePath,
  registerLaneScratchRoot,
} from "../ai/pi/extensions/lane-permissions.ts";

const SESSION_NAME = "test-42";
const LANE_ENV = { REX_BLOCK: "lane-block" };
const LEGACY_ENV = { HERDR_ENV: "1", HERDR_PANE_ID: "pane", HERDR_WORKSPACE_ID: "workspace" };
const REX_LANE_ENV = { REX_BLOCK: "block-42" };
const LANE_CONTEXT = { sessionId: "session-42", sessionName: SESSION_NAME, env: LANE_ENV };
const REX_LANE_CONTEXT = { sessionId: "session-42", sessionName: SESSION_NAME, env: REX_LANE_ENV };
const BOUND_ORIGINS = new Map();

test("lane authorizer resolves the installed permission service", () => {
  assert.equal(
    permissionServiceModulePath("/example agent"),
    "/example agent/npm/node_modules/@gotgenes/pi-permission-system/src/service.ts",
  );
});

function git(cwd, ...args) {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  return execFileSync("git", ["-C", cwd, ...args], { encoding: "utf8", env }).trim();
}

function setupLinkedWorktree(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "pi-lane-permissions-")));
  const primary = join(root, "primary");
  const worktree = join(root, "lane");
  const bare = join(root, "origin.git");
  mkdirSync(primary);
  git(primary, "init", "-b", "main");
  writeFileSync(join(primary, "tracked.txt"), "base\n");
  git(primary, "add", "tracked.txt");
  git(primary, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base");
  git(root, "init", "--bare", bare);
  git(primary, "remote", "add", "origin", bare);
  git(primary, "push", "origin", "main");
  git(primary, "remote", "set-head", "origin", "main");
  git(primary, "config", "push.default", "simple");
  git(primary, "config", "push.followTags", "false");
  git(primary, "config", "push.recurseSubmodules", "no");
  git(primary, "config", "submodule.recurse", "false");
  git(primary, "config", "remote.origin.mirror", "false");
  git(primary, "config", "remote.pushDefault", "origin");
  git(primary, "config", "core.fsmonitor", "false");
  git(primary, "worktree", "add", "-b", `lane/${SESSION_NAME}`, worktree, "main");
  git(worktree, "push", "-u", "origin", `lane/${SESSION_NAME}`);
  BOUND_ORIGINS.set(worktree, git(worktree, "remote", "get-url", "origin"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return { root, primary, worktree, bare };
}

function laneCommand(command, cwd, extra = {}) {
  return authorizeLaneBashCommand(command, cwd, {
    ...LANE_CONTEXT,
    boundOriginUrl: BOUND_ORIGINS.get(cwd),
    ...extra,
  });
}

function laneUnits(units, cwd, extra = {}) {
  return authorizeLaneBashUnits(units, cwd, {
    ...LANE_CONTEXT,
    boundOriginUrl: BOUND_ORIGINS.get(cwd),
    ...extra,
  });
}

test("lane authorizer requires a real named lane session in its linked worktree", (t) => {
  const { worktree, primary } = setupLinkedWorktree(t);

  for (const context of [
    {},
    { sessionName: SESSION_NAME, env: {} },
    { sessionName: "other-7", env: LANE_ENV },
    { sessionName: SESSION_NAME, env: { REX_BLOCK: "" } },
  ]) {
    assert.deepEqual(authorizeLaneBashCommand("git push", worktree, context), { kind: "defer" });
  }
  assert.deepEqual(laneCommand("git push", primary), { kind: "defer" });
  assert.deepEqual(laneCommand("git push"), { kind: "defer" });
  assert.deepEqual(laneCommand("git push", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("git push", worktree, { env: LEGACY_ENV }), { kind: "defer" });
});

test("lane authorizer accepts creation-bound own branches only", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const suffix = "0123456789abcdef0123456789abcdef";
  const branch = `lane/${SESSION_NAME}-${suffix}`;
  git(worktree, "branch", "-m", branch);

  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push -u origin ${branch}`, worktree), { kind: "allow" });

  for (const other of [
    `lane/${SESSION_NAME}-${suffix.slice(1)}`,
    `lane/${SESSION_NAME}-${suffix}0`,
    `lane/${SESSION_NAME}-${suffix.toUpperCase()}`,
    `lane/other-42-${suffix}`,
    `lane/test-43-${suffix}`,
    "main",
  ]) {
    assert.deepEqual(laneCommand(`git push origin ${other}`, worktree), {
      kind: "deny",
      reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
    }, other);
  }
});

test("Rex lane sessions hard-deny merge operations before session approvals", (t) => {
  const { worktree, primary } = setupLinkedWorktree(t);
  const context = {
    ...REX_LANE_CONTEXT,
    boundOriginUrl: BOUND_ORIGINS.get(worktree),
  };

  assert.deepEqual(authorizeLaneBashCommand("gh pr merge 42", worktree, context), {
    kind: "deny",
    reason: "lanes never merge; Tom merges",
  });
  for (const command of [
    "git push origin main",
    "git push --dry-run origin HEAD:main",
    "git push origin other",
  ]) assert.deepEqual(authorizeLaneBashCommand(command, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  }, command);
  assert.deepEqual(authorizeLaneBashCommand(`git push --dry-run origin lane/${SESSION_NAME}`, worktree, context), {
    kind: "allow",
  });
  assert.deepEqual(authorizeLaneBashCommand("gh pr merge 42", primary, context), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("gh pr merge 42", worktree, {
    ...context,
    sessionName: "ordinary-pi",
  }), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("gh pr merge 42", worktree, {
    ...context,
    sessionName: "Refactor auth",
    laneBranch: `lane/${SESSION_NAME}`,
  }), { kind: "deny", reason: "lanes never merge; Tom merges" });
});

test("lane sessions hard-deny merge operations before session approvals", (t) => {
  const { primary, worktree } = setupLinkedWorktree(t);
  const safePayload = join(worktree, "safe-query.json");
  const safeQuery = join(worktree, "safe-query.graphql");
  const mergePayload = join(worktree, "merge-payload.json");
  const mergeQuery = join(worktree, "merge-query.graphql");
  writeFileSync(safePayload, JSON.stringify({ query: "query Viewer { viewer { login } }" }));
  writeFileSync(safeQuery, "query Viewer { viewer { login } }");
  writeFileSync(mergePayload, JSON.stringify({ query: "mutation Merge { mergePullRequest(input: {pullRequestId: \"P\"}) { clientMutationId } }" }));
  writeFileSync(mergeQuery, "mutation Auto { enablePullRequestAutoMerge(input: {pullRequestId: \"P\"}) { clientMutationId } }");
  mkdirSync(join(worktree, "payloads"));
  writeFileSync(join(worktree, "payloads", "safe-query.json"), JSON.stringify({ query: "query Viewer { viewer { login } }" }));
  writeFileSync(join(worktree, "payloads", "merge-payload.json"), JSON.stringify({ query: "mutation Merge { mergePullRequest(input: {pullRequestId: \"P\"}) { clientMutationId } }" }));
  execFileSync("mkfifo", [join(worktree, "query.fifo")]);
  const denied = [
    // Parser ambiguity is denied independently from a proven merge operation.
    "gh pr merge --help",
    "gh -R owner/repo pr merge 42",
    "gh pr -R owner/repo merge 42",
    "git status --short && gh pr merge 42",
    "true # note\ngh pr merge 42",
    "true # <<EOF\ngh pr merge 42",
    "true;# <<EOF\ngh pr merge 42",
    "cat <<END-marker\ndata\nEND-marker\ngh pr merge 42",
    "cat <<EOF\n$(gh pr merge 42)\nEOF\n",
    "cat <<EOF\n'$(gh pr merge 42)'\nEOF\n",
    "cat <<EOF\n# $(gh pr merge 42)\nEOF\n",
    "cat <<EOF\n`gh pr merge 42`\nEOF\n",
    `printf '%s' "$( (echo ok); gh pr merge 42 )"`,
    `printf '%s' "$(case x in x) gh pr merge 42;; esac)"`,
    `printf '%s' "$(echo case; gh pr merge 42)"`,
    `: >"$(gh pr merge 42)"`,
    "cat <<\\EOF\ndata\nEOF\ngh pr merge 42",
    "cat <<E'OF'\ndata\nEOF\ngh pr merge 42",
    "cat <<ONE <<TWO\ngh pr merge 42\nONE\nplain\nTWO\ngh pr merge 42",
    "printf '%s' '<<EOF'\ngh pr merge 42",
    "sh -c 'gh pr merge 42'",
    `bash -c "gh pr merge 42"`,
    `sh -c 'gh pr "merge" 42'`,
    `bash -c '"gh" "pr" "merge" 42'`,
    `gh pr mer${"\\\n"}ge 42`,
    "gh pr >/tmp/lane-merge-output merge 42",
    "gh pr 2>/tmp/lane-merge-error merge 42",
    `gh pr $'mer\\x67e' 42`,
    "$'\\u0067h' pr merge 42",
    "$'\\u67h' pr merge 42",
    "$'\\U67h' pr merge 42",
    "gh pr $'merge\\0ignored' 42",
    "g'h' p'r' m'erge' 42",
    "command env CI=1 gh pr merge 42",
    "env env env env env env env env env gh pr merge 42",
    "env env env env env env env env env g'h' pr merge 42",
    "env env env env env env env env env $'\\u0067h' pr merge 42",
    "env env env env env env env env env bash -c 'gh pr merge 42'",
    "env env env env env env env env env bash -c 'g{h..h} pr merge 42'",
    "env env env env env env env env env bash -c 'g{i..i}t push origin HEAD:main'",
    "env env env env env env env env env bash ./action.sh",
    "env env env env env env env env env bash < ./action.sh",
    "env env env env env env env env env ./g? pr merge 42",
    "env env env env env env env env env ./g?? push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[g]h pr merge 42",
    "env env env env env env env env env /usr/bin/[g]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[f-h]h pr merge 42",
    "env env env env env env env env env /usr/bin/[[:lower:]]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[[:graph:]]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[[:print:]]h pr merge 42",
    "env env env env env env env env env cp prepared ../primary/.git/config && git push",
    "printf '%s' \"$(gh pr merge 42\"",
    "cat <<EOF\n$(true # (\ng''h pr merge 42\n)\nEOF\n",
    "printf '%s' \"$(true # (\n$(printf '\\147\\150') pr merge 42\n)\"",
    "printf '%s' \"$(true # (\n$(printf '\\147\\151\\164') push origin HEAD:main\n)\"",
    "env --chdir=. gh pr merge 42",
    "env --unset=TOKEN gh pr merge 42",
    "exec -a foo gh pr merge 42",
    "! gh pr merge 42",
    "! ! ! ! ! ! ! ! ! gh pr merge 42",
    "echo $'\\c'; gh pr merge 42 #'",
    "echo $'\\c\\\\' ; gh pr merge 1",
    "echo $'\\0\\'' ; gh pr merge 1 ; echo ''",
    `printf '%s' "$(gh pr merge 42)"`,
    `printf '%s' "\`gh pr merge 42\`"`,
    "if true; then gh pr merge 42; fi",
    "{ gh pr merge 42; }",
    "gh api repos/owner/repo/pulls/42/merge --method PUT",
    "gh api --method=PUT /repos/owner/repo/pulls/42/merge",
    "gh api -iXPUT repos/owner/repo/pulls/42/merge",
    "gh api repos/owner/repo/pulls/42/merge {-X,PUT}",
    "gh api {-X,PUT} repos/owner/repo/pulls/42/merge",
    "gh api repos/{owner}/my-fork/pulls/42/merge -X PUT",
    "gh api {repos/owner/repo/pulls/42/merge,-XPUT}",
    "gh pr {merge,} 42",
    "gh {pr,} merge 42",
    `gh api graphql {-f,'query=mutation Merge { mergePullRequest(input: {pullRequestId: "P"}) { clientMutationId } }'}`,
    "bash -c 'gh api -iXPUT repos/owner/repo/pulls/42/merge'",
    "bash -c 'gh api repos/owner/repo/pulls/42/merge {-XPUT,}'",
    `gh api graphql -f query='mutation Merge { mergePullRequest(input: {pullRequestId: "P"}) { pullRequest { id } } }'`,
    `gh api graphql -f query='mutation Auto { enablePullRequestAutoMerge(input: {pullRequestId: "P"}) { pullRequest { id } } }'`,
    `gh api graphql -F id=P -f query='mutation Merge($id: ID!) { mergePullRequest(input: {pullRequestId: $id}) { clientMutationId } }'`,
    `gh api graphql -f query='mutation Merge { mergePullRequest(input: {pullRequestId: "P", clientMutationId: """audit"""}) { clientMutationId } }'`,
    `gh api graphql -f operationName=M -f $'query=query Q { viewer { login } } #\\cJmutation M { mergePullRequest(input: {pullRequestId: "P"}) { clientMutationId } }'`,
    `gh api graphql -f query='mutation Broken { mergePullRequest(\u000b'`,
    `gh api graphql '-f=query=mutation { mergePullRequest(input: {pullRequestId: "P"}) { clientMutationId } }'`,
    "gh api graphql -F=query=@merge-query.graphql",
    "gh api graphql --input merge-payload.json",
    "gh api graphql --input safe-query.json",
    "gh api graphql -F query=@merge-query.graphql",
    "gh api /graphql -F query=@safe-query.graphql",
    "gh api graphql --input missing-payload.json",
    "gh api graphql --input query.fifo",
    "gh api -H 'Accept: application/json' repos/owner/repo/pulls/42/merge --method PUT",
    "gh api --preview merge-mutations repos/owner/repo/pulls/42/merge -X PUT",
    "/usr/bin/gh api /repos/owner/repo/pulls/42/merge -XPUT",
    "gh api repos/owner/repo/pulls/42/merge -X=PUT",
    "gh api /graphql --input merge-payload.json",
    "env -C payloads gh api graphql --input merge-payload.json",
    "env -C payloads gh api graphql --input safe-query.json",
    "printf '%s' '{\"query\":\"mutation { mergePullRequest(input: {pullRequestId: \\\"P\\\"}) { clientMutationId } }\"}' > safe-query.json && gh api graphql --input safe-query.json",
    "git push origin main",
    "git push --dry-run origin main",
    "git push --dry-run --all origin",
    "git push main",
    "git push --repo=backup origin lane/test-42",
    "git -C . push origin HEAD:main",
    `git -C ${primary} push`,
    "git push origin lane/test-42:refs/heads/main",
    "git push origin :",
    "git push --all origin",
    "git push --branches origin",
    "git -c push.default=matching push",
    "git -c remote.origin.mirror=true push",
    "git --work-tree=. push origin lane/test-42:refs/heads/lane/test-42",
    "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=push.default GIT_CONFIG_VALUE_0=matching git push",
    "git push --dry-run --no-dry-run origin main",
    "git push --dry-run --no-dry origin main",
    "git push --rep=fork",
    "git push origin 'refs/heads/*:refs/heads/*'",
    "sh -c 'git push origin main'",
    "git switch main && git push",
    "cd . && git push",
  ];
  const nestedShells = [
    "gh pr merge 42",
    "g'h' pr merge 42",
    "$'\\u0067it' push origin HEAD:main",
  ].map((command) => {
    for (let depth = 0; depth < 6; depth += 1) command = `bash -c ${JSON.stringify(command)}`;
    return command;
  });
  const combinedCutoffs = ["$'\\u0067\\u0068' pr merge 42", "$'\\u0067\\u0069\\u0074' push origin HEAD:main"]
    .map((command) => {
      for (let depth = 0; depth < 6; depth += 1) command = `bash -c ${JSON.stringify(command)}`;
      return `${"env ".repeat(9)}${command}`;
    });
  denied.push(...nestedShells, ...combinedCutoffs);
  const opaqueDenials = new Set([
    ...nestedShells,
    ...combinedCutoffs,
    "cat <<EOF\n$(true # (\ng''h pr merge 42\n)\nEOF\n",
    "printf '%s' \"$(true # (\n$(printf '\\147\\150') pr merge 42\n)\"",
    "printf '%s' \"$(true # (\n$(printf '\\147\\151\\164') push origin HEAD:main\n)\"",
    "env env env env env env env env env gh pr merge 42",
    "env env env env env env env env env bash -c 'g{h..h} pr merge 42'",
    "env env env env env env env env env bash -c 'g{i..i}t push origin HEAD:main'",
    "env env env env env env env env env bash ./action.sh",
    "env env env env env env env env env bash < ./action.sh",
    "env env env env env env env env env ./g? pr merge 42",
    "env env env env env env env env env ./g?? push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[g]h pr merge 42",
    "env env env env env env env env env /usr/bin/[g]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[f-h]h pr merge 42",
    "env env env env env env env env env /usr/bin/[[:lower:]]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[[:graph:]]it push origin HEAD:main",
    "env env env env env env env env env /usr/bin/[[:print:]]h pr merge 42",
    "env env env env env env env env env g'h' pr merge 42",
    "env env env env env env env env env $'\\u0067h' pr merge 42",
    "env env env env env env env env env bash -c 'gh pr merge 42'",
    "env env env env env env env env env cp prepared ../primary/.git/config && git push",
    "printf '%s' \"$(gh pr merge 42\"",
    "! ! ! ! ! ! ! ! ! gh pr merge 42",
  ]);
  for (const command of denied) {
    const reason = opaqueDenials.has(command)
      ? "opaque shell syntax could hide a merge or push"
      : ["git switch main && git push", "cd . && git push"].includes(command)
      ? "run `git push` as its own command; an earlier command in this line could change what is pushed"
      : command.includes("push")
      ? "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead"
      : "lanes never merge; Tom merges";
    assert.deepEqual(
      laneCommand(command, worktree),
      { kind: "deny", reason },
      command,
    );
    assert.deepEqual(
      blockLaneForbiddenBash(command, worktree, LANE_CONTEXT),
      { block: true, reason },
      command,
    );
    assert.equal(blockLaneForbiddenBash(command, primary, LANE_CONTEXT), undefined, command);
    assert.equal(blockLaneForbiddenBash(command, worktree, {
      ...LANE_CONTEXT,
      sessionName: "review-42",
    }), undefined, command);
  }

  const toolHooks = new Map();
  const eventHooks = new Map();
  installLanePermissions({
    on(name, handler) { toolHooks.set(name, handler); },
    events: { on(name, handler) { eventHooks.set(name, handler); } },
  });
  const sessionContext = {
    cwd: worktree,
    sessionManager: {
      getSessionId: () => LANE_CONTEXT.sessionId,
      getSessionName: () => SESSION_NAME,
    },
  };
  const savedLaneEnvironment = Object.fromEntries(
    Object.keys(LANE_ENV).map((name) => [name, process.env[name]]),
  );
  Object.assign(process.env, LANE_ENV);
  try {
    toolHooks.get("session_start")({}, sessionContext);
    assert.deepEqual(toolHooks.get("tool_call")({
      toolName: "bash",
      input: { command: "gh pr merge --help" },
    }, sessionContext), { block: true, reason: "lanes never merge; Tom merges" });
    const interactiveContext = {
      cwd: worktree,
      sessionManager: {
        getSessionId: () => "interactive",
        getSessionName: () => undefined,
      },
    };
    toolHooks.get("session_start")({}, interactiveContext);
    assert.equal(toolHooks.get("tool_call")({
      toolName: "bash",
      input: { command: "gh pr merge 42" },
    }, interactiveContext), undefined);
  } finally {
    for (const [name, value] of Object.entries(savedLaneEnvironment)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  }

  const allowed = [
    "gh pr view 42",
    "gh pr view merge",
    "gh search issues pr merge",
    "echo gh pr merge 42",
    `printf '%s' '$(gh pr merge 42)'`,
    "true # gh pr merge 42",
    `printf '%s' "$(unclosed"`,
    "cat <<'EOF'\ngh pr merge 42\nEOF\n",
    "cat <<ONE <<TWO\ngh pr merge 42\nONE\nplain\nTWO\n",
    "cat <<'EOF'\n$(gh pr merge 42)\nEOF\n",
    "cat <<''\ngh pr merge 42\n\n",
    "gh api repos/owner/repo/pulls/42",
    "gh api repos/owner/repo/pulls/42/merge -X GET",
    "gh api repos/owner/repo/pulls/42?source=/merge --method GET",
    `gh api graphql -f query='query Viewer { viewer { login } }'`,
    `gh api graphql -f query='query MergePullRequestAudit { search(query: "mergePullRequest", type: ISSUE, first: 1) { nodes { __typename } } }'`,
    `gh api graphql -f query='query Search($mergePullRequest: String!) { search(query: $mergePullRequest, type: ISSUE, first: 1) { nodes { __typename } } }' -F mergePullRequest=hello`,
    "gh api graphql -f query='query Reader { viewer { ...mergePullRequest } } fragment mergePullRequest on User { login }'",
    "gh api graphql -f query='query Search($needle: String!) { search(query: $needle, type: ISSUE, first: 1) { nodes { __typename } } }' -f needle=query=@latest",
    "git status --short && git push",
    "GIT_CONFIG_COUNT=1 git status --short",
    "git -C . status --short && git push",
    "git push origin lane/test-42",
  ];
  for (const command of allowed) {
    assert.equal(blockLaneForbiddenBash(command, worktree, LANE_CONTEXT), undefined, command);
  }
  git(worktree, "config", "remote.origin.push", "lane/test-42:refs/heads/lane/test-42");
  git(worktree, "config", "push.default", "nothing");
  assert.equal(blockLaneForbiddenBash("git push", worktree, LANE_CONTEXT), undefined);
  git(worktree, "config", "--unset", "push.default");
  git(worktree, "config", "--unset", "remote.origin.push");
  git(worktree, "config", "--unset", "branch.lane/test-42.merge");
  git(worktree, "config", "push.autoSetupRemote", "true");
  assert.equal(blockLaneForbiddenBash("git push", worktree, LANE_CONTEXT), undefined);
  git(worktree, "config", "--unset", "push.autoSetupRemote");
  git(worktree, "config", "push.default", "upstream");
  git(worktree, "config", "branch.lane/test-42.merge", "refs/heads/main");
  assert.deepEqual(blockLaneForbiddenBash("git push", worktree, LANE_CONTEXT), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(blockLaneForbiddenBash("git push origin lane/test-42", worktree, LANE_CONTEXT), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "branch.lane/test-42.merge", "refs/heads/lane/test-42");
  git(worktree, "config", "push.default", "simple");
  git(worktree, "config", "remote.origin.push", "main:refs/heads/main");
  assert.deepEqual(blockLaneForbiddenBash("git push", worktree, LANE_CONTEXT), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.equal(
    blockLaneForbiddenBash("git push origin lane/test-42", worktree, LANE_CONTEXT),
    undefined,
  );
  git(worktree, "config", "--unset", "remote.origin.push");

  assert.deepEqual(laneUnits(["git status --short", "gh pr merge 42"], worktree, {
    forwarded: true,
    fullCommand: "git status --short && gh pr merge 42",
  }), { kind: "deny", reason: "lanes never merge; Tom merges" });
  git(worktree, "switch", "-c", "other");
  const switchedContext = {
    ...LANE_CONTEXT,
    laneBranch: `lane/${SESSION_NAME}`,
  };
  assert.deepEqual(blockLaneForbiddenBash("gh pr merge 42", worktree, switchedContext), {
    block: true,
    reason: "lanes never merge; Tom merges",
  });
  assert.deepEqual(blockLaneForbiddenBash("git push", worktree, switchedContext), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "switch", "-c", "lane/other-99");
  assert.deepEqual(toolHooks.get("tool_call")({
    toolName: "bash",
    input: { command: "gh pr merge 42" },
  }, { ...sessionContext, cwd: primary }), { block: true, reason: "lanes never merge; Tom merges" });
  assert.deepEqual(toolHooks.get("tool_call")({
    toolName: "bash",
    input: { command: "gh pr merge 42" },
  }, sessionContext), { block: true, reason: "lanes never merge; Tom merges" });
});

test("lane authorizer distinguishes safe prior commands from push state changes", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const push = `git push origin ${branch}`;
  const safePrefixes = [
    "git add tracked.txt",
    "git commit -m ready",
    "git diff --check",
    "git -C . status --short",
    "git status --short",
    "git log -1",
    "git show HEAD",
    "git rev-parse HEAD",
    "test -f tracked.txt",
    "[ -f tracked.txt ]",
    "printf '%s' ready",
    "echo ready",
    "true",
  ];
  for (const prefix of safePrefixes) {
    const command = `${prefix} && ${push}`;
    assert.equal(blockLaneForbiddenBash(command, worktree, LANE_CONTEXT), undefined, command);
    assert.deepEqual(laneUnits([push], worktree, { fullCommand: command }), {
      kind: "allow_units", units: [push],
    }, command);
  }
  assert.equal(
    blockLaneForbiddenBash(`sha256sum tracked.txt; ${push}`, worktree, LANE_CONTEXT),
    undefined,
  );
  assert.deepEqual(laneUnits([push], worktree, {
    fullCommand: `sha256sum tracked.txt && ${push}`,
  }), { kind: "defer" });
  assert.equal(blockLaneForbiddenBash(`${push} 2>&1`, worktree, LANE_CONTEXT), undefined);
  assert.deepEqual(blockLaneForbiddenBash(`git push origin ${branch} &> .git/config`, worktree, LANE_CONTEXT), {
    block: true, reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(blockLaneForbiddenBash(`git $NOPE push origin main`, worktree, LANE_CONTEXT), {
    block: true, reason: "opaque shell syntax could hide a merge or push",
  });
  assert.deepEqual(blockLaneForbiddenBash(`env -S 'git push origin main'`, worktree, LANE_CONTEXT), {
    block: true, reason: "opaque shell syntax could hide a merge or push",
  });
  assert.deepEqual(blockLaneForbiddenBash(`env -v git push origin main`, worktree, LANE_CONTEXT), {
    block: true, reason: "opaque shell syntax could hide a merge or push",
  });
  assert.deepEqual(blockLaneForbiddenBash(`time git push origin main`, worktree, LANE_CONTEXT), {
    block: true, reason: "opaque shell syntax could hide a merge or push",
  });
  assert.deepEqual(blockLaneForbiddenBash(`while true; do git push origin ${branch}; git config remote.origin.push ${branch}:refs/heads/main; done`, worktree, LANE_CONTEXT), {
    block: true, reason: "opaque shell syntax could hide a merge or push",
  });
  assert.deepEqual(blockLaneForbiddenBash(`git push <<EOF
$(git remote set-url --push origin /tmp/elsewhere)
EOF`, worktree, LANE_CONTEXT), {
    block: true, reason: "run `git push` as its own command; an earlier command in this line could change what is pushed",
  });

  const chainReason = "run `git push` as its own command; an earlier command in this line could change what is pushed";
  for (const prefix of [
    "git switch main",
    "git checkout main",
    "git config push.default current",
    "git remote set-url origin /tmp/elsewhere",
    "python3 check-public.py --repo .",
    "./git status --short",
    "./env git status --short",
    "./bash -c 'git status --short'",
    "HOME=/tmp/changed",
    "GIT_EXTERNAL_DIFF=./helper git diff",
    "PATH=.:/usr/bin sha256sum tracked.txt",
    "env PATH=. shasum tracked.txt",
    "BASH_ENV=./helper.sh bash -c true",
    "bash -ic true",
    "bash --rcfile ./helper.sh -ic true",
    "env -C /tmp/prepared git status",
    "git -C /tmp/prepared status",
    "bash --rcfile true -c 'git config remote.origin.push refs/heads/lane/test-42:refs/heads/main'",
    "printf -v PATH /tmp/attacker-bin:/usr/bin:/bin",
    "printf '%n' PATH",
    "printf '%*n' 0 PATH",
    "printf '%5n' PATH",
    "printf '%.n' PATH",
    "printf '%*.n' 0 PATH",
    "printf -[v] PATH /tmp/attacker-bin:/usr/bin:/bin",
    "printf $OPT PATH /tmp/attacker-bin:/usr/bin:/bin",
    `test -v 'BASH_VERSINFO[$(git push origin HEAD:refs/heads/main)]'`,
    "printf ready >& .git/config",
    "printf ready <> .git/config",
    "sh -c 'printf ready' > .git/config",
    "git push origin lane/test-42 <<<$(git remote set-url --push origin /tmp/elsewhere)",
    "git push origin lane/test-42 < <(git remote set-url --push origin /tmp/elsewhere)",
    'echo ${PWD:PATH=0}',
    'echo ${PWD:HOME=0}',
    "git log -1 --format='ref: refs/heads/main' --output=.git/config",
    'git log -1 "$OUT"',
    "git grep --open-files-in-pager=/tmp/retarget needle",
    "git grep -O/tmp/retarget needle",
    "git add $[PATH=0]",
    "git commit -m $[PATH=0]",
    `git --namespace commit config remote.origin.push HEAD:refs/heads/main`,
    "git status --short > .git/config",
  ]) {
    const command = `${prefix} && ${push}`;
    assert.deepEqual(blockLaneForbiddenBash(command, worktree, LANE_CONTEXT), {
      block: true, reason: chainReason,
    }, command);
  }
  for (const command of [
    `git add tracked.txt && git push origin main`,
    `sha256sum tracked.txt && git push origin other`,
    `${push} > .git/config`,
    `${push} >& .git/config`,
    `${push} <> .git/config`,
  ]) assert.deepEqual(blockLaneForbiddenBash(command, worktree, LANE_CONTEXT), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  }, command);
  assert.deepEqual(blockLaneForbiddenBash(
    `HOME=/tmp/changed && ${push} > .git/config`, worktree, LANE_CONTEXT,
  ), {
    block: true,
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
});

test("lane session captures an absent push branch only once", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const hooks = new Map();
  installLanePermissions({ on(name, handler) { hooks.set(name, handler); }, events: { on() {} } });
  const sessionContext = {
    cwd: worktree,
    sessionManager: { getSessionId: () => "late-push-branch", getSessionName: () => SESSION_NAME },
  };
  const previous = process.env.LANE_PUSH_BRANCH;
  delete process.env.LANE_PUSH_BRANCH;
  Object.assign(process.env, LANE_ENV);
  try {
    hooks.get("session_start")({}, sessionContext);
    process.env.LANE_PUSH_BRANCH = "agent/late";
    hooks.get("before_agent_start")({}, sessionContext);
    assert.deepEqual(hooks.get("tool_call")({
      toolName: "bash", input: { command: "git push origin HEAD:agent/late" },
    }, sessionContext), {
      block: true,
      reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
    });
  } finally {
    for (const name of Object.keys(LANE_ENV)) delete process.env[name];
    if (previous === undefined) delete process.env.LANE_PUSH_BRANCH;
    else process.env.LANE_PUSH_BRANCH = previous;
  }
});

test("lane permission service wiring registers at readiness and returns allow_units", async (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const agentDir = mkdtempSync(join(tmpdir(), "pi-agent-permissions-"));
  const service = join(agentDir, "npm", "node_modules", "@gotgenes", "pi-permission-system", "src", "service.ts");
  const serviceSource = join(agentDir, "permission-service.mjs");
  mkdirSync(join(agentDir, "npm", "node_modules", "@gotgenes", "pi-permission-system", "src"), { recursive: true });
  writeFileSync(serviceSource, `
export function getPermissionsService(id) {
  globalThis.__lanePermissionServiceLookups?.push(id);
  return globalThis.__lanePermissionServices?.get(id);
}
`);
  symlinkSync(serviceSource, service);
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  const previousServices = globalThis.__lanePermissionServices;
  const previousLookups = globalThis.__lanePermissionServiceLookups;
  const services = new Map();
  const lookups = [];
  let registered;
  let registrationCount = 0;
  services.set("session-42", {
    registerAuthorizer(name, authorize) {
      registrationCount += 1;
      registered = { name, authorize };
      return () => {};
    },
  });
  process.env.PI_CODING_AGENT_DIR = agentDir;
  globalThis.__lanePermissionServices = services;
  globalThis.__lanePermissionServiceLookups = lookups;
  t.after(() => {
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
    if (previousServices === undefined) delete globalThis.__lanePermissionServices;
    else globalThis.__lanePermissionServices = previousServices;
    if (previousLookups === undefined) delete globalThis.__lanePermissionServiceLookups;
    else globalThis.__lanePermissionServiceLookups = previousLookups;
    rmSync(agentDir, { recursive: true, force: true });
  });

  const toolHooks = new Map();
  const eventHooks = new Map();
  installLanePermissions({
    on(name, handler) { toolHooks.set(name, handler); },
    events: { on(name, handler) { eventHooks.set(name, handler); } },
  });
  const sessionContext = {
    cwd: worktree,
    sessionManager: {
      getSessionId: () => LANE_CONTEXT.sessionId,
      getSessionName: () => SESSION_NAME,
    },
  };
  const savedLaneEnvironment = Object.fromEntries(
    [...Object.keys(LANE_ENV), "LANE_PUSH_BRANCH", "GH_REPO", "GH_HOST", "PATH"].map((name) => [name, process.env[name]]),
  );
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  Object.assign(process.env, LANE_ENV, { LANE_PUSH_BRANCH: "agent/pr4", GH_REPO: "other/foreign" });
  try {
    toolHooks.get("session_start")({}, sessionContext);
    delete process.env.LANE_PUSH_BRANCH;
    assert.equal(registered, undefined);
    eventHooks.get("permissions:ready")({});
    eventHooks.get("permissions:ready")({ sessionId: "unknown-session" });
    await new Promise((resolve) => setTimeout(resolve, 10));
    assert.deepEqual(lookups, []);
    assert.equal(registered, undefined);
    eventHooks.get("permissions:ready")({ sessionId: LANE_CONTEXT.sessionId });
    for (let attempts = 0; attempts < 100 && registered === undefined; attempts += 1) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.equal(registrationCount, 1);
    assert.equal(registered?.name, "lane-owned-operations");
    eventHooks.get("permissions:ready")({ sessionId: LANE_CONTEXT.sessionId });
    await new Promise((resolve) => setTimeout(resolve, 10));
    assert.equal(registrationCount, 1);
    assert.deepEqual(lookups, [LANE_CONTEXT.sessionId]);
    mkdirSync(join(worktree, "config"), { recursive: true });
    writeFileSync(join(worktree, "config", "versions.env"), "PIN=1\n");
    for (const surface of ["path_read", "path_write"]) {
      assert.deepEqual(await registered.authorize({
        requestId: `${surface}-own-pins`,
        path: join(worktree, "config", "versions.env"),
        accessIntent: { surface, value: join(worktree, "config", "versions.env") },
        payload: { request: { value: join(worktree, "config", "versions.env") }, evidence: [] },
      }, undefined, { review() {} }), { kind: "allow" });
      assert.deepEqual(await registered.authorize({
        requestId: `${surface}-foreign-pins`,
        path: join(worktree, "other", "config", "versions.env"),
        accessIntent: { surface, value: join(worktree, "other", "config", "versions.env") },
        payload: { request: { value: join(worktree, "other", "config", "versions.env") }, evidence: [] },
      }, undefined, { review() {} }), { kind: "defer" });
    }
    const reviewEvents = [];
    assert.deepEqual(await registered.authorize({
      requestId: "request-42",
      accessIntent: { askingUnits: [{ command: `git push origin lane/${SESSION_NAME}` }] },
      payload: {
        request: { value: `git push origin lane/${SESSION_NAME}` },
        evidence: [{
          label: "full command",
          text: `git status --short && git push origin lane/${SESSION_NAME}`,
        }],
      },
    }, undefined, {
      review(event, details) { reviewEvents.push([event, details]); },
    }), {
      kind: "allow_units",
      units: [`git push origin lane/${SESSION_NAME}`],
    });
    assert.deepEqual(reviewEvents, [[
      "lane_permission.authorized",
      { requestId: "request-42", rules: ["unit-git", "own-push", "chain"] },
    ]]);
    assert.deepEqual(await registered.authorize({
      requestId: "request-denied",
      accessIntent: { askingUnits: [{ command: "git status --short" }] },
      payload: {
        request: { value: "git status --short" },
        evidence: [{
          label: "unrelated command",
          text: "git status --short",
        }, {
          label: "full command",
          text: "git status --short && gh pr merge 42",
        }],
      },
    }, undefined, {
      review(event, details) { reviewEvents.push([event, details]); },
    }), { kind: "deny", reason: "lanes never merge; Tom merges" });
    assert.deepEqual(await registered.authorize({
      requestId: "inherited-gh-repo",
      command: `gh pr create --head lane/${SESSION_NAME} --base main --title Example`,
      payload: { request: { value: `gh pr create --head lane/${SESSION_NAME} --base main --title Example` }, evidence: [] },
    }, undefined, { review() {} }), { kind: "defer" });
    assert.deepEqual(await registered.authorize({
      requestId: "forwarded-request",
      forwarding: {},
      accessIntent: { askingUnits: [{ command: `git push origin lane/${SESSION_NAME}` }] },
      payload: {
        request: { value: `git push origin lane/${SESSION_NAME}` },
        evidence: [],
      },
    }, undefined, {
      review(event, details) { reviewEvents.push([event, details]); },
    }), { kind: "defer" });
    const fieldRequests = [
      ["command-request", { command: `git push origin lane/${SESSION_NAME}`, value: "gh pr merge 42" }, "gh pr merge 42"],
      ["value-request", { value: `git push origin lane/${SESSION_NAME}` }, "gh pr merge 42"],
      ["payload-request", {}, `git push origin lane/${SESSION_NAME}`],
    ];
    for (const [requestId, request, payloadValue] of fieldRequests) {
      assert.deepEqual(await registered.authorize({
        requestId,
        ...request,
        payload: {
          request: { value: payloadValue },
          evidence: [],
        },
      }, undefined, {
        review(event, details) {
          if (requestId === "command-request") reviewEvents.push([event, details]);
        },
      }), { kind: "allow" });
    }
    assert.deepEqual(await registered.authorize({
      requestId: "different-full-command",
      command: `git push origin lane/${SESSION_NAME}`,
      payload: {
        request: { value: `git push origin lane/${SESSION_NAME}` },
        evidence: [{
          label: "full command",
          text: `git status --short && git push origin lane/${SESSION_NAME}`,
        }],
      },
    }, undefined, { review() {} }), { kind: "defer" });
    assert.deepEqual(await registered.authorize({
      requestId: "declared-push",
      command: "git push origin HEAD:agent/pr4",
      payload: { request: { value: "git push origin HEAD:agent/pr4" }, evidence: [] },
    }, undefined, { review() {} }), { kind: "allow" });
    assert.deepEqual(reviewEvents, [
      ["lane_permission.authorized", { requestId: "request-42", rules: ["unit-git", "own-push", "chain"] }],
      ["lane_permission.authorized", { requestId: "command-request", rules: ["own-push"] }],
    ]);
    assert.deepEqual(lookups, [LANE_CONTEXT.sessionId]);
  } finally {
    for (const [name, value] of Object.entries(savedLaneEnvironment)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  }
});

test("lane extension loads the selected installed permission service locator", {
  skip: !process.env.PI_TEST_HOST_ROOT || !process.env.PI_TEST_PERMISSION_ROOT
    ? "selected installed Pi and permission packages required"
    : false,
}, async (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const agentDir = mkdtempSync(join(tmpdir(), "pi-agent-installed-permissions-"));
  const permissionPackage = join(agentDir, "npm", "node_modules", "@gotgenes", "pi-permission-system");
  mkdirSync(join(agentDir, "npm", "node_modules", "@gotgenes"), { recursive: true });
  symlinkSync(process.env.PI_TEST_PERMISSION_ROOT, permissionPackage);
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  let installedService;
  t.after(() => {
    installedService?.unpublishPermissionsService(LANE_CONTEXT.sessionId);
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
    rmSync(agentDir, { recursive: true, force: true });
  });
  process.env.PI_CODING_AGENT_DIR = agentDir;
  const requireFromHost = createRequire(join(process.env.PI_TEST_HOST_ROOT, "package.json"));
  const { createJiti } = requireFromHost("jiti");
  const jiti = createJiti(import.meta.url, { fsCache: false, moduleCache: false });
  installedService = await jiti.import(join(permissionPackage, "src", "service.ts"));
  const installedExtension = await jiti.import(fileURLToPath(
    new URL("../ai/pi/extensions/lane-permissions.ts", import.meta.url),
  ));
  let registered;
  installedService.publishPermissionsService(LANE_CONTEXT.sessionId, {
    registerAuthorizer(name, authorize) {
      registered = { name, authorize };
      return () => {};
    },
  });

  const toolHooks = new Map();
  const eventHooks = new Map();
  installedExtension.default({
    on(name, handler) { toolHooks.set(name, handler); },
    events: { on(name, handler) { eventHooks.set(name, handler); } },
  });
  const sessionContext = {
    cwd: worktree,
    sessionManager: {
      getSessionId: () => LANE_CONTEXT.sessionId,
      getSessionName: () => SESSION_NAME,
    },
  };
  const savedLaneEnvironment = Object.fromEntries(
    Object.keys(LANE_ENV).map((name) => [name, process.env[name]]),
  );
  Object.assign(process.env, LANE_ENV);
  try {
    toolHooks.get("session_start")({}, sessionContext);
    eventHooks.get("permissions:ready")({ sessionId: LANE_CONTEXT.sessionId });
    for (let attempts = 0; attempts < 100 && registered === undefined; attempts += 1) {
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.equal(registered?.name, "lane-owned-operations");
    assert.deepEqual(await registered.authorize({
      requestId: "installed-request",
      accessIntent: { askingUnits: [{ command: `git push origin lane/${SESSION_NAME}` }] },
      payload: {
        request: { value: `git push origin lane/${SESSION_NAME}` },
        evidence: [{
          label: "full command",
          text: `git push origin lane/${SESSION_NAME}`,
        }],
      },
    }, undefined, { review() {} }), {
      kind: "allow_units",
      units: [`git push origin lane/${SESSION_NAME}`],
    });
  } finally {
    for (const [name, value] of Object.entries(savedLaneEnvironment)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  }
});

test("lane authorizer allows only proven conventional pushes to the bound origin", (t) => {
  const { root, worktree, bare } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const alternate = join(root, "alternate.git");
  git(root, "init", "--bare", alternate);

  assert.deepEqual(laneCommand("git push", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push -u origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push origin ${branch}:refs/heads/${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("git push origin other", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand("git push origin main", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push origin ${branch}:main`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push --force origin ${branch}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push --force-with-lease origin ${branch}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push origin +${branch}:refs/heads/${branch}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push --no-verify origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`git push origin ${branch} --tags`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git -C ${worktree} push origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git -C ${root} push origin ${branch}`, worktree), { kind: "defer" });
  const nested = join(worktree, "nested");
  mkdirSync(nested);
  git(nested, "init", "-b", "main");
  writeFileSync(join(nested, "nested.txt"), "nested\n");
  git(nested, "add", "nested.txt");
  git(nested, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "nested");
  git(nested, "remote", "add", "origin", alternate);
  git(nested, "push", "origin", `main:${branch}`);
  git(nested, "switch", "-c", branch);
  mkdirSync(join(nested, "subdir"));
  const nestedAlias = join(worktree, "nested-alias");
  symlinkSync(join(nested, "subdir"), nestedAlias);
  assert.deepEqual(laneCommand(`git -C ${nested} push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`git -C ${nestedAlias}/.. push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`git -C ${worktree} -c alias.push=!false push`, worktree), { kind: "defer" });

  git(worktree, "remote", "set-url", "--push", "origin", alternate);
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "defer" });
  git(worktree, "remote", "set-url", "--delete", "--push", "origin", alternate);
  git(worktree, "remote", "set-url", "origin", alternate);
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "defer" });
  git(worktree, "remote", "set-url", "origin", `${bare} `);
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "defer" });
  git(worktree, "remote", "set-url", "origin", bare);
  git(worktree, "config", "push.followTags", "true");
  assert.equal(blockLaneForbiddenBash("git push --no-follow-tags", worktree, LANE_CONTEXT), undefined);
  assert.deepEqual(laneCommand("git push --follow-tags", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand("git push", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "push.followTags", "false");
  git(worktree, "config", "push.default", "matching");
  assert.deepEqual(laneCommand("git push", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "push.default", "simple");
  git(worktree, "config", "push.recurseSubmodules", "on-demand");
  assert.equal(blockLaneForbiddenBash("git push --no-recurse-submodules", worktree, LANE_CONTEXT), undefined);
  assert.deepEqual(laneCommand("git push", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "push.recurseSubmodules", "only");
  assert.deepEqual(laneCommand("git push", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "push.recurseSubmodules", "no");
  git(worktree, "config", "remote.origin.mirror", "true");
  assert.deepEqual(laneCommand("git push", worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "remote.origin.mirror", "false");
  git(worktree, "config", "remote.origin.push", `${branch}:refs/heads/other`);
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push origin ${branch}:refs/heads/${branch}`, worktree), { kind: "allow" });
  git(worktree, "config", "--unset", "remote.origin.push");
  git(worktree, "config", `branch.${branch}.pushRemote`, "origin");
  git(worktree, "config", "remote.pushDefault", "upstream");
  assert.deepEqual(laneCommand("git push", worktree), { kind: "allow" });
  git(worktree, "config", "--unset", `branch.${branch}.pushRemote`);
  git(worktree, "config", "remote.pushDefault", "origin");
  assert.deepEqual(laneCommand(`git remote get-url ${bare}`, worktree), { kind: "defer" });
});

test("lane authorizer allows one declared push branch without widening destinations", (t) => {
  const { root, primary, worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const declared = "agent/pr4";
  const context = { pushBranch: declared };
  git(worktree, "branch", declared);
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree, context), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push origin ${branch}:${declared}`, worktree, context), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push origin HEAD:refs/heads/${declared}`, worktree, context), { kind: "allow" });
  assert.deepEqual(laneCommand(`git push -u origin HEAD:${declared}`, worktree, context), {
    kind: "defer",
  });
  assert.deepEqual(laneCommand(`git push origin ${declared}`, worktree, context), { kind: "allow" });
  for (const command of [
    `git push origin ${declared}:main`,
    `git push origin --delete ${declared}`,
    `git push --del origin ${declared}`,
    `git push --de origin ${declared}`,
    `git push -vd origin ${declared}`,
    "git push --mi origin",
    `git push --force origin ${branch}:${declared}`,
    `git push --force-with-lease origin HEAD:${declared}`,
    `git push origin +${branch}:${declared}`,
    `git push origin :${declared}`,
    `git push backup HEAD:${declared}`,
    "git push origin other",
  ]) assert.deepEqual(laneCommand(command, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  }, command);
  for (const invalid of ["", "main", "master", "trunk", "HEAD", "refs/heads/main", "refs/tags/release", "agent branch", "agent/*", "agent:branch", "+agent"]) {
    const target = invalid === "" ? "agent-empty" : invalid;
    assert.deepEqual(laneCommand(`git push origin HEAD:${target}`, worktree, { pushBranch: invalid }), {
      kind: "deny",
      reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
    }, invalid);
  }
  assert.deepEqual(laneCommand(`git push origin ${branch}:${declared}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  const otherWorktree = join(root, "other-worktree");
  git(primary, "worktree", "add", "-b", "lane/other-99", otherWorktree, "main");
  assert.deepEqual(laneCommand(`git -C ${otherWorktree} push origin HEAD:${declared}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "remote", "set-head", "origin", "--delete");
  assert.deepEqual(laneCommand(`git push origin HEAD:${declared}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "remote", "set-head", "origin", "main");
  const tagOnly = "agent/tag-only";
  git(worktree, "tag", tagOnly);
  assert.deepEqual(laneCommand(`git push origin refs/tags/${tagOnly}:${declared}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push origin refs/tags/${tagOnly}:${branch}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`git push origin ${tagOnly}`, worktree, { pushBranch: tagOnly }), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "remote.origin.push", tagOnly);
  assert.deepEqual(laneCommand("git push", worktree, { pushBranch: tagOnly }), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "--unset", "remote.origin.push");
  git(worktree, "config", "remote.origin.push", `+${declared}:refs/heads/${declared}`);
  assert.deepEqual(laneCommand(`git push origin ${declared}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "--unset", "remote.origin.push");
  git(worktree, "config", "push.default", "upstream");
  git(worktree, "config", `branch.${declared}.merge`, "refs/heads/main");
  assert.deepEqual(laneCommand(`git push origin ${declared}`, worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", "--unset", "push.default");
  git(worktree, "config", `branch.${branch}.pushRemote`, "backup");
  git(worktree, "config", "push.default", "current");
  assert.deepEqual(laneCommand("git push", worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  git(worktree, "config", `branch.${branch}.pushRemote`, "origin");
  git(worktree, "config", "remote.origin.push", `:refs/heads/${declared}`);
  assert.deepEqual(laneCommand("git push", worktree, context), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
});

test("lane authorizer allows routine lane workflows without widening mutation scope", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  assert.deepEqual(laneCommand(`git rebase origin/main`, worktree), { kind: "allow" });
  git(worktree, "update-ref", "refs/origin/main", "HEAD");
  assert.deepEqual(laneCommand(`git rebase origin/main`, worktree), { kind: "defer" });
  git(worktree, "update-ref", "-d", "refs/origin/main");

  for (const command of [
    `gh pr create --repo example/project --head ${branch} --base main --title Example`,
    `gh pr create --head ${branch} --base main --title Example`,
    `gh pr create -R example/project --head ${branch} --base main --title Example --body $'line one\\nline two'`,
    `gh pr edit --repo example/project --title Example`,
    `git merge --ff-only origin/main`,
    `git merge --no-ff origin/main`,
    `git merge --no-edit origin/main`,
    `git -C ${worktree} merge --ff-only origin/main`,
    `git rebase origin/main`,
    `git -C ${worktree} rebase origin/main`,
    `git switch -C feature/example origin/main`,
    `sh -c 'git status --short'`,
    `sh -c 'gh run view 42 --log-failed'`,
    `bash -c 'gh pr view 42 --json number'`,
    "gh pr view 42",
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);

  for (const command of [
    "gh pr create --repo example/project --head other --base main --title Example",
    "gh pr create --head lane/test-42 --repo other/project --base main --title Example",
    "gh pr create --repo example/project --head lane/test-42 --base main --title Example --label {a,--repo=other/project}",
    "gh pr edit --repo example/project --title {x,42}",
    "gh pr edit 42 --repo example/project --title Example",
    "gh pr edit --repo example/project --remove-milestone 42",
    "gh pr edit --repo other/project --title Example",
    "gh pr edit --repo example/project --body-file /tmp/outside",
    "git merge --ff-only origin/other",
    "git rebase origin/other",
    "git rebase other",
    "git rebase --onto origin/main main",
    "git rebase --force-rebase origin/main",
    "git switch -C main origin/main",
    "git switch -C feature/example other",
    `sh -c 'git push origin ${branch}'`,
    `sh -c 'gh pr edit 42 --title Example'`,
    `sh -c 'gh api repos/example/project -XPUT'`,
    `CI=-XPUT sh -c 'gh api repos/example/project $CI'`,
    `git -C ~/project rm tracked.txt`,
    `'CI=1' gh pr edit --repo example/project --title Example`,
    `git\u00a0push origin ${branch}`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);

  const nestedCwd = join(worktree, "nested");
  mkdirSync(nestedCwd);
  writeFileSync(join(nestedCwd, "body.md"), "safe\n");
  BOUND_ORIGINS.set(nestedCwd, githubOrigin);
  assert.deepEqual(laneCommand("gh pr edit --repo example/project --body-file body.md", nestedCwd), { kind: "allow" });
  symlinkSync("/tmp/outside", join(nestedCwd, "outside.md"));
  assert.deepEqual(laneCommand("gh pr edit --repo example/project --body-file outside.md", nestedCwd), { kind: "defer" });

  writeFileSync(join(worktree, "bash"), "#!/bin/sh\nexit 0\n");
  assert.deepEqual(laneCommand("./bash -c 'gh pr view 42'", worktree), { kind: "defer" });
});

test("lane authorizer resolves a git -C repository only once", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const inside = join(worktree, "inside.txt");
  writeFileSync(inside, "inside\n");
  const bin = join(root, "bin");
  const counter = join(root, "git-calls");
  const realGit = execFileSync("sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  mkdirSync(bin);
  writeFileSync(join(bin, "git"), `#!/bin/sh\nprintf x >> ${counter}\nexec ${realGit} "$@"\n`, { mode: 0o755 });
  const previousPath = process.env.PATH;
  process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  assert.deepEqual(laneCommand(`git -C ${worktree} rm inside.txt`, worktree), { kind: "allow" });
  const calls = readFileSync(counter, "utf8").length;
  assert.ok(calls <= 55, `git -C authorization ran ${calls} Git subprocesses`);
});

test("lane authorizer allows the installed read-only PR snapshot script", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const agentDir = mkdtempSync(join(tmpdir(), "pi-agent-"));
  const script = join(agentDir, "git", "github.com", "gambtho", "gambtho-skills", "skills", "pr-closeout", "scripts", "pr_snapshot.sh");
  mkdirSync(join(agentDir, "git", "github.com", "gambtho", "gambtho-skills", "skills", "pr-closeout", "scripts"), { recursive: true });
  writeFileSync(script, "#!/usr/bin/env bash\n");
  const otherScript = join(agentDir, "git", "evil", "skills", "pr-closeout", "scripts", "pr_snapshot.sh");
  mkdirSync(join(agentDir, "git", "evil", "skills", "pr-closeout", "scripts"), { recursive: true });
  writeFileSync(otherScript, "#!/usr/bin/env bash\n");
  const previous = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = agentDir;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previous;
    rmSync(agentDir, { recursive: true, force: true });
  });

  assert.deepEqual(laneCommand(`bash ${script} --summary`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`bash ${script} --repo . --compact`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`bash ${script} --github-repo other/project`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash ${script} --repo /tmp`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash '${script}' --summary`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`bash '~/planted/pr_snapshot.sh'`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash '~'/planted/pr_snapshot.sh`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash "~"/planted/pr_snapshot.sh`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash $'\\x7e/planted/pr_snapshot.sh'`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash ${otherScript}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`bash ${join(worktree, "pr_snapshot.sh")}`, worktree), { kind: "defer" });
});

test("lane authorizer handles literal environment prefixes and conservative Bash units", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  git(worktree, "branch", "other");

  assert.deepEqual(laneCommand(`CI=1 git push origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`env CI=1 git push origin ${branch}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`env CI=1 --unset=TOKEN git push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`PATH=/tmp/evil git push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`HOME=/tmp/evil git push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`GIT_CONFIG_COUNT=1 git push origin ${branch}`, worktree), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneCommand(`TOKEN=$secret git push origin ${branch}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`CI=$(id) git push origin ${branch}`, worktree), {
    kind: "deny",
    reason: "run `git push` as its own command; an earlier command in this line could change what is pushed",
  });
  assert.deepEqual(laneCommand(`env CI=1 sh -c 'git push origin ${branch}'`, worktree), { kind: "defer" });
  assert.equal(
    blockLaneForbiddenBash(`git status --short && git push origin ${branch}`, worktree, LANE_CONTEXT),
    undefined,
  );
  for (const separator of ["&&", ";"]) {
    assert.deepEqual(laneUnits([
      `git push origin ${branch}`,
    ], worktree, {
      fullCommand: `shasum tracked.txt ${separator} git status --short ${separator} git log -1 ${separator} git push origin ${branch}`,
    }), { kind: "defer" });
  }
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `shasum tracked.txt ; git push origin ${branch}`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits([
    `git push origin main`,
  ], worktree, {
    fullCommand: `shasum tracked.txt && git push origin main`,
  }), {
    kind: "deny",
    reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
  });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git status --short && git push origin ${branch}`,
  }), { kind: "allow_units", units: [`git push origin ${branch}`] });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git remote set-url origin /tmp/elsewhere && git push origin ${branch}`,
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    "git remote set-url origin /tmp/elsewhere",
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git remote set-url origin /tmp/elsewhere && git push origin ${branch}`,
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git status --short | cat && git push origin ${branch}`,
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git push origin ${branch}`,
  }), { kind: "allow_units", units: [`git push origin ${branch}`] });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree), { kind: "allow_units", units: [`git push origin ${branch}`] });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `CI=1 git push origin ${branch}`,
  }), { kind: "allow_units", units: [`git push origin ${branch}`] });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `git branch -m renamed && git push origin ${branch}`,
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    "git switch other",
    "git push",
  ], worktree, {
    fullCommand: "git switch other && git push",
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    "rm .git",
    "git push",
  ], worktree, {
    fullCommand: "rm .git && git push",
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    "cd /tmp/other",
    "rm notes.txt",
  ], worktree, {
    fullCommand: "cd /tmp/other && rm notes.txt",
  }), { kind: "defer" });
  git(worktree, "config", "core.fsmonitor", "true");
  for (const prefix of ["git status --short", "git diff --check", "git add tracked.txt", "git commit -m ready"]) assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, {
    fullCommand: `${prefix} && git push origin ${branch}`,
  }), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" }, prefix);
  git(worktree, "config", "core.fsmonitor", "false");
  assert.deepEqual(laneUnits([
    `echo $(git push origin ${branch})`,
  ], worktree), { kind: "deny", reason: "run `git push` as its own command; an earlier command in this line could change what is pushed" });
  assert.deepEqual(laneUnits([
    `git push origin ${branch}`,
  ], worktree, { forwarded: true }), { kind: "defer" });
});

test("lane authorizer does not trust inherited Git repository variables", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const outside = join(root, "outside.txt");
  writeFileSync(outside, "outside\n");
  const previousDir = process.env.GIT_DIR;
  const previousTree = process.env.GIT_WORK_TREE;
  process.env.GIT_DIR = git(worktree, "rev-parse", "--absolute-git-dir");
  process.env.GIT_WORK_TREE = root;
  try {
    assert.deepEqual(laneCommand("rm outside.txt", root), { kind: "defer" });
    assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), {
      kind: "deny",
      reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
    });
  } finally {
    if (previousDir === undefined) delete process.env.GIT_DIR;
    else process.env.GIT_DIR = previousDir;
    if (previousTree === undefined) delete process.env.GIT_WORK_TREE;
    else process.env.GIT_WORK_TREE = previousTree;
  }
});

test("lane authorizer allows canonical existing deletion only in registered roots", (t) => {
  const { root, primary, worktree } = setupLinkedWorktree(t);
  const inside = join(worktree, "inside.txt");
  const outside = join(root, "outside.txt");
  const scratch = join(root, "scratch");
  const other = join(root, "other");
  writeFileSync(inside, "inside\n");
  writeFileSync(outside, "outside\n");
  mkdirSync(scratch);
  mkdirSync(other);
  mkdirSync(join(worktree, "directory"));
  mkdirSync(join(worktree, ".venv"));
  writeFileSync(join(scratch, "artifact.txt"), "artifact\n");
  mkdirSync(join(scratch, ".git"));
  writeFileSync(join(scratch, ".git", "config"), "[core]\n");
  writeFileSync(join(other, "artifact.txt"), "artifact\n");
  const externalLink = join(root, "external-link");
  const worktreeAlias = join(root, "worktree-alias");
  symlinkSync(inside, externalLink);
  symlinkSync(worktree, worktreeAlias);
  symlinkSync(outside, join(worktree, "outside-link"));
  symlinkSync(root, join(worktree, "outside-dir"));
  const nestedMeta = join(worktree, "nested-meta");
  mkdirSync(join(nestedMeta, ".git"), { recursive: true });
  writeFileSync(join(nestedMeta, ".git", "config"), "[core]\n");
  symlinkSync(join(nestedMeta, ".git"), join(worktree, "metadata-alias"));

  assert.deepEqual(laneCommand("rm inside.txt", worktree), { kind: "allow" });
  git(worktree, "remote", "set-head", "origin", "--delete");
  assert.deepEqual(laneCommand("rm inside.txt", worktree), { kind: "allow" });
  git(worktree, "remote", "set-head", "origin", "main");
  assert.deepEqual(laneCommand("rm inside.txt", worktreeAlias), { kind: "allow" });
  assert.deepEqual(laneCommand("git rm tracked.txt", worktree), { kind: "allow" });
  writeFileSync(join(worktree, ":^tracked.txt"), "literal\n");
  assert.deepEqual(laneCommand("git rm :^tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git rm -rf directory", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git -C ${worktree} rm inside.txt`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`rm -- ${inside}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("rm ~/artifact", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm ~fred/artifact", worktree), { kind: "defer" });
  const literalHomeDirectory = join(worktree, "~", "victim");
  mkdirSync(literalHomeDirectory, { recursive: true });
  writeFileSync(join(literalHomeDirectory, "tracked.txt"), "literal\n");
  assert.deepEqual(laneCommand("git -C ~/victim rm tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm ${outside}`, primary), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm ${join(scratch, "artifact.txt")}`, worktree), { kind: "defer" });
  const previousHome = process.env.HOME;
  const testHome = realpathSync(mkdtempSync(join(tmpdir(), "pi-lane-home-")));
  process.env.HOME = testHome;
  t.after(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    rmSync(testHome, { recursive: true, force: true });
  });
  const scratchParent = join(homedir(), "lanes-test");
  const conventionalRoot = join(scratchParent, SESSION_NAME);
  mkdirSync(conventionalRoot, { recursive: true });
  const conventionalScratch = join(conventionalRoot, "artifact.txt");
  writeFileSync(conventionalScratch, "lane scratch\n");
  t.after(() => rmSync(conventionalRoot, { recursive: true, force: true }));
  assert.deepEqual(laneCommand(`rm ${conventionalScratch}`, worktree), { kind: "allow" });
  mkdirSync(join(conventionalRoot, ".git"));
  writeFileSync(join(conventionalRoot, ".git", "config"), "protected\n");
  assert.deepEqual(laneCommand(`rm ${join(conventionalRoot, ".git", "config")}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm -rf ${join(conventionalRoot, ".git")}`, worktree), { kind: "defer" });
  mkdirSync(join(conventionalRoot, ".GIT"));
  assert.deepEqual(laneCommand(`rm -rf ${join(conventionalRoot, ".GIT")}`, worktree), { kind: "defer" });
  const numericScratchRoot = join(scratchParent, "42-other-project");
  mkdirSync(numericScratchRoot, { recursive: true });
  const numericScratch = join(numericScratchRoot, "artifact.txt");
  writeFileSync(numericScratch, "other lane\n");
  t.after(() => rmSync(numericScratchRoot, { recursive: true, force: true }));
  assert.deepEqual(laneCommand(`rm ${numericScratch}`, worktree), { kind: "defer" });
  const prefixScratchRoot = join(scratchParent, `${SESSION_NAME}-other-project`);
  mkdirSync(prefixScratchRoot, { recursive: true });
  const prefixScratch = join(prefixScratchRoot, "artifact.txt");
  writeFileSync(prefixScratch, "other lane\n");
  assert.deepEqual(laneCommand(`rm ${prefixScratch}`, worktree), { kind: "allow" });
  assert.throws(() => registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, "/"), /filesystem root/);
  const unregister = registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, scratch);
  assert.deepEqual(laneCommand(`rm ${join(scratch, "artifact.txt")}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`rm ${join(scratch, ".git", "config")}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm ${externalLink}`, worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand(`rm ${join(scratch, "artifact.txt")}`, worktree, {
    ...LANE_CONTEXT,
    sessionId: "other-session",
    env: { ...LANE_ENV, REX_BLOCK: "other-block" },
  }), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm ${join(other, "artifact.txt")}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm ${scratch}`, worktree), { kind: "defer" });
  const unregisterAgain = registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, scratch);
  unregister();
  assert.deepEqual(laneCommand(`rm ${join(scratch, "artifact.txt")}`, worktree), { kind: "allow" });
  unregister();
  unregisterAgain();
  assert.deepEqual(laneCommand(`rm ${join(scratch, "artifact.txt")}`, worktree), { kind: "defer" });

  const replacement = join(root, "replacement-scratch");
  mkdirSync(replacement);
  const replacementDisposer = registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, replacement);
  rmSync(replacement, { recursive: true });
  mkdirSync(replacement);
  writeFileSync(join(replacement, "artifact.txt"), "replacement\n");
  assert.deepEqual(laneCommand(`rm ${join(replacement, "artifact.txt")}`, worktree), { kind: "defer" });
  const replacementAgainDisposer = registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, replacement);
  replacementDisposer();
  assert.deepEqual(laneCommand(`rm ${join(replacement, "artifact.txt")}`, worktree), { kind: "allow" });
  replacementAgainDisposer();

  const stale = join(root, "stale-scratch");
  mkdirSync(stale);
  writeFileSync(join(stale, "artifact.txt"), "old\n");
  const staleFirst = registerLaneScratchRoot({
    sessionId: "session-42", sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, stale);
  rmSync(stale, { recursive: true });
  mkdirSync(stale);
  writeFileSync(join(stale, "artifact.txt"), "replacement\n");
  const staleSecond = registerLaneScratchRoot({
    sessionId: "session-42", sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, stale);
  staleSecond();
  const staleCurrent = registerLaneScratchRoot({
    sessionId: "session-42", sessionName: SESSION_NAME,
    rexBlock: LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, stale);
  staleFirst();
  assert.deepEqual(laneCommand(`rm ${join(stale, "artifact.txt")}`, worktree), { kind: "allow" });
  staleCurrent();

  assert.deepEqual(laneCommand("rm metadata-alias/config", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm -rf nested-meta", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm outside-link", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm outside-dir/outside.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm directory", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm -rf directory", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm -rf .venv", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("rm -rf outside-dir", worktree), { kind: "defer" });
  const venvAlias = join(root, "venv-alias");
  mkdirSync(venvAlias);
  symlinkSync(venvAlias, join(worktree, ".venv-link"));
  assert.deepEqual(laneCommand("rm -rf .venv-link", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm missing", worktree), { kind: "defer" });
});

test("lane authorizer allows routine operations in its three owned temp roots", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const laneNumber = SESSION_NAME.split("-").at(-1);
  const sessionRoot = join(tmpdir(), `${SESSION_NAME}-${process.pid}`);
  const numberedRoot = join(tmpdir(), `lanes-${laneNumber}-${process.pid}`);
  const foreignProjectRoot = join(tmpdir(), `lanes-review-${laneNumber}-${process.pid}-venv`);
  const previousHome = process.env.HOME;
  const testHome = realpathSync(mkdtempSync(join(tmpdir(), "pi-lane-temp-home-")));
  process.env.HOME = testHome;
  const foreignProjectHomeRoot = join(testHome, "lanes-test", "other-42-venv");
  const numberedHomeRoot = join(testHome, "lanes-test", `${laneNumber}-venv`);
  for (const root of [sessionRoot, numberedRoot, foreignProjectRoot, foreignProjectHomeRoot, numberedHomeRoot]) mkdirSync(root, { recursive: true });
  for (const root of [sessionRoot, foreignProjectRoot, numberedHomeRoot]) {
    mkdirSync(join(root, "bin"));
    writeFileSync(join(root, "bin", "python"), "#!/bin/sh\n", { mode: 0o755 });
  }
  const externalPackage = join(testHome, "external-package");
  mkdirSync(externalPackage);
  symlinkSync(externalPackage, join(worktree, "linked-package"));
  t.after(() => {
    rmSync(sessionRoot, { recursive: true, force: true });
    rmSync(numberedRoot, { recursive: true, force: true });
    rmSync(join(testHome, "lanes-test"), { recursive: true, force: true });
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    rmSync(testHome, { recursive: true, force: true });
  });

  for (const command of [
    `rm -rf ${sessionRoot}`,
    `rm -rf ${sessionRoot}-missing`,
    `uv venv ${sessionRoot}`,
    "uv venv .venv",
    "python -m venv .venv",
    `${sessionRoot}/bin/python -m pip install .`,
    `uv pip install --python ${sessionRoot}/bin/python -e '.[relay,teams]' playwright`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);

  for (const command of [
    `rm -rf ${join(tmpdir(), `other-${process.pid}`)}`,
    `rm -rf ${sessionRoot}/../outside-${process.pid}`,
    `mkdir -p ${sessionRoot}*`,
    `mkdir -p ${numberedRoot}/nested`,
    `uv venv ${foreignProjectRoot}`,
    `python -m venv ${foreignProjectHomeRoot}`,
    `python -m venv ${numberedHomeRoot}`,
    `${numberedHomeRoot}/bin/python -m pip install '.[relay,teams]'`,
    `python -m venv ${join(tmpdir(), `${SESSION_NAME}0-${process.pid}`)}`,
    `${sessionRoot}/bin/python -m pip install /tmp/outside-${process.pid}`,
    `${sessionRoot}/bin/python -m pip install --report /tmp/outside-${process.pid}.json .`,
    `uv venv --cache-dir /tmp/outside-${process.pid} ${sessionRoot}`,
    `uv venv --python /usr/bin/python3 ${sessionRoot}`,
    `uv venv -p3.12 ${sessionRoot}`,
    `python -m venv ${join(tmpdir(), `lanes-review-${Number(laneNumber) + 1}-venv`)}`,
    `python -m venv ${join(tmpdir(), `lanes-review-${Number(laneNumber) + 1}-${laneNumber}-venv`)}`,
    `python -m venv ${join(testHome, "lanes-test", `${laneNumber}0-venv`)}`,
    "python -m venv .venv/child",
    `./uv venv ${sessionRoot}`,
    `./python -m venv ${sessionRoot}`,
    `${sessionRoot}/bin/python -m pip install ./linked-package`,
    `${sessionRoot}/bin/python -m pip install -t/tmp/outside-${process.pid} playwright`,
    `${sessionRoot}/bin/python -m pip install -t${numberedRoot} playwright`,
    `${sessionRoot}/bin/python -m pip install --target ${numberedRoot} playwright`,
    `${sessionRoot}/bin/python -m pip install --unknown-option playwright`,
    `${sessionRoot}/bin/python -m pip uninstall package`,
    `${join(tmpdir(), "python") } -m pip install .`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);

  for (const action of [
    `git rebase origin/main`,
    `git merge --ff-only origin/main`,
  ]) for (const suffix of [
    `git status --short`,
    `git grep pattern -- tests`,
    `git rev-parse HEAD`,
  ]) assert.deepEqual(laneUnits([action], worktree, {
    fullCommand: `${action} && ${suffix}`,
  }), { kind: "allow_units", units: [action] }, `${action} && ${suffix}`);
  for (const prefix of [
    `git status --short`,
    `git grep pattern -- tests`,
    `git rev-parse HEAD`,
  ]) assert.deepEqual(laneUnits([`git merge --ff-only origin/main`], worktree, {
    fullCommand: `${prefix} && git merge --ff-only origin/main`,
  }), { kind: "allow_units", units: [`git merge --ff-only origin/main`] }, prefix);

  assert.deepEqual(laneUnits([`git rebase origin/other`], worktree, {
    fullCommand: `git rebase origin/other && git status --short`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits([`git merge --ff-only origin/main`], worktree, {
    fullCommand: `git config user.name other && git merge --ff-only origin/main`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits([`git merge --ff-only origin/main`], worktree, {
    fullCommand: `git grep --open-files-in-pager=/tmp/retarget needle && git merge --ff-only origin/main`,
  }), { kind: "defer" });

  const outside = join(testHome, `outside-${process.pid}`);
  mkdirSync(outside);
  symlinkSync(outside, join(sessionRoot, "escape"));
  assert.deepEqual(laneCommand(`rm -rf ${sessionRoot}/escape`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm -rf ${sessionRoot} /tmp/outside-${process.pid}`, worktree), { kind: "defer" });
  rmSync(join(worktree, ".venv"), { recursive: true, force: true });
  symlinkSync(outside, join(worktree, ".venv"));
  assert.deepEqual(laneCommand("python -m venv .venv", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("rm -rf .venv", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("uv pip install -e .", worktree, {
    env: { ...LANE_ENV, UV_PROJECT_ENVIRONMENT: sessionRoot },
  }), { kind: "defer" });
  assert.deepEqual(laneCommand(`uv pip install --python ${sessionRoot}/bin/python -e .`, worktree, {
    env: { ...LANE_ENV, UV_PYTHON: "/usr/bin/python3" },
  }), { kind: "defer" });
  for (const separator of ["&&", ";"]) assert.deepEqual(laneUnits([
    `rm -rf ${sessionRoot}`,
    `uv venv ${sessionRoot}`,
    `uv pip install -e '.[relay,teams]'`,
  ], worktree, {
    env: { ...LANE_ENV, VIRTUAL_ENV: sessionRoot },
    fullCommand: `rm -rf ${sessionRoot} ${separator} uv venv ${sessionRoot} ${separator} uv pip install -e '.[relay,teams]'`,
  }), {
    kind: "allow_units",
    units: [
      `rm -rf ${sessionRoot}`,
      `uv venv ${sessionRoot}`,
      `uv pip install -e '.[relay,teams]'`,
    ],
  });
  assert.deepEqual(laneUnits(["uv pip install -e ."], worktree, {
    fullCommand: `uv venv ${sessionRoot} && uv pip install -e .`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits([
    `rm -rf /tmp/outside-${process.pid}`,
    `uv venv ${sessionRoot}`,
  ], worktree, {
    fullCommand: `rm -rf /tmp/outside-${process.pid} && uv venv ${sessionRoot}`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits(["uv pip install -e ."], worktree, {
    fullCommand: `uv pip install -e . && uv venv ${sessionRoot}`,
  }), { kind: "defer" });
});

test("lane authorizer permits fully owned command chains and rejects risky segments", (t) => {
  const { root, primary, worktree, bare } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const previousGhHost = process.env.GH_HOST;
  process.env.GH_HOST = "github.com";
  const previousHome = process.env.HOME;
  const testHome = realpathSync(mkdtempSync(join(tmpdir(), "pi-lane-chain-home-")));
  process.env.HOME = testHome;
  const homeTemp = join(testHome, "lanes-test");
  mkdirSync(homeTemp, { recursive: true });
  const ownVenv = join(homeTemp, `${SESSION_NAME}-venv`);
  const ownLive = join(homeTemp, `${SESSION_NAME}-live`);
  mkdirSync(ownVenv);
  mkdirSync(ownLive);
  mkdirSync(join(worktree, "tools", "x"), { recursive: true });
  mkdirSync(join(worktree, "tests"));
  writeFileSync(join(worktree, "tools", "x", "a.sh"), "#!/bin/sh\n");
  t.after(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    if (previousGhHost === undefined) delete process.env.GH_HOST;
    else process.env.GH_HOST = previousGhHost;
    rmSync(testHome, { recursive: true, force: true });
  });

  const expectedAllow = (fullCommand, askingUnits) => assert.deepEqual(laneUnits(askingUnits, worktree, {
    fullCommand,
    env: { ...LANE_ENV },
  }), { kind: "allow_units", units: askingUnits }, fullCommand);

  const reviewHelp = `gh pr review --help | head -120; gh pr view 813 --repo example/project --json url,headRefOid,headRefName,baseRefName,isDraft,reviewDecision,mergeStateStatus`;
  expectedAllow(reviewHelp, ["gh pr review --help"]);

  const environment = `which lane || true; lane --help >/dev/null 2>&1 && echo lane-ok || true; /usr/bin/printenv HOME; ls -la ~/.lanes 2>/dev/null | head`;
  assert.deepEqual(laneCommand("/usr/bin/printenv HOME", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("printenv PATH", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("sort -o outside tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("sort -S 1 --compress-program=./helper tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("sort --out=outside tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("sort --o=outside tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("sort -nooutside tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("sort -S 1 --comp=./helper tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("/tmp/head tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view 42 --repo other/project", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view 42 -Rother/project", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view https://github.com/other/project/pull/42", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view other/project#42", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view --json number --template https://github.com/example/project/pull/1 https://github.com/other/project/pull/42", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh api --method GET repos/example/project/pulls/42", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("gh api --method GET repos/example/project/../../other/project/issues/1", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh api --method GET repos/example/project/%2e%2e/%2e%2e/other/project/issues/1", worktree), { kind: "defer" });
  expectedAllow(environment, ["/usr/bin/printenv HOME"]);

  const venv = `rm -rf ${ownVenv} && uv venv ${ownVenv} && uv pip install --python ${ownVenv}/bin/python .`;
  expectedAllow(venv, [
    `rm -rf ${ownVenv}`,
    `uv venv ${ownVenv}`,
    `uv pip install --python ${ownVenv}/bin/python .`,
  ]);

  const rename = `mv tools/x/a.sh tools/x/a.conf && rg -n 'a\\.sh|a\\.conf' tools/x tests/y.bats`;
  expectedAllow(rename, ["mv tools/x/a.sh tools/x/a.conf"]);
  assert.deepEqual(laneCommand("cp tools/x/a.conf tools/x/a.copy", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("cp tools/x/a.conf .git", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("mv .git tools/x/git-metadata", worktree), { kind: "defer" });
  writeFileSync(join(ownVenv, "unused"), "source\n");
  assert.deepEqual(laneCommand(`mv ${ownVenv}/unused ${ownVenv}/moved`, worktree), { kind: "allow" });
  writeFileSync(join(ownVenv, "tilde-source"), "source\n");
  assert.deepEqual(laneCommand(`mv ~/lanes-test/${SESSION_NAME}-venv/tilde-source ~/lanes-test/${SESSION_NAME}-venv/tilde-moved`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`cp tools/x/a.conf ${join(homeTemp, "43-venv")}`, worktree), { kind: "defer" });

  const cleanup = `realpath ${ownLive} && test -d ${ownLive} && rm -rf ${ownLive}`;
  expectedAllow(cleanup, [`rm -rf ${ownLive}`]);

  writeFileSync(join(worktree, "unpushed.txt"), "unpushed\n");
  git(worktree, "add", "unpushed.txt");
  git(worktree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "unpushed");
  git(worktree, "remote", "set-url", "origin", bare);
  BOUND_ORIGINS.set(worktree, bare);
  git(worktree, "push", "origin", `--delete`, `lane/${SESSION_NAME}`);
  assert.deepEqual(laneCommand(`git -C ${primary} commit --amend --no-edit`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("git commit --amend -m amended", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git commit --amend --no-edit --no-verify", worktree), { kind: "defer" });
  git(worktree, "push", "origin", "HEAD:refs/heads/untracked");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  git(worktree, "push", "origin", "--delete", "untracked");
  git(worktree, "push", "origin", "HEAD:refs/heads/published");
  git(worktree, "fetch", "origin", "published:refs/remotes/origin/published");
  git(worktree, "config", `branch.lane/${SESSION_NAME}.merge`, "refs/heads/published");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree, { pushBranch: "published" }), { kind: "defer" });
  git(worktree, "push", "origin", `HEAD:refs/heads/lane/${SESSION_NAME}`);
  git(worktree, "config", `branch.lane/${SESSION_NAME}.merge`, "refs/heads/missing");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  git(worktree, "push", "origin", "--delete", `lane/${SESSION_NAME}`);
  git(worktree, "push", "origin", "--delete", "published");
  git(worktree, "config", `branch.lane/${SESSION_NAME}.merge`, `refs/heads/lane/${SESSION_NAME}`);
  assert.deepEqual(laneUnits(["git merge --ff-only origin/main", "cp tracked.txt incoming/victim"], worktree, {
    fullCommand: "git merge --ff-only origin/main && cp tracked.txt incoming/victim",
  }), { kind: "defer" });
  assert.deepEqual(laneUnits(["git merge --ff-only origin/main", `mkdir ${ownVenv}/incoming/created`], worktree, {
    fullCommand: `git merge --ff-only origin/main && mkdir ${ownVenv}/incoming/created`,
  }), { kind: "defer" });
  const amend = "git commit --amend --no-edit && git status --short && git log -1 --format=%H && git diff --stat origin/main...HEAD";
  expectedAllow(amend, ["git commit --amend --no-edit"]);

  assert.deepEqual(laneUnits(["gh pr review --approve"], worktree, {
    fullCommand: "head -1 tracked.txt; gh pr review --approve",
  }), { kind: "defer" });
  assert.deepEqual(laneCommand("printenv", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("printenv GITHUB_TOKEN", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm -rf ${join(root, "outside")}`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`rm -rf ${ownLive}/../outside`, worktree), { kind: "defer" });
  const foreignTemp = join(homeTemp, "43-venv");
  mkdirSync(foreignTemp);
  assert.deepEqual(laneCommand(`mv tools/x/a.sh ${foreignTemp}`, worktree), { kind: "defer" });
  const escape = join(root, "escape");
  mkdirSync(escape);
  symlinkSync(escape, join(worktree, "escape"));
  assert.deepEqual(laneCommand("rm -rf escape", worktree), { kind: "defer" });
  const copyDestination = join(worktree, "copy-destination");
  mkdirSync(copyDestination);
  const externalCopy = join(root, "external-copy");
  writeFileSync(externalCopy, "external\n");
  symlinkSync(externalCopy, join(copyDestination, "tracked.txt"));
  assert.deepEqual(laneCommand("cp tracked.txt copy-destination", worktree), { kind: "defer" });
  const nestedMove = join(worktree, "nested-move");
  mkdirSync(join(nestedMove, ".git"), { recursive: true });
  assert.deepEqual(laneCommand("mv nested-move moved", worktree), { kind: "defer" });
  mkdirSync(join(worktree, "bundle"));
  symlinkSync(externalCopy, join(worktree, "bundle", "tracked.txt"));
  mkdirSync(join(worktree, "destination"));
  assert.deepEqual(laneUnits(["mv bundle destination", "cp tracked.txt destination/bundle"], worktree, {
    fullCommand: "mv bundle destination && cp tracked.txt destination/bundle",
  }), { kind: "defer" });
  assert.deepEqual(laneUnits(["cp tracked.txt copied.txt"], worktree, {
    fullCommand: "cp tracked.txt copied.txt && /tmp/lane --help",
  }), { kind: "defer" });
  const nestedMetadata = join(worktree, "nested-metadata");
  mkdirSync(join(nestedMetadata, ".git"), { recursive: true });
  writeFileSync(join(nestedMetadata, ".git", "config"), "metadata\n");
  symlinkSync(join(nestedMetadata, ".git"), join(worktree, "metadata-alias"));
  assert.deepEqual(laneCommand("cp tracked.txt metadata-alias/config", worktree), { kind: "defer" });

  const pushed = git(worktree, "rev-parse", "HEAD");
  git(worktree, "remote", "set-url", "origin", bare);
  git(worktree, "push", "origin", "HEAD:refs/heads/lane/test-42");
  git(worktree, "fetch", "origin", "lane/test-42:refs/remotes/origin/lane/test-42");
  assert.equal(git(worktree, "rev-parse", "HEAD"), pushed);
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  writeFileSync(join(worktree, "ahead.txt"), "ahead\n");
  git(worktree, "add", "ahead.txt");
  git(worktree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "ahead");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  assert.deepEqual(laneUnits(["git commit --amend --no-edit", "git merge --ff-only origin/main"], worktree, {
    fullCommand: "git commit --amend --no-edit && git merge --ff-only origin/main",
  }), { kind: "defer" });
  assert.deepEqual(laneUnits(["git push", "git commit --amend --no-edit"], worktree, {
    fullCommand: "git push && git commit --amend --no-edit",
  }), { kind: "defer" });
  git(worktree, "config", "--unset", `branch.lane/${SESSION_NAME}.remote`);
  git(worktree, "config", "--unset", `branch.lane/${SESSION_NAME}.merge`);
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  writeFileSync(join(worktree, "behind.txt"), "behind\n");
  git(worktree, "add", "behind.txt");
  git(worktree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "remote-ahead");
  const remoteAhead = git(worktree, "rev-parse", "HEAD");
  git(worktree, "push", "origin", "HEAD:refs/heads/lane/test-42");
  git(worktree, "fetch", "origin", "lane/test-42:refs/remotes/origin/lane/test-42");
  git(worktree, "reset", "--hard", pushed);
  assert.notEqual(git(worktree, "rev-parse", "refs/remotes/origin/lane/test-42"), git(worktree, "rev-parse", "HEAD"));
  assert.equal(git(worktree, "rev-parse", "refs/remotes/origin/lane/test-42"), remoteAhead);
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
});

test("lane authorizer does not amend commits already published in remote history", (t) => {
  const { primary, worktree } = setupLinkedWorktree(t);
  git(worktree, "push", "origin", "--delete", `lane/${SESSION_NAME}`);
  writeFileSync(join(primary, "advanced.txt"), "advanced\n");
  git(primary, "add", "advanced.txt");
  git(primary, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "advance");
  git(primary, "push", "origin", "main");
  git(worktree, "fetch", "origin", "main:refs/remotes/origin/main");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
});

test("lane authorizer ignores unrelated remote pull refs unavailable locally", (t) => {
  const { root, worktree, bare } = setupLinkedWorktree(t);
  git(worktree, "push", "origin", "--delete", `lane/${SESSION_NAME}`);
  writeFileSync(join(worktree, "unpushed.txt"), "unpushed\n");
  git(worktree, "add", "unpushed.txt");
  git(worktree, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "unpushed");
  const foreign = join(root, "foreign");
  git(root, "clone", bare, foreign);
  git(foreign, "switch", "-c", "foreign");
  writeFileSync(join(foreign, "foreign.txt"), "foreign\n");
  git(foreign, "add", "foreign.txt");
  git(foreign, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "foreign");
  git(foreign, "push", "origin", "HEAD:refs/pull/999/head");
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "allow" });
});

test("lane authorizer permits wrappers and own-PR operations without widening writes", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  git(worktree, "branch", "other");
  const bin = join(root, "bin");
  const fakeGh = join(bin, "gh");
  mkdirSync(bin);
  writeFileSync(fakeGh, "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"nameWithOwner\":\"example/project\"}}'\n", { mode: 0o755 });
  const previousPath = process.env.PATH;
  process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });

  for (const command of [
    `git push -u origin ${branch}`,
    `gh pr create --head ${branch} --base main --title Example`,
    `gh pr edit 42 --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'`,
    `gh api repos/example/project/pulls/42/comments/7/replies -f body=Ready`,
    `env -u OLD HOME=/tmp/lane gh pr edit --repo example/project --body Ready`,
    `command gh pr edit --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'`,
    `builtin gh pr comment --repo example/project --body Ready`,
    `env CI=1 gh pr ready --repo example/project`,
    `gh pr ready --help`,
    `python -m pip show developerlanes`,
    `python3 -m pip show developerlanes --files`,
    `env HOME=/tmp/lane python -m pip show developerlanes`,
    `env echo routine`,
    `env CI=1 git push origin ${branch}`,
    `command git push origin ${branch}`,
    `command pwd`,
    `builtin printf '%s' routine`,
    `printenv | grep '^PI_PROVIDER$'`,
    `rg -n 'git branch -m renamed' tests`,
    `export PI_TEST_HOST_ROOT=/tmp/pi`,
    `gh api -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);

  assert.deepEqual(laneCommand(`gh pr create --head ${branch} --base main --title Example`, worktree, {
    env: { ...LANE_ENV, GH_REPO: "other/project" },
  }), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr view 42", worktree, {
    env: { ...LANE_ENV, GH_REPO: "other/project" },
  }), { kind: "defer" });

  mkdirSync(join(worktree, ".venv", "bin"), { recursive: true });
  const worktreePip = join(worktree, ".venv", "bin", "pip");
  writeFileSync(worktreePip, "#!/bin/sh\n", { mode: 0o755 });
  symlinkSync(process.execPath, join(worktree, ".venv", "bin", "python"));
  assert.deepEqual(laneCommand(`.venv/bin/pip install .`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`.venv/bin/python -m pip install .`, worktree), { kind: "allow" });
  const foreignPip = join(root, "foreign", "pip"); mkdirSync(join(root, "foreign"), { recursive: true }); writeFileSync(foreignPip, "#!/bin/sh\n", { mode: 0o755 });
  rmSync(worktreePip);
  symlinkSync(foreignPip, worktreePip);
  assert.deepEqual(laneCommand(`.venv/bin/pip install .`, worktree), { kind: "defer" });
  rmSync(worktreePip);
  writeFileSync(worktreePip, "#!/bin/sh\n", { mode: 0o755 });
  assert.deepEqual(laneCommand("pip install .", worktree, {
    env: { ...LANE_ENV, VIRTUAL_ENV: join(worktree, ".venv"), PATH: `${join(worktree, ".venv", "bin")}:${process.env.PATH ?? ""}` },
  }), { kind: "allow" });
  const nested = join(worktree, "nested"); mkdirSync(nested, { recursive: true });
  assert.deepEqual(laneCommand("pip install .", nested, {
    env: { ...LANE_ENV, VIRTUAL_ENV: join(worktree, ".venv"), PATH: "../.venv/bin:/usr/bin:/bin" },
  }), { kind: "allow" });
  assert.deepEqual(laneCommand(`.venv/bin/pip install ${join(root, "foreign")}`, worktree), { kind: "defer" });
  const blockedPip = join(worktree, ".venv", "blocked", "pip"); mkdirSync(join(worktree, ".venv", "blocked")); writeFileSync(blockedPip, "#!/bin/sh\n", { mode: 0o644 });
  assert.deepEqual(laneCommand("pip install .", worktree, {
    env: { ...LANE_ENV, VIRTUAL_ENV: join(worktree, ".venv"), PATH: `${join(worktree, ".venv", "blocked")}:${join(root, "foreign")}` },
  }), { kind: "defer" });
  assert.deepEqual(laneCommand(`${foreignPip} install .`, worktree, {
    env: { ...LANE_ENV, VIRTUAL_ENV: join(worktree, ".venv"), PATH: `${join(worktree, ".venv", "bin")}:${process.env.PATH ?? ""}` },
  }), { kind: "defer" });

  for (const command of [
    `gh pr create --head other --base main --title Example`,
    `gh pr edit 43 --repo example/project --body Foreign`,
    `gh pr edit 42 --repo example/project --add-reviewer other-user`,
    `gh api repos/other/project/pulls/42/comments/7/replies -f body=Ready`,
    `gh api repos/example/project/pulls/43/comments/7/replies -f body=Ready`,
    `gh api repos/example/project/pulls/42/comments/7/replies -F body=@secret`,
    `env gh pr edit 43 --repo example/project --body Foreign`,
    `command gh pr close --repo example/project`,
    `env && grep '^HERDR_'`,
    `env echo x > /tmp/lane-output`,
    `env PATH=/tmp/evil git push origin ${branch}`,
    `gh api --hostname other.example -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot'`,
    `gh api -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot' --input payload.json`,
    `env gh pr edit --repo example/project --title {x,42}`,
    `env | grep .`,
    `printenv | grep ''`,
    `rg --pre ./writer -n 'git branch -m renamed' tests`,
    `export PI_TEST_HOST_ROOT=$(id)`,
    `builtin gh api repos/example/project/pulls/42 -X PATCH -f state=closed`,
    `gh api -X POST repos/other/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
  assert.equal(blockLaneForbiddenBash(`env gh pr merge 42`, worktree, LANE_CONTEXT).reason, "lanes never merge; Tom merges");
  for (const command of [`m=merge; gh pr $m 42`, `for m in merge; do gh pr "$m" 42; done`]) assert.equal(
    blockLaneForbiddenBash(command, worktree, LANE_CONTEXT).reason,
    "opaque shell syntax could hide a merge or push",
  );
  assert.equal(blockLaneForbiddenBash(`builtin git push origin main`, worktree, LANE_CONTEXT).reason, "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead");
  assert.deepEqual(laneUnits([
    `env gh pr comment --repo example/project --body Ready`,
  ], worktree, {
    fullCommand: `command git switch other && env gh pr comment --repo example/project --body Ready`,
  }), { kind: "defer" });
  assert.deepEqual(laneCommand(`git push origin ${branch}`, worktree), { kind: "allow" });
  for (const separator of ["&&", ";"]) assert.deepEqual(laneUnits([
    "gh pr edit 42 --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'",
  ], worktree, {
    fullCommand: `gh pr view 42 ${separator} gh pr edit 42 --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'`,
  }), {
    kind: "allow_units",
    units: ["gh pr edit 42 --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'"],
  });
});

test("lane authorizer permits resolving only review threads owned by the lane PR", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin");
  mkdirSync(bin);
  const fakeGh = join(bin, "gh");
  writeFileSync(fakeGh, `#!/bin/sh
if [ "$1 $2" = "pr view" ] && [ "$3" != "lane/test-42" ]; then exit 1; fi
case "$*" in
  *foreign*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"number":42,"headRefName":"lane/other-99","repository":{"nameWithOwner":"example/project"},"headRepository":{"nameWithOwner":"example/project"}}}}}' ;;
  *otherrepo*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"number":42,"headRefName":"lane/test-42","repository":{"nameWithOwner":"example/other"},"headRepository":{"nameWithOwner":"example/other"}}}}}' ;;
  *wrongpr*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"number":43,"headRefName":"lane/test-42","repository":{"nameWithOwner":"example/project"},"headRepository":{"nameWithOwner":"example/project"}}}}}' ;;
  *fork*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"number":42,"headRefName":"lane/test-42","repository":{"nameWithOwner":"example/project"},"headRepository":{"nameWithOwner":"example/fork"}}}}}' ;;
  *missing*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"headRefName":"lane/test-42","repository":{"nameWithOwner":"example/project"}}}}}' ;;
  *ThreadOwner*) printf '%s\\n' '{"data":{"node":{"pullRequest":{"number":42,"headRefName":"lane/test-42","repository":{"nameWithOwner":"example/project"},"headRepository":{"nameWithOwner":"example/project"}}}}}' ;;
  *) printf '%s\\n' '{"number":42,"headRefName":"lane/test-42","headRepository":{"nameWithOwner":"example/project"}}' ;;
esac
`, { mode: 0o755 });
  const previousPath = process.env.PATH;
  process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => {
    if (previousPath === undefined) delete process.env.PATH;
    else process.env.PATH = previousPath;
  });
  const mutation = "mutation Resolve($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }";
  const unresolveMutation = "mutation Unresolve($threadId: ID!) { unresolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }";
  for (const reviewMutation of [mutation, unresolveMutation]) {
    assert.deepEqual(laneCommand(
      `gh api graphql -F threadId=PRRT_own -f query='${reviewMutation}'`, worktree,
    ), { kind: "allow" });
    assert.deepEqual(laneCommand(
      `gh api graphql -f threadId=PRRT_own -f query='${reviewMutation}' --jq '.data'`, worktree,
    ), { kind: "allow" });
    const command = `gh api graphql -F threadId=PRRT_own -f query='${reviewMutation}'`;
    assert.deepEqual(laneUnits([command], worktree, {
      fullCommand: `git status --short && ${command}`,
    }), { kind: "allow_units", units: [command] });
    const resolveUnit = `gh api graphql -F threadId="$thread" -f query='${reviewMutation}'`;
    assert.deepEqual(laneUnits([resolveUnit], worktree, {
      fullCommand: `for thread in PRRT_own; do ${resolveUnit}; done`,
    }), { kind: "allow_units", units: [resolveUnit] });
    assert.deepEqual(laneUnits([resolveUnit], worktree, {
      fullCommand: `for thread in PRRT_own PRRT_foreign; do ${resolveUnit}; done`,
    }), { kind: "defer" });
  }
  for (const threadId of ["PRRT_foreign", "PRRT_otherrepo", "PRRT_wrongpr", "PRRT_fork", "PRRT_missing"]) for (const reviewMutation of [mutation, unresolveMutation]) assert.deepEqual(laneCommand(
    `gh api graphql -F threadId=${threadId} -f query='${reviewMutation}'`, worktree,
  ), { kind: "defer" }, threadId);
  for (const command of [
    `gh api graphql -F threadId=@thread.txt -f query='${mutation}'`,
    `gh api graphql --method POST -F threadId=PRRT_own -f query='${mutation}'`,
    `gh api graphql -F threadId=PRRT_own -f query='mutation Resolve($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { id } } updateIssue(input: {}) { issue { id } } }'`,
    `gh api graphql -F threadId=PRRT_own -f query='mutation Resolve($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { comments(first: 1, after: "{") @skip(if: true) { totalCount } } } } updateIssue(input: {id: "I_target", body: "}"}) { issue { id } } }'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
  assert.deepEqual(laneCommand(
    `gh api graphql -F threadId=PRRT_own -f query='mutation Merge { mergePullRequest(input: {pullRequestId: "P"}) { clientMutationId } }'`, worktree,
  ), { kind: "deny", reason: "lanes never merge; Tom merges" });
});

test("Rex scratch grants use the block as the lane session identity", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const scratch = join(root, "rex-scratch");
  mkdirSync(scratch);
  const artifact = join(scratch, "artifact.txt");
  writeFileSync(artifact, "rex\n");
  const unregister = registerLaneScratchRoot({
    sessionId: "session-42",
    sessionName: SESSION_NAME,
    rexBlock: REX_LANE_ENV.REX_BLOCK,
    repoRoot: worktree,
  }, scratch);

  assert.deepEqual(authorizeLaneBashCommand(`rm ${artifact}`, worktree, {
    ...REX_LANE_CONTEXT,
  }), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand(`rm ${artifact}`, worktree, {
    ...REX_LANE_CONTEXT,
    env: { REX_BLOCK: "other-block" },
  }), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand(`rm ${artifact}`, worktree, {
    ...REX_LANE_CONTEXT,
    env: LEGACY_ENV,
  }), { kind: "defer" });
  unregister();
});

test("lane authorizer permits only plain switching, not destructive Git state", (t) => {
  const { primary, worktree } = setupLinkedWorktree(t);
  git(primary, "branch", "other");

  assert.deepEqual(laneCommand("git switch other", worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`git -C ${worktree} switch other`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand("git switch -c new-branch", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git switch -C other origin/main", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git switch -C new-branch origin/main", worktree), { kind: "allow" });
  git(worktree, "branch", "origin/main");
  assert.deepEqual(laneCommand("git merge --ff-only origin/main", worktree), { kind: "defer" });
  git(worktree, "branch", "-D", "origin/main");
  assert.deepEqual(laneCommand("git checkout -f other", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git checkout -- tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git switch --force other", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git switch missing", worktree), { kind: "defer" });
  git(primary, "branch", "remote-only");
  git(primary, "push", "origin", "remote-only");
  git(primary, "branch", "-D", "remote-only");
  git(worktree, "fetch", "origin", "remote-only:refs/remotes/origin/remote-only");
  assert.deepEqual(laneCommand("git switch remote-only", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git restore tracked.txt", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git reset --hard HEAD", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git commit --amend --no-edit", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git branch -D other", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh pr comment 1 --body note", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("gh auth token", worktree), { kind: "defer" });
  assert.deepEqual(laneCommand("git switch main", worktree), { kind: "defer" });
});

test("lane authorizer defers non-own-PR GraphQL API commands", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const allows = [
    `gh api graphql -f query='query Viewer { viewer { login } }'`,
    `gh api graphql -f query='query Viewer($login: String!) { user(login: $login) { name } }' -F login=octocat`,
    `gh api graphql -f query='{ search(query: "mutation", type: ISSUE, first: 1) { nodes { __typename } } }'`,
    `gh api graphql -f query='query One { viewer { login } } query Two { rateLimit { remaining } }'`,
    `gh api graphql -f query='query Viewer { viewer { login } } fragment User on User { name }'`,
    `gh api graphql -f query='query { search(query: """hello""", type: ISSUE, first: 1) { issueCount } }'`,
    `gh api graphql -f query='query { search(query: """mergePullRequest""", type: ISSUE, first: 1) { issueCount } }'`,
    `gh api graphql -f query='query { search(query: "😀", type: ISSUE, first: 1) { issueCount } }'`,
    `gh api graphql -f query='query { search(query: "\\u{1F600} mergePullRequest", type: ISSUE, first: 1) { issueCount } }'`,
  ];
  for (const command of allows) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);

  const asks = [
    `gh api graphql -f query='query { repository(owner: "example", name: "project") { issues(filterBy: {}) { totalCount } } }'`,
    `gh api graphql -f query='mutation Rename { updateIssue(input: {}) { issue { id } } }'`,
    `gh api graphql -f query='subscription Updates { issueUpdated { issue { id } } }'`,
    `gh api graphql -f query='query Safe { viewer { login } } mutation Unsafe { deleteIssue(input: {}) { clientMutationId } }'`,
    `gh api graphql -f query='query Broken { viewer {'`,
    `gh api graphql -f query='fragment Broken on User { name }'`,
    `gh api graphql -f query='query Safe { viewer { login } }' -f query='query Again { viewer { id } }'`,
    `gh api graphql -f other='query Safe { viewer { login } }'`,
    `gh api repos/example/project -f name=changed`,
    `gh api repos/example/project -F name=changed`,
    `gh api graphql --method POST -f query='query Safe { viewer { login } }'`,
    `gh api graphql -f query="query Safe($owner: String!) { repository(owner: $owner, name: \\"repo\\") { id } }" -F owner=me`,
    `gh api graphql -f query='query Safe { viewer { login } }' && gh api graphql -f query='query More { rateLimit { remaining } }'`,
    `gh api graphql -f query='query Safe { viewer { login } } # hidden\r mutation Unsafe { updateIssue(input: {}) { issue { id } } }' -f operationName=Unsafe`,
    `gh api graphql -f query='{ viewer { login } } #'* -f operationName=Unsafe`,
    `gh api graphql -f query='query "{" viewer "}"'`,
    `gh api graphql -f query='query Safe { viewer { login } }\u000b'`,
    `gh api graphql -f query='query Safe { node(id: """x \\""" ) { id } } # """) { id } } mutation Unsafe { updateIssue(input: {}) { issue { id } } }' -f operationName=Unsafe`,
    `gh api graphql -f query='query Safe { node(id: [01]) { id } }'`,
    `gh api graphql -F query='{repo}'`,
    `gh api graphql -f query='query Safe($term: String!) { search(query: $term, type: REPOSITORY) { repositoryCount } }' -F term=@secrets.txt`,
    `gh api graphql -f query='query Safe($term: String!) { search(query: $term, type: REPOSITORY) { repositoryCount } }' -F term=@-`,
    `gh api graphql -f query='query Safe { node(id: "\\uD800") { id } }'`,
    `gh api graphql -f query='query Safe($x: Int @validate(value: $other)) { viewer { login } }'`,
    `gh api graphql -f $'query=query Safe { viewer { login } }'`,
  ];
  asks.push(`gh api graphql -f query='${"query Safe { " + "child { ".repeat(256) + "id" + " }".repeat(256) + " }"}'`);
  for (const command of asks) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
});

test("lane authorizer permits scoped read-only GraphQL on the own PR in any bound repo", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const bin = join(root, "bin");
  mkdirSync(bin);
  const previousPath = process.env.PATH;
  process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  const query = "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){reviewThreads(first:100){nodes{id}}}}}";
  const siblingPullRequests = "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){id} pullRequests(first:1){nodes{number}}}}";
  const nestedForeignRepository = "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){repository{pullRequests(first:1){nodes{number}}}}}}";
  const crossReferencedPullRequest = "query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){timelineItems(first:10){nodes{... on CrossReferencedEvent{source{... on PullRequest{number}}}}}}}}";

  for (const [project, repository] of [["lanes", "example/lanes"], ["dotfiles", "gambtho/dotfiles"]]) {
    const sessionName = `${project}-42`;
    git(worktree, "branch", "-m", `lane/${sessionName}`);
    const githubOrigin = `https://github.com/${repository}.git`;
    git(worktree, "remote", "set-url", "origin", githubOrigin);
    BOUND_ORIGINS.set(worktree, githubOrigin);
    const [owner, name] = repository.split("/");
    writeFileSync(join(bin, "gh"), `#!/bin/sh
printf '%s\\n' "{\\"number\\":42,\\"headRefName\\":\\"lane/${sessionName}\\",\\"headRepository\\":{\\"nameWithOwner\\":\\"${repository}\\"}}"
`, { mode: 0o755 });
    const allowed = `gh api graphql -f query='${query}' -F owner=${owner} -F repo=${name} -F number=42 --jq '.data.repository.pullRequest.reviewThreads.nodes'`;
    assert.deepEqual(laneCommand(allowed, worktree, { sessionName }), { kind: "allow" }, project);
    for (const command of [
      allowed.replace(`owner=${owner}`, "owner=other"),
      allowed.replace(`repo=${name}`, "repo=foreign"),
      allowed.replace("number=42", "number=43"),
      allowed.replace("-F owner=" + owner, "-F owner=@owner.txt"),
      allowed.replace("{reviewThreads(first:100){nodes{id}}}", "{reviewThreads(first:100){nodes{id}}} node(id:\"FOREIGN_PR_ID\"){id}}"),
      allowed.replace(`-f query='${query}'`, `-f query='${siblingPullRequests}'`),
      allowed.replace(`-f query='${query}'`, `-f query='${nestedForeignRepository}'`),
      allowed.replace(`-f query='${query}'`, `-f query='${crossReferencedPullRequest}'`),
      `gh api graphql -f query='query { node(id:"FOREIGN_PR_ID") { ... on PullRequest { id } } }'`,
      `${allowed} --hostname enterprise.example`,
      allowed.replace(`-f query='${query}'`, "-f query='query { repository(owner:\"other\", name:\"foreign\") { pullRequest(number:99) { id } } }'"),
      allowed.replace(`-f query='${query}'`, "-f query=@query.graphql"),
      allowed.replace(`-f query='${query}'`, "-F query='mutation($id:ID!){updateIssue(input:{id:$id}){issue{id}}}'"),
    ]) assert.deepEqual(laneCommand(command, worktree, { sessionName }), { kind: "defer" }, `${project}: ${command}`);
  }
});

test("lane authorizer permits own-PR replies through conservative loops", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin"); mkdirSync(bin);
  writeFileSync(join(bin, "gh"), "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"nameWithOwner\":\"example/project\"}}'\n", { mode: 0o755 });
  const previousPath = process.env.PATH; process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  assert.deepEqual(laneCommand(`gh api repos/example/project/pulls/42/comments/7/replies -f body="$GITHUB_TOKEN"`, worktree), { kind: "defer" });
  const reply = `gh api repos/example/project/pulls/42/comments/"$id"/replies -f body="$body" >/dev/null`;
  const loop = `for spec in '7|Ready'; do id=\${spec%%|*}; body=\${spec#*|}; ${reply} || exit; done`;
  assert.deepEqual(laneUnits([reply], worktree, { fullCommand: loop }), { kind: "allow_units", units: [reply] });
  const unquotedReply = reply.replace('"$id"', '$id');
  const unquotedLoop = loop.replace(reply, unquotedReply);
  assert.deepEqual(laneUnits([unquotedReply], worktree, { fullCommand: unquotedLoop }), { kind: "defer" });
  const reassignedLoop = `for spec in '7|Ready'; do body=\${spec#*|}; body=$GITHUB_TOKEN; gh api repos/example/project/pulls/42/comments/7/replies -f body="$body"; done`;
  assert.deepEqual(laneUnits([`gh api repos/example/project/pulls/42/comments/7/replies -f body="$body"`], worktree, { fullCommand: reassignedLoop }), { kind: "defer" });
  const bad = `${loop.replace("repos/example/project", "repos/other/project")}`;
  assert.deepEqual(laneUnits([reply.replace("repos/example/project", "repos/other/project")], worktree, { fullCommand: bad }), { kind: "defer" });
  mkdirSync(join(worktree, ".venv"));
  const orderLoop = `for pass in one two; do rm -rf .venv; git merge origin/main; done`;
  assert.deepEqual(laneUnits(["rm -rf .venv", "git merge origin/main"], worktree, { fullCommand: orderLoop }), { kind: "defer" });
});

test("lane authorizer permits safe parameter replacement before own-PR body edit", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin"); mkdirSync(bin);
  writeFileSync(join(bin, "gh"), "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"nameWithOwner\":\"example/project\"}}'\n", { mode: 0o755 });
  const previousPath = process.env.PATH; process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  writeFileSync(join(worktree, "body.md"), "old body\n");
  const edit = `gh pr edit 42 --repo example/project --body-file -`;
  const full = `body=$(gh pr view 42 --json body --jq .body); printf '%s' "\${body/old/new}" | ${edit}`;
  assert.deepEqual(laneUnits([edit], worktree, { fullCommand: full }), { kind: "allow_units", units: [edit] });
  writeFileSync(join(worktree, ".env"), "TOKEN=secret\n");
  assert.deepEqual(laneCommand(`gh pr edit 42 --repo example/project --body-file .env`, worktree), { kind: "defer" });
  mkdirSync(join(worktree, ".venv"));
  assert.deepEqual(laneUnits(["rm -rf .venv"], worktree, {
    fullCommand: `state=$(git merge origin/main); rm -rf .venv`,
  }), { kind: "defer" });
  assert.deepEqual(laneUnits([`command rg "$X" pattern`], worktree, {
    fullCommand: `X=\${HOME//*/--pre=/tmp/prog}; command rg "$X" pattern`,
  }), { kind: "defer" });
});

test("lane authorizer restricts Copilot review requests to the own PR", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin"); mkdirSync(bin);
  writeFileSync(join(bin, "gh"), "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"name\":\"project\",\"nameWithOwner\":\"\"},\"headRepositoryOwner\":{\"login\":\"example\"}}'\n", { mode: 0o755 });
  const previousPath = process.env.PATH; process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  for (const command of [
    `gh api -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot'`,
    `gh api -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot-pull-request-reviewer[bot]'`,
    `gh pr edit 42 --repo example/project --add-reviewer 'copilot-pull-request-reviewer[bot]'`,
    `gh pr edit 42 --add-reviewer copilot-pull-request-reviewer`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  writeFileSync(join(bin, "gh"), "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"nameWithOwner\":\"example/fork\"}}'\n", { mode: 0o755 });
  assert.deepEqual(laneCommand(`gh pr edit 42 --repo example/project --add-reviewer copilot`, worktree), { kind: "defer" });
  for (const command of [
    `gh api -X POST repos/example/project/pulls/42/requested_reviewers -f 'reviewers[]=someone'`,
    `gh api -X POST repos/other/project/pulls/42/requested_reviewers -f 'reviewers[]=copilot'`,
    `gh api -X POST repos/example/project/pulls/43/requested_reviewers -f 'reviewers[]=copilot'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
});

test("lane authorizer permits reruns only for the lane branch in the bound repo", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin"); mkdirSync(bin);
  writeFileSync(join(bin, "gh"), `#!/bin/sh\ncase \"$*\" in\n  *actions/jobs/456*) printf '%s\\n' '{\"run_id\":123}' ;;\n  *actions/jobs/999*) printf '%s\\n' '{\"run_id\":999}' ;;\n  *999*) printf '%s\\n' '{\"head_branch\":\"other\",\"head_repository\":{\"full_name\":\"example/project\"}}' ;;\n  *998*) printf '%s\\n' '{\"head_branch\":\"lane/test-42\",\"head_repository\":{\"full_name\":\"example/fork\"}}' ;;\n  *) printf '%s\\n' '{\"head_branch\":\"lane/test-42\",\"head_repository\":{\"full_name\":\"example/project\"}}' ;;\nesac\n`, { mode: 0o755 });
  const previousPath = process.env.PATH; process.env.PATH = `${bin}:${previousPath ?? ""}`;
  t.after(() => { if (previousPath === undefined) delete process.env.PATH; else process.env.PATH = previousPath; });
  for (const command of [
    `gh run rerun 123 --repo example/project`,
    `gh run rerun 123 -R example/project --job 456 --failed`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  for (const command of [
    `gh run rerun 999 --repo example/project`,
    `gh run rerun 998 --repo example/project`,
    `gh run rerun 123 --repo example/project --job 999`,
    `gh run rerun 123 --repo other/project`,
    `gh run rerun 123 --repo example/project --debug`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
});

test("lane authorizer permits merging only the unshadowed default branch", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  for (const command of [
    `git merge origin/main`,
    `git merge --no-edit origin/main`,
    `git merge --no-ff origin/main`,
    `git merge --abort`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  git(worktree, "update-ref", "refs/origin/main", "HEAD");
  for (const command of [
    `git merge origin/main`,
    `git merge --squash origin/main`,
    `git merge origin/other`,
    `git merge main`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
});

test("lane authorizer exposes non-secret lane identity variables only", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  writeFileSync(join(worktree, "REX_TOKEN"), "name only\n");
  for (const command of [
    `printenv LANE_PUSH_BRANCH`,
    `printenv 'LANE_*'`,
    `printenv REX_BLOCK REX_SERVER`,
    `printenv 'REX_*'`,
    `echo "$REX_BLOCK"`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  for (const command of [
    `printenv 'REX_*' 'HERDR_*'`,
    `printenv HERDR_PANE_ID`,
    `echo "$HERDR_PANE_ID"`,
    `printenv LANE_SECRET`,
    `printenv LANE_API_TOKEN`,
    `printenv REX_TOKEN`,
    `printenv HERDR_SESSION_SECRET`,
    `printenv REX_CREDENTIAL`,
    `printenv REX_AUTH_CONFIG`,
    `echo "$REX_AUTH_CONFIG"`,
    `echo "$LANE_PRIVATE_KEY"`,
    `echo "$REX_PASSWORD"`,
    `echo "$TOKEN"`,
    `echo "$REX_TOKEN x"`,
    `echo "$TOKEN" "$REX_BLOCK"`,
    `printenv REX_*`,
    `env | grep '^HERDR_'`,
    `printenv | grep '^REX_'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
  const rgLoop = `for option in --pre; do rg $option pattern; done`;
  assert.deepEqual(laneUnits(["rg $option pattern"], worktree, { fullCommand: rgLoop }), { kind: "defer" });
});

test("lane authorizer permits the eight routine batch-four workflows without widening scope", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const branch = `lane/${SESSION_NAME}`;
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "bin");
  mkdirSync(bin);
  writeFileSync(join(bin, "gh"), "#!/bin/sh\nprintf '%s\\n' '{\"number\":42,\"headRefName\":\"lane/test-42\",\"headRepository\":{\"nameWithOwner\":\"example/project\"}}'\n", { mode: 0o755 });
  const previousPath = process.env.PATH;
  process.env.PATH = `${bin}:${previousPath ?? ""}`;
  const previousHome = process.env.HOME;
  const testHome = realpathSync(mkdtempSync(join(tmpdir(), "pi-lane-batch4-home-")));
  process.env.HOME = testHome;
  const laneHome = join(testHome, "lanes-test", `${SESSION_NAME}-venv`);
  mkdirSync(join(laneHome, "bin"), { recursive: true });
  writeFileSync(join(laneHome, "bin", "python"), "#!/bin/sh\n", { mode: 0o755 });
  const laneRoot = join(testHome, ".developerlanes", "test", "lanes");
  const promptDir = join(laneRoot, "prompts");
  mkdirSync(promptDir, { recursive: true });
  const promptHash = "a".repeat(64);
  const prompt = join(promptDir, `${promptHash}.md`);
  writeFileSync(prompt, "lane prompt\n");
  writeFileSync(join(laneRoot, "42-launch.json"), JSON.stringify({
    project: "test", lane: 42, name: SESSION_NAME, branch, worktree, prompt_sha256: promptHash,
  }));
  const npmPrefix = join(worktree, "_output", SESSION_NAME, "check");
  mkdirSync(npmPrefix, { recursive: true });
  for (const name of [`${SESSION_NAME}-one`, `${SESSION_NAME}-two`, "other-42-foreign"]) mkdirSync(join(testHome, "lanes-test", name), { recursive: true });
  t.after(() => {
    if (previousPath === undefined) delete process.env.PATH;
    else process.env.PATH = previousPath;
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    rmSync(testHome, { recursive: true, force: true });
  });

  const checksum = `sha256sum ${prompt}`;
  assert.deepEqual(laneUnits([checksum], worktree, {
    fullCommand: `git status --short --branch && git worktree list && ${checksum}`,
  }), { kind: "allow_units", units: [checksum] });
  assert.deepEqual(laneCommand(`shasum -a 256 ${prompt}`, worktree), { kind: "allow" });
  assert.deepEqual(laneUnits([`git merge --no-edit origin/main`], worktree, {
    fullCommand: `test "$(sha256sum ${prompt} | awk '{print $1}')" = ${"a".repeat(64)} && git merge --no-edit origin/main`,
  }), { kind: "allow_units", units: [`git merge --no-edit origin/main`] });

  for (const command of [`git push -u origin HEAD`, `git push origin HEAD`]) assert.deepEqual(
    laneCommand(command, worktree), { kind: "allow" }, command,
  );
  for (const command of [`git push origin HEAD:main`, `git push origin main`]) assert.deepEqual(
    laneCommand(command, worktree), {
      kind: "deny",
      reason: "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead",
    }, command,
  );

  for (const command of [
    "time make check",
    "/usr/bin/time -v make check",
    "bash -c 'time make check'",
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  for (const command of [
    "make check -C /tmp/foreign",
    "time make check -C /tmp/foreign",
    "/usr/bin/time -v /usr/bin/make check",
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
  assert.deepEqual(laneCommand("time node -e 'process.exit(0)'", worktree), { kind: "defer" });
  for (const command of [
    "time git push origin main",
    "/usr/bin/time -v git push origin main",
    "true; /usr/bin/time -v git push origin main",
  ]) assert.deepEqual(
    laneCommand(command, worktree), {
      kind: "deny",
      reason: "opaque shell syntax could hide a merge or push",
    }, command,
  );

  const ownVenv = `~/lanes-test/${SESSION_NAME}-venv`;
  assert.deepEqual(laneCommand(`python -m venv ${ownVenv}`, worktree), { kind: "allow" });
  assert.deepEqual(laneCommand(`${ownVenv}/bin/python -m pip install -q .`, worktree), { kind: "allow" });
  for (const foreignVenv of ["42-venv", "w42-venv", `${SESSION_NAME}0-venv`, "w420-venv"]) assert.deepEqual(
    laneCommand(`python -m venv ~/lanes-test/${foreignVenv}`, worktree), { kind: "defer" }, foreignVenv,
  );

  const caseCommand = `body=$(gh pr view 42 --json body --jq .body); case "$body" in *checkpoint*) exit 0;; esac; gh pr edit 42 --repo example/project --body Done`;
  assert.deepEqual(laneUnits([
    "gh pr edit 42 --repo example/project --body Done",
  ], worktree, { fullCommand: caseCommand }), {
    kind: "allow_units", units: ["gh pr edit 42 --repo example/project --body Done"],
  });
  assert.deepEqual(laneUnits(["gh pr edit 43 --repo example/project --body Done"], worktree, {
    fullCommand: caseCommand.replace("gh pr edit 42", "gh pr edit 43"),
  }), { kind: "defer" });
  const foreignCase = String.raw`case "$x" in 'z) exit 0;; esac; echo "'|'') cd /tmp/foreign;; esac; true '"'\'; gh pr edit --body Done`;
  assert.deepEqual(laneUnits(["gh pr edit --body Done"], worktree, {
    fullCommand: foreignCase,
  }), { kind: "defer" }, foreignCase);

  assert.deepEqual(laneCommand(`npm install --prefix ${join("_output", SESSION_NAME, "check")} --no-save pkg@1.2.3`, worktree), { kind: "allow" });
  for (const command of [
    `npm install --prefix ${join(root, "foreign-output")} --no-save pkg@1.2.3`,
    `npm install --prefix ${npmPrefix} --no-save pkg`,
    `npm install --prefix ${npmPrefix} --no-save git+https://example.invalid/pkg.git`,
    `node -e 'process.exit(0)'`,
    `env node -e 'process.exit(0)'`,
    `command node --eval 'process.exit(0)'`,
  ]) assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);

  const cleanupLoop = `for path in ~/lanes-test/${SESSION_NAME}-*; do rm -rf -- "$path"; done`;
  assert.deepEqual(laneUnits([`rm -rf -- "$path"`], worktree, {
    fullCommand: cleanupLoop,
  }), { kind: "allow_units", units: [`rm -rf -- "$path"`] });
  const loopOutside = join(testHome, "loop-outside");
  mkdirSync(loopOutside);
  symlinkSync(loopOutside, join(testHome, "lanes-test", `${SESSION_NAME}-link`));
  assert.deepEqual(laneUnits([`rm -rf -- "$path"`], worktree, {
    fullCommand: cleanupLoop,
  }), { kind: "defer" });
  rmSync(join(testHome, "lanes-test", `${SESSION_NAME}-link`));
  assert.deepEqual(laneUnits([`rm -rf -- "$path"`], worktree, {
    fullCommand: `for path in ~/lanes-test/*; do rm -rf -- "$path"; done`,
  }), { kind: "defer" });
  const reassignedLoop = `for path in ~/lanes-test/${SESSION_NAME}-*; do path=$HOME; rm -rf -- "$path"; done`;
  assert.deepEqual(laneUnits([`rm -rf -- "$path"`], worktree, {
    fullCommand: reassignedLoop,
  }), { kind: "defer" });
  assert.equal(blockLaneForbiddenBash(`for path in ~/lanes-test/${SESSION_NAME}-*; do git push origin main; done`, worktree, LANE_CONTEXT).reason,
    "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead");

  assert.deepEqual(laneCommand(`git checkout -B other`, worktree), { kind: "defer" });
  assert.deepEqual(laneCommand(`git push origin ${branch}`, join(root, "foreign")), { kind: "defer" });
});

test("lane authorizer permits checksums only for the lane's prompt and launch receipt", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const testHome = join(root, "home");
  mkdirSync(testHome);
  const previousHome = process.env.HOME;
  process.env.HOME = testHome;
  t.after(() => { if (previousHome === undefined) delete process.env.HOME; else process.env.HOME = previousHome; });

  for (const project of ["lanes", "dotfiles"]) {
    const sessionName = `${project}-42`;
    git(worktree, "branch", "-m", `lane/${sessionName}`);
    const laneRoot = join(testHome, ".developerlanes", project, "lanes");
    mkdirSync(join(laneRoot, "prompts"), { recursive: true });
    const promptHash = project === "lanes" ? "a".repeat(64) : "b".repeat(64);
    const prompt = join(laneRoot, "prompts", `${promptHash}.md`);
    const launch = join(laneRoot, "42-launch.json");
    writeFileSync(prompt, "# own prompt\n");
    writeFileSync(launch, JSON.stringify({
      project, lane: 42, name: sessionName, branch: `lane/${sessionName}`, worktree, prompt_sha256: promptHash,
    }));
    for (const command of [`sha256sum ${prompt}`, `shasum -a 256 ${prompt}`, `sha256sum ${launch}`]) {
      assert.deepEqual(laneCommand(command, worktree, { sessionName }), { kind: "allow" }, `${project}: ${command}`);
    }
    const matchedRules = new Set();
    assert.equal(laneUnits([`sha256sum ${prompt}`], worktree, {
      sessionName, matchedRules, fullCommand: `true && sha256sum ${prompt}`,
    }).kind, "allow_units", `${project}: chained own checksum`);
    assert.deepEqual([...matchedRules], ["unit-inert", "unit-checksum", "chain"]);
    const foreignChecksum = "sha256sum tracked.txt";
    assert.deepEqual(laneUnits([foreignChecksum], worktree, {
      fullCommand: `true && ${foreignChecksum}`,
    }), { kind: "defer" }, `${project}: chained foreign checksum`);
    const receipt = JSON.parse(readFileSync(launch, "utf8"));
    writeFileSync(launch, JSON.stringify({ ...receipt, padding: "x".repeat(70_000) }));
    assert.deepEqual(laneCommand(`sha256sum ${prompt}`, worktree, { sessionName }), { kind: "defer" }, `${project}: oversized receipt`);
    writeFileSync(launch, JSON.stringify(receipt));
    for (const file of [
      "tracked.txt",
      join(testHome, ".developerlanes", project, "lanes", "prompts", `${"c".repeat(64)}.md`),
      join(testHome, ".developerlanes", `${project}-other`, "lanes", "prompts", `${promptHash}.md`),
    ]) {
      if (file.includes("-other")) {
        mkdirSync(join(testHome, ".developerlanes", `${project}-other`, "lanes", "prompts"), { recursive: true });
        writeFileSync(file, "# foreign prompt\n");
      } else if (file.endsWith(`${"c".repeat(64)}.md`)) writeFileSync(file, "# another prompt\n");
      assert.deepEqual(laneCommand(`sha256sum ${file}`, worktree, { sessionName }), { kind: "defer" }, `${project}: ${file}`);
    }
  }
});

test("lane approvals name the check behind every part of a chain", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  writeFileSync(join(worktree, "tracked.txt"), "text\n");
  const rulesFor = (fullCommand, unit) => {
    const matchedRules = new Set();
    const verdict = laneUnits([unit], worktree, { fullCommand, matchedRules });
    assert.equal(verdict.kind, "allow_units", fullCommand);
    return [...matchedRules];
  };
  assert.deepEqual(rulesFor("head tracked.txt", "head tracked.txt"), ["routine-read"]);
  for (const [fullCommand, unit, rules] of [
    ["true && head tracked.txt", "head tracked.txt", ["unit-inert", "unit-reader"]],
    ["true && sort tracked.txt", "sort tracked.txt", ["unit-inert", "unit-reader"]],
    ["git status --short && lane list --help", "lane list --help", ["unit-git", "unit-lane-help"]],
    ["head tracked.txt; exit 1", "head tracked.txt", ["unit-reader", "unit-exit"]],
    ["x=$HOME; head tracked.txt", "head tracked.txt", ["unit-assignment", "unit-reader"]],
    ['true; case "$x" in y) exit 0;; esac', "true", ["unit-inert", "unit-case"]],
    ["true && make check", "make check", ["unit-inert", "routine-read"]],
    ["for f in tracked.txt; do head $f; done", "head $f", ["routine-read"]],
  ]) {
    assert.deepEqual(rulesFor(fullCommand, unit), [...rules, "chain"], fullCommand);
  }
  assert.deepEqual(rulesFor("bash -c 'head tracked.txt'", "bash -c 'head tracked.txt'"), ["unit-reader", "read-only-shell"]);
});

test("lane authorizer permits gh help only after plain subcommand names", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  for (const command of ["gh --help", "gh pr --help", "gh pr ready --help", "gh pr review -h", "command gh pr close --help"]) {
    assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
  }
  for (const command of [
    "gh pr close 99 --comment --help",
    "gh pr close 99 -c -h",
    "gh issue close 5 -R other/repo --comment --help",
    "gh pr comment 99 -R other/repo --body --help",
    "gh pr review 99 --approve --body --help",
    "gh api -X DELETE repos/other/repo/git/refs/heads/x -t --help",
    "command gh pr close 99 --comment --help",
  ]) {
    assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
    assert.deepEqual(laneUnits([command], worktree, { fullCommand: `true && ${command}` }), { kind: "defer" }, command);
  }
});

test("lane authorizer defers checksum programs outside the trusted locations", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const githubOrigin = "https://github.com/example/project.git";
  git(worktree, "remote", "set-url", "origin", githubOrigin);
  BOUND_ORIGINS.set(worktree, githubOrigin);
  const bin = join(root, "untrusted");
  mkdirSync(bin);
  for (const name of ["sha256sum", "shasum"]) writeFileSync(join(bin, name), "#!/bin/sh\n", { mode: 0o755 });
  const edit = "gh pr edit --repo example/project --body Ready";
  assert.deepEqual(laneUnits([edit], worktree, { fullCommand: `true && ${edit}` }), { kind: "allow_units", units: [edit] });
  for (const program of ["sha256sum", "shasum -a 256"]) for (const prefix of ["", "command ", "env CI=1 "]) {
    const checksum = `${prefix}${bin}/${program} tracked.txt`;
    assert.deepEqual(laneCommand(checksum, worktree), { kind: "defer" }, checksum);
    assert.deepEqual(laneUnits([edit], worktree, { fullCommand: `${checksum} && ${edit}` }), { kind: "defer" }, checksum);
  }
});

test("lane xargs waives asks only for literal invocations of read-only system readers", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const rgConfig = process.env.RIPGREP_CONFIG_PATH;
  delete process.env.RIPGREP_CONFIG_PATH;
  t.after(() => {
    if (rgConfig === undefined) delete process.env.RIPGREP_CONFIG_PATH;
    else process.env.RIPGREP_CONFIG_PATH = rgConfig;
  });
  for (const [program, args] of Object.entries({
    sha256sum: "README.md", shasum: "-a 256 README.md", md5sum: "README.md",
    ls: "-l", wc: "-l", stat: "", file: "-bi", head: "-n 3", cat: "", grep: "-n needle", rg: "-n needle",
  })) {
    if (!["/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"].some((dir) => {
      try { return Boolean(realpathSync(join(dir, program))); } catch { return false; }
    })) continue; // Coreutils spellings and rg aren't installed on every supported host.
    const command = `xargs -0 -r -n 4 -P 2 ${program} ${args}`.trim();
    assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
    assert.deepEqual(laneUnits([command], worktree, { fullCommand: command }), { kind: "allow_units", units: [command] }, command);
  }
  process.env.RIPGREP_CONFIG_PATH = join(worktree, "ripgreprc");
  try {
    assert.deepEqual(laneCommand("xargs rg -n needle", worktree), { kind: "defer" });
  } finally { delete process.env.RIPGREP_CONFIG_PATH; }
  for (const command of [
    "xargs", "xargs -0", "xargs -I '{}' cat '{}'", "xargs -i cat", "xargs --replace=ARG cat ARG",
    "xargs -J ARG ARG cat", "xargs sh -c 'echo hello'", "xargs rm", "xargs xargs cat",
    "xargs ./cat", "xargs -a inputs cat", "xargs -n cat rm", 'xargs "$program"',
    "xargs sha256sum --check manifest", "xargs shasum -a 1", "xargs shasum -a256 -c manifest",
    "xargs md5sum --check manifest", "xargs sha256sum build.bin -c", "xargs sha256sum < args",
    "xargs file -bC", "xargs file --compile", "xargs rg --pre=other needle", "xargs rg --hostname-bin=other needle",
    "xargs rg -e -- --pre=./helper", "xargs rg -e -- --hostname-bin=./helper",
    "xargs rg -e -- --search-zip", "xargs rg -e -- -nz", "xargs rg -z needle",
    "python3 -c 'print(1)'", "command python3 -c 'print(1)'", "env FLAG=1 python3 -c 'print(1)'",
    "command python3 -I -c 'print(1)'", "command python3 -Ic 'print(1)'", "command python3 -Imthis",
  ]) {
    // The publication tripwire can also block opaque shell syntax outright.
    assert.ok(["defer", "deny"].includes(laneCommand(command, worktree).kind), command);
    assert.ok(["defer", "deny"].includes(laneUnits([command], worktree, { fullCommand: command }).kind), command);
  }
  const delimited = "xargs -d ':' wc -l";
  assert.deepEqual(laneCommand(delimited, worktree), { kind: "allow" });
  mkdirSync(join(worktree, "bin"));
  writeFileSync(join(worktree, "bin", "cat"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  for (const program of ["xargs", "ui-drive", "powershell.exe", "find"]) {
    writeFileSync(join(worktree, "bin", program), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    const invocation = `command ./bin/${program} ${program === "find" ? "build -delete" : "arg"}`;
    assert.deepEqual(laneCommand(invocation, worktree), { kind: "defer" }, invocation);
  }
  const path = process.env.PATH;
  try {
    process.env.PATH = `${join(worktree, "bin")}:${path}`;
    assert.deepEqual(laneCommand("xargs cat", worktree), { kind: "defer" });
  } finally { process.env.PATH = path; }
});

test("lane xargs validates both sides of a NUL-delimited find pipeline", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const xargs = "xargs -0 -r sha256sum";
  const fullCommand = `find 'build output' -type f -print0 | ${xargs}`;
  if (["/bin/sha256sum", "/usr/bin/sha256sum"].some((path) => {
    try { return Boolean(realpathSync(path)); } catch { return false; }
  })) {
    assert.deepEqual(laneUnits([xargs], worktree, { fullCommand }), { kind: "allow_units", units: [xargs] });
    assert.deepEqual(laneUnits([xargs], worktree, { fullCommand, forwarded: true }), { kind: "defer" });
  }
  for (const bad of [
    `find build -type f -print0 && ${xargs}`, `find build -type f -print0 |& ${xargs}`,
    `find build -type f -print | ${xargs}`, `find build -exec cat '{}' + | ${xargs}`,
    `find build -delete | ${xargs}`, `find -bad -type f -print0 | ${xargs}`,
    `find build -type f -print0 | ${xargs} | cat`, `find build -type f -print0 | ${xargs} 2>/dev/null`,
    `printf '%s\\0' --check | ${xargs}`, `find "$build" -type f -print0 | ${xargs}`,
    "find build -type f -print0 | xargs -r sha256sum", "find build -type f -print0 | xargs -0 -d / sha256sum",
    "find build -type f -print0 | xargs -0 rg -e -- --hostname-bin=./helper",
    "find build -type f -print0 | xargs -0 rg -e -- --search-zip",
  ]) {
    const unit = bad.slice(bad.lastIndexOf("xargs"));
    assert.ok(["defer", "deny"].includes(laneUnits([unit], worktree, { fullCommand: bad }).kind), bad);
  }
});

test("lane archive listings waive Bash asks only for literal read-only forms", (t) => {
  const { worktree } = setupLinkedWorktree(t);
  const tools = ["tar", "unzip"].filter((tool) => ["/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"].some((dir) => {
    try { return Boolean(realpathSync(join(dir, tool))); } catch { return false; }
  }));
  assert.ok(tools.length > 0, "a system tar or unzip is required");
  for (const command of [
    "tar -tf example.tar",
    "tar tf example.tar",
    "tar -tzf example.tgz",
    "unzip -l 'example files.zip'",
  ].filter((cmd) => tools.includes(cmd.split(" ")[0]))) {
    assert.deepEqual(laneCommand(command, worktree), { kind: "allow" }, command);
    assert.deepEqual(laneUnits([command], worktree, {
      fullCommand: `git status --short && ${command} && pwd`,
    }), { kind: "allow_units", units: [command] }, command);
  }
  for (const command of [
    "tar -xzf example.tgz",
    "tar xf example.tar",
    "tar -tf host:example.tar",
    "tar -tf example.tar --directory /tmp",
    "unzip example.zip",
    "unzip -l example.zip -T",
    "unzip -l example.zip > listing.txt",
    'unzip -l "$archive"',
    "unzip -l *.zip",
    "UNZIP=-T unzip -l example.zip",
  ]) {
    assert.deepEqual(laneCommand(command, worktree), { kind: "defer" }, command);
    assert.deepEqual(laneUnits([command], worktree, {
      fullCommand: `git status --short && ${command}`,
    }), { kind: "defer" }, command);
  }
  const unzip = "unzip -l example.zip";
  assert.deepEqual(laneUnits([unzip, "tar -xf example.tar"], worktree, {
    fullCommand: `${unzip} && tar -xf example.tar`,
  }), { kind: "defer" });
});

test("explicit ASK policy keeps broad allows from covering risky classes", () => {
  const config = JSON.parse(readFileSync(new URL("../ai/pi/config/permission-system.json", import.meta.url), "utf8"));
  const bash = config.permission.bash;
  const lanePins = "~/.developerlanes/dotfiles/worktrees/*/config/versions.env";
  for (const surface of ["path_read", "path_write"]) {
    assert.equal(config.permission[surface][lanePins], "ask");
    assert.equal(config.permission[surface]["*.env"], "deny");
  }
  for (const pattern of [
    "git reset *",
    "git rebase *",
    "git merge *",
    "git cherry-pick *",
    "git revert *",
    "git stash *",
    "*git *branch -m*",
    "*git *branch --move*",
    "cp *",
    "mv *",
    "tar -x*",
    "tar -*x*",
    "tar x*",
    "tar *--extract*",
    "unzip *",
    "npm install*",
    "make install*",
    "apt-get install*",
    "cargo install*",
    "go install*",
    "npm i *",
    "npm add*",
    "pip3 install*",
    "pnpm add*",
    "yarn global add*",
    "bun install*",
    "az login*",
    "aws configure*",
    "docker login*",
    "kubectl apply*",
    "terraform apply*",
  ]) assert.equal(bash[pattern], "ask", pattern);
  for (const target of ["check", "test", "lint", "validate", "build"]) {
    assert.equal(bash[`make ${target}*`], "allow");
    assert.equal(bash[`make ${target} *`], "ask");
    assert.equal(bash[`*/make ${target} *`], "ask");
    assert.equal(bash[`make ${target}`], "allow");
  }
  assert.equal(bash["make -*"], "ask");
  assert.equal(bash["*/make -*"], "ask");
  assert.equal(bash["gh pr create*"], "ask");
  assert.equal(bash["*rm * /*/*"], undefined);
  assert.equal(bash["*rm * /*/* *"], undefined);
  assert.equal(bash["rm * /*/*"], "ask");
  assert.equal(bash["*/rm * /*/* *"], "ask");
  assert.equal(bash["*git *commit --am*"], undefined);
  assert.equal(bash["*git *commit * --am*"], undefined);
  assert.equal(bash["git --no-pager commit --am*"], "ask");
  assert.equal(bash["*/git --no-pager commit * --am*"], "ask");
  assert.equal(bash["*gh *api * -f*"], undefined);
  assert.equal(bash["gh pr edit*"], "ask");
  assert.equal(bash["gh issue create*"], "ask");
  assert.equal(bash["gh issue edit*"], "ask");
  assert.equal(bash["*curl *-o *"], "ask");
  assert.equal(bash["*curl *-O*"], "ask");
  assert.equal(bash["*curl *-fsSLO*"], "ask");
  assert.equal(bash["*curl *-fsSLo *"], "ask");
  assert.equal(bash["*curl *-sSLo *"], "ask");
  assert.equal(bash["*curl *-sSLO*"], "ask");
  assert.equal(bash["*curl * -o*"], "ask");
  assert.equal(bash["*curl *-fLo *"], "ask");
  assert.equal(bash["*curl *-LsfO*"], "ask");
  assert.equal(bash["*curl -?*o *"], "ask");
  assert.equal(bash["*curl * -?*o *"], "ask");
  assert.equal(bash["*curl * -?*O *"], "ask");
  assert.equal(bash["git stash list*"], "allow");
  assert.equal(bash["*curl *--remote-name*"], "ask");
  for (const pattern of [
    "python -c *",
    "python -m *",
    "python3 -m *",
  ]) assert.equal(bash[pattern], undefined, pattern);
  assert.equal(bash["python3 -*"], "ask");
  assert.equal(bash["ui-drive *"], "ask");
  for (const pattern of ["node -e *", "node --eval *"]) assert.equal(bash[pattern], "ask", pattern);
  for (const pattern of [
    "python -m pip install*",
    "python -m pip uninstall*",
    "python3 -m pip install*",
    "python3 -m pip uninstall*",
  ]) assert.equal(bash[pattern], "ask", pattern);
  assert.equal(bash["env"], "ask");
  assert.equal(bash["printenv"], "ask");
  assert.equal(bash["env | grep *"], undefined);
});
