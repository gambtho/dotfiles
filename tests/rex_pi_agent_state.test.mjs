import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import installPiPromptState from "../ai/pi/extensions/herdr-prompt-state.ts";
import installRexAgentState, {
  rexProgramStatusReport,
} from "../ai/pi/extensions/rex-agent-state.ts";

for (const name of [
  "HERDR_ENV",
  "HERDR_SOCKET_PATH",
  "HERDR_PANE_ID",
  "REX_BLOCK",
  "REX_SERVER",
]) {
  delete process.env[name];
}
const { default: installPiAgentState } = await import("../ai/pi/extensions/herdr-agent-state.ts");

let harnessNumber = 0;

function createHarness({ normalLabel = "shell", agentEnv } = {}) {
  const rexBlock = `test-block-${++harnessNumber}`;
  const lifecycle = new Map();
  const broadcastHandlers = new Map();
  const broadcasts = new Map();
  const writes = [];
  const labels = [];
  const stateEvents = [];
  const pi = {
    on(event, handler) {
      const handlers = lifecycle.get(event)?.handlers ?? [];
      handlers.push(handler);
      const invoke = (...args) => {
        let index = 0;
        const next = () => {
          while (index < handlers.length) {
            const result = handlers[index++](...args);
            if (result?.then) return result.then(next);
          }
        };
        return next();
      };
      invoke.handlers = handlers;
      lifecycle.set(event, invoke);
    },
    events: {
      on(event, handler) {
        const handlers = broadcastHandlers.get(event) ?? [];
        handlers.push(handler);
        broadcastHandlers.set(event, handlers);
        broadcasts.set(event, (data) => handlers.forEach((fn) => fn(data)));
      },
      emit(event, data) {
        if (event === "dotfiles:pi-agent-state") stateEvents.push(data);
        broadcasts.get(event)?.(data);
      },
    },
  };

  installPiPromptState(pi);
  installPiAgentState(pi, { env: agentEnv });
  installRexAgentState(pi, {
    env: { REX_BLOCK: rexBlock, REX_SERVER: "server-1" },
    isTTY: () => true,
    write: (text) => writes.push(text),
    inspectBlockLabel: async () => normalLabel,
    renameBlock: async (label) => labels.push(label),
  });

  return {
    lifecycle,
    broadcasts,
    writes,
    labels,
    stateEvents,
    flushLabels: async () => {
      for (let turn = 0; turn < 4; turn += 1) {
        await new Promise((resolve) => setTimeout(resolve, 0));
      }
    },
  };
}

function createLaneWorkspace(prefix = "rex-question-card-") {
  const root = mkdtempSync(join(tmpdir(), prefix));
  const cwd = join(root, "worktrees", "42");
  const reports = join(root, "reports");
  mkdirSync(reports, { recursive: true });
  mkdirSync(cwd, { recursive: true });
  return { cwd, reports, cardPath: join(reports, "42-question.json") };
}

function laneContext(cwd, sessionId) {
  return {
    cwd,
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => sessionId,
      getSessionFile: () => undefined,
      getSessionName: () => "example-42",
    },
  };
}

test("Rex follows Pi turn, permission, question, and done transitions", async () => {
  const { lifecycle, broadcasts, writes, labels, flushLabels } = createHarness();
  const ctx = {
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => "session-1",
      getSessionFile: () => undefined,
    },
  };

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  broadcasts.get("permissions:ui_prompt")({
    requestId: "permission-1",
    surface: "bash",
    value: "git push origin lane/example-1",
  });
  lifecycle.get("ui_prompt_start")({ kind: "custom", title: "Permission required" });
  broadcasts.get("permissions:decision")({ requestId: "permission-1" });
  lifecycle.get("ui_prompt_end")({ kind: "custom" });
  lifecycle.get("agent_settled")({}, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  lifecycle.get("ui_prompt_start")({ kind: "input", title: "What next?" });
  lifecycle.get("ui_prompt_end")({ kind: "input" });
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.deepEqual(writes, [
    rexProgramStatusReport({ state: "idle" }),
    rexProgramStatusReport({ state: "working" }),
    rexProgramStatusReport({
      state: "blocked",
      kind: "permission",
      message: "Permission: bash git push origin lane/example-1",
    }),
    rexProgramStatusReport({ state: "working" }),
    rexProgramStatusReport({ state: "done" }),
    rexProgramStatusReport({ state: "working" }),
    rexProgramStatusReport({ state: "blocked", kind: "question", message: "What next?" }),
    rexProgramStatusReport({ state: "working" }),
    rexProgramStatusReport({ state: "done" }),
  ]);
  assert.deepEqual(labels, [
    "? permission · bash",
    "shell",
    "? question · What next?",
    "shell",
  ]);
});

test("Rex reports an open lane question card when a Pi turn settles", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, labels, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000001",
    lane: "example-42",
    question: "Should Rex show this question?\nMore detail",
  }));
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.equal(
    writes.at(-1),
    rexProgramStatusReport({
      state: "blocked",
      kind: "question",
      message: "Should Rex show this question?",
    }),
  );
  assert.equal(labels.at(-1), "? question · Should Rex show this question?");
});

test("the next user message clears a lane question even while its card remains", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, labels, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card-clear");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000002",
    lane: "example-42",
    question: "Publish this change?",
  }));
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  await flushLabels();
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.equal(writes.at(-2), rexProgramStatusReport({ state: "working" }));
  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "done" }));
  assert.deepEqual(labels.slice(-2), ["? question · Publish this change?", "shell"]);
});

test("a closed native prompt restores the open lane card message", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, stateEvents, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const idle = laneContext(cwd, "session-card-native-prompt");
  const working = { ...idle, isIdle: () => false };

  await lifecycle.get("session_start")({ reason: "new" }, idle);
  lifecycle.get("agent_start")({}, working);
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000007",
    lane: "example-42",
    question: "Keep the lane question visible?",
  }));
  lifecycle.get("agent_settled")({}, idle);
  await flushLabels();
  lifecycle.get("ui_prompt_start")({ kind: "input", title: "Temporary native prompt" });
  lifecycle.get("ui_prompt_end")({ kind: "input" });
  await flushLabels();

  assert.deepEqual(stateEvents.at(-1), {
    state: "blocked",
    kind: "question",
    message: "Keep the lane question visible?",
    source: "lane-card",
  });
});

test("reloading while Pi is working does not report a retained card as blocked", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const idle = laneContext(cwd, "session-card-reload-working");
  const working = { ...idle, isIdle: () => false };

  await lifecycle.get("session_start")({ reason: "new" }, idle);
  lifecycle.get("agent_start")({}, working);
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000005",
    lane: "example-42",
    question: "Do not block a reload that is still working?",
  }));
  await lifecycle.get("session_start")({ reason: "reload" }, working);
  await flushLabels();

  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "working" }));
});

test("a consumed card stays consumed across a Pi extension reload", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const idle = laneContext(cwd, "session-card-reload-consumed");
  const working = { ...idle, isIdle: () => false };

  await lifecycle.get("session_start")({ reason: "new" }, idle);
  lifecycle.get("agent_start")({}, working);
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000006",
    lane: "example-42",
    question: "Keep the answered card clear?",
  }));
  lifecycle.get("agent_settled")({}, idle);
  await flushLabels();
  lifecycle.get("agent_start")({}, working);
  await lifecycle.get("session_start")({ reason: "reload" }, idle);
  await flushLabels();

  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "idle" }));
  assert.equal(writes.some((entry) => entry.includes("state=blocked")), true);
});

test("a sent lane answer keeps the retained card from restoring blocked state", async () => {
  const { cwd, reports, cardPath } = createLaneWorkspace();
  const id = "00000000-0000-4000-8000-000000000003";
  const card = JSON.stringify({ id, lane: "example-42", question: "Already answered?" });
  writeFileSync(cardPath, card);
  writeFileSync(join(reports, `answer-${id}.json`), JSON.stringify({
    id,
    lane: "example-42",
    card_sha256: createHash("sha256").update(card).digest("hex"),
    stage: "Sent",
  }));
  const { lifecycle, writes, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card-answered");

  await lifecycle.get("session_start")({ reason: "resume" }, ctx);
  await flushLabels();
  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "idle" }));
  assert.equal(writes.some((entry) => entry.includes("state=blocked")), false);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  lifecycle.get("agent_settled")({}, ctx);

  assert.equal(writes.some((entry) => entry.includes("state=blocked")), false);
  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "done" }));
});

test("a malformed lane card blocks Rex without a message", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, labels, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card-malformed");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  writeFileSync(cardPath, "{not-json");
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.equal(
    writes.at(-1),
    rexProgramStatusReport({ state: "blocked", kind: "question" }),
  );
  assert.equal(labels.at(-1), "? question · question");
});

test("a broken lane-card symlink blocks without trying to follow it", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card-symlink");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  symlinkSync("missing-card.json", cardPath);
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.equal(
    writes.at(-1),
    rexProgramStatusReport({ state: "blocked", kind: "question" }),
  );
});

test("an oversized lane card still blocks Rex without a message", async () => {
  const { cwd, cardPath } = createLaneWorkspace();
  const { lifecycle, writes, flushLabels } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-card-oversized");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  writeFileSync(cardPath, "x".repeat(64 * 1024 + 1));
  lifecycle.get("agent_settled")({}, ctx);
  await flushLabels();

  assert.equal(
    writes.at(-1),
    rexProgramStatusReport({ state: "blocked", kind: "question" }),
  );
});

test("no lane card leaves the Rex turn done", async () => {
  const { cwd } = createLaneWorkspace();
  const { lifecycle, writes } = createHarness({
    agentEnv: { REX_BLOCK: "block-question" },
  });
  const ctx = laneContext(cwd, "session-no-card");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  lifecycle.get("agent_settled")({}, ctx);

  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "done" }));
});

test("lane cards do not change the shared state on Herdr", async () => {
  const { cwd, cardPath } = createLaneWorkspace("herdr-question-card-");
  const { lifecycle, writes, stateEvents } = createHarness({
    agentEnv: { HERDR_ENV: "1", REX_BLOCK: "inherited-block" },
  });
  const ctx = laneContext(cwd, "session-herdr-card");

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  writeFileSync(cardPath, JSON.stringify({
    id: "00000000-0000-4000-8000-000000000004",
    lane: "example-42",
    question: "Ignore for Herdr?",
  }));
  lifecycle.get("agent_settled")({}, ctx);

  assert.deepEqual(stateEvents.at(-1), { state: "done" });
  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "done" }));
});

test("settling clears a permission record even if its decision is missing", async () => {
  const { lifecycle, broadcasts, writes } = createHarness();
  const ctx = {
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => "session-2",
      getSessionFile: () => undefined,
    },
  };

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  broadcasts.get("permissions:ui_prompt")({
    requestId: "permission-stale",
    surface: "bash",
    value: "secret-command",
  });
  lifecycle.get("ui_prompt_start")({ kind: "custom" });
  lifecycle.get("agent_settled")({}, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });

  assert.deepEqual(writes.at(-2), rexProgramStatusReport({ state: "done" }));
  assert.deepEqual(writes.at(-1), rexProgramStatusReport({ state: "working" }));
});

test("a new TUI session replaces stale blocked state with idle", async () => {
  const { lifecycle, broadcasts, writes } = createHarness();
  const ctx = {
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => "session-old",
      getSessionFile: () => undefined,
    },
  };

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  broadcasts.get("permissions:ui_prompt")({ requestId: "permission-old" });
  await lifecycle.get("session_start")({ reason: "resume" }, {
    ...ctx,
    sessionManager: { ...ctx.sessionManager, getSessionId: () => "session-new" },
  });

  assert.equal(writes.at(-1), rexProgramStatusReport({ state: "idle" }));
});

test("Rex reports only over a detected Rex TTY", () => {
  const pi = {
    on() {},
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  const noRexWrites = [];
  installRexAgentState(pi, {
    env: {},
    isTTY: () => true,
    write: (text) => noRexWrites.push(text),
  });
  pi.events.handler?.({ state: "working" });

  const redirectedWrites = [];
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-1" },
    isTTY: () => false,
    write: (text) => redirectedWrites.push(text),
  });
  pi.events.handler?.({ state: "working" });

  const rexWritesWithoutServer = [];
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-1" },
    isTTY: () => true,
    write: (text) => rexWritesWithoutServer.push(text),
  });
  pi.events.handler?.({ state: "working" });

  assert.deepEqual(noRexWrites, []);
  assert.deepEqual(redirectedWrites, []);
  assert.deepEqual(rexWritesWithoutServer, [rexProgramStatusReport({ state: "working" })]);
});

test("Rex OSC reports reject invalid kinds and do not expose permission values", () => {
  assert.equal(
    rexProgramStatusReport({
      state: "blocked",
      kind: "permission:msg=attack",
      message: "Permission required",
    }),
    `\u001b]7501;state=blocked:app=pi:msg=${Buffer.from("Permission required").toString("base64")}\u001b\\`,
  );
});

test("Rex write failures do not escape to Pi state handling", () => {
  const pi = {
    on() {},
    events: {
      on(event, handler) {
        this.handler = handler;
      },
      emit() {},
    },
  };
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-1", REX_SERVER: "server-1" },
    isTTY: () => true,
    write: () => { throw new Error("closed terminal"); },
  });

  assert.doesNotThrow(() => pi.events.handler({ state: "working" }));
});

test("Rex labels and reports bounded first-line questions, then restores the block label", async () => {
  const { lifecycle, writes, labels, flushLabels } = createHarness({ normalLabel: "Pi lane" });
  const ctx = {
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => "session-question",
      getSessionFile: () => undefined,
    },
  };

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  lifecycle.get("ui_prompt_start")({
    kind: "input",
    title: `${"Which release should I publish? ".repeat(8)}\nMore detail that is not the first line`,
  });
  await flushLabels();
  lifecycle.get("ui_prompt_end")({ kind: "input" });
  await flushLabels();

  const blocked = writes.find((entry) => entry.includes("state=blocked"));
  const message = Buffer.from(
    blocked.match(/:msg=([^\u001b]+)\u001b\\$/)[1],
    "base64",
  ).toString("utf8");
  assert.equal(message.length <= 120, true);
  assert.equal(message.endsWith("..."), true);
  assert.equal(message.includes("More detail"), false);
  assert.equal(labels[0].length <= 48, true);
  assert.equal(labels[0].startsWith("? question · Which release"), true);
  assert.equal(labels.at(-1), "Pi lane");
  assert.equal(writes.at(-1).includes("kind="), false);
  assert.equal(writes.at(-1).includes("msg="), false);
});

test("Rex permission details are short and redacted", async () => {
  const { lifecycle, broadcasts, writes, labels, flushLabels } = createHarness();
  const ctx = {
    mode: "tui",
    isIdle: () => true,
    sessionManager: {
      getSessionId: () => "session-permission",
      getSessionFile: () => undefined,
    },
  };

  await lifecycle.get("session_start")({ reason: "new" }, ctx);
  lifecycle.get("agent_start")({}, { ...ctx, isIdle: () => false });
  broadcasts.get("permissions:ui_prompt")({
    requestId: "permission-secret",
    surface: "bash",
    value: "TOKEN=super-secret curl -H 'Authorization: Bearer ghp_topsecret' https://api.example.test",
  });
  lifecycle.get("ui_prompt_start")({ kind: "custom" });
  await flushLabels();
  broadcasts.get("permissions:decision")({ requestId: "permission-secret" });
  lifecycle.get("ui_prompt_end")({ kind: "custom" });
  await flushLabels();

  const blocked = writes.find((entry) => entry.includes("state=blocked"));
  const message = Buffer.from(
    blocked.match(/:msg=([^\u001b]+)\u001b\\$/)[1],
    "base64",
  ).toString("utf8");
  assert.equal(message, "Permission: bash TOKEN=[redacted] curl [redacted] https://api.example.test");
  assert.equal(message.includes("super-secret"), false);
  assert.equal(message.includes("ghp_topsecret"), false);
  assert.deepEqual(labels, ["? permission · bash", "shell"]);
  assert.equal(writes.at(-1).includes("kind="), false);
  assert.equal(writes.at(-1).includes("msg="), false);
});

test("a Rex extension reload keeps the original block label for restoration", async () => {
  const firstPi = {
    on() {},
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  const secondPi = {
    on() {},
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  const firstLabels = [];
  const secondLabels = [];
  installRexAgentState(firstPi, {
    env: { REX_BLOCK: "block-reload-label" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "shell",
    renameBlock: async (label) => firstLabels.push(label),
  });
  firstPi.events.handler({
    state: "blocked",
    kind: "question",
    message: "Reload with this card?",
    source: "lane-card",
  });
  await new Promise((resolve) => setTimeout(resolve, 0));

  installRexAgentState(secondPi, {
    env: { REX_BLOCK: "block-reload-label" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "? question · Reload with this card?",
    renameBlock: async (label) => secondLabels.push(label),
  });
  secondPi.events.handler({ state: "blocked", kind: "question", message: "Reload with this card?", source: "lane-card" });
  await new Promise((resolve) => setTimeout(resolve, 0));
  secondPi.events.handler({ state: "working" });
  await new Promise((resolve) => setTimeout(resolve, 0));

  assert.deepEqual(firstLabels, ["? question · Reload with this card?"]);
  assert.deepEqual(secondLabels, ["? question · Reload with this card?", "shell"]);
});

test("a Rex reload during a pending rename keeps enough state to restore", async () => {
  const firstPi = {
    on() {},
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  const secondPi = {
    on() {},
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  let releaseRename;
  const pendingRename = new Promise((resolve) => { releaseRename = resolve; });
  installRexAgentState(firstPi, {
    env: { REX_BLOCK: "block-reload-pending" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "shell",
    renameBlock: async () => pendingRename,
  });
  firstPi.events.handler({ state: "blocked", kind: "question", message: "Keep me blocked?", source: "lane-card" });
  await new Promise((resolve) => setImmediate(resolve));

  const secondLabels = [];
  installRexAgentState(secondPi, {
    env: { REX_BLOCK: "block-reload-pending" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "? question · Keep me blocked?",
    renameBlock: async (label) => secondLabels.push(label),
  });
  secondPi.events.handler({ state: "working" });
  await new Promise((resolve) => setTimeout(resolve, 0));
  releaseRename();
  await new Promise((resolve) => setTimeout(resolve, 0));

  assert.deepEqual(secondLabels, ["shell"]);
});

test("a reload during a pending label inspect keeps the queued restore", async () => {
  const firstPi = { on() {}, events: { on(event, handler) { this.handler = handler; }, emit() {} } };
  const secondPi = { on() {}, events: { on(event, handler) { this.handler = handler; }, emit() {} } };
  let releaseInspect;
  let inspectStarted = false;
  const pendingInspect = new Promise((resolve) => { releaseInspect = () => resolve("shell"); });
  const firstLabels = [];
  const secondLabels = [];
  installRexAgentState(firstPi, {
    env: { REX_BLOCK: "block-reload-inspect" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => {
      inspectStarted = true;
      return pendingInspect;
    },
    renameBlock: async (label) => firstLabels.push(label),
  });
  firstPi.events.handler({ state: "blocked", kind: "question", message: "Wait for inspect?", source: "lane-card" });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(inspectStarted, true);

  installRexAgentState(secondPi, {
    env: { REX_BLOCK: "block-reload-inspect" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "? question · Wait for inspect?",
    renameBlock: async (label) => secondLabels.push(label),
  });
  secondPi.events.handler({ state: "working" });
  releaseInspect();
  await new Promise((resolve) => setTimeout(resolve, 0));
  await new Promise((resolve) => setTimeout(resolve, 0));

  assert.deepEqual(firstLabels, ["? question · Wait for inspect?"]);
  assert.deepEqual(secondLabels, ["shell"]);
});

test("a failed block-label inspect is retried by the next blocked state", async () => {
  const pi = { on() {}, events: { on(event, handler) { this.handler = handler; }, emit() {} } };
  let inspections = 0;
  const labels = [];
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-retry-inspect" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => {
      inspections += 1;
      if (inspections === 1) throw new Error("temporary inspect failure");
      return "shell";
    },
    renameBlock: async (label) => labels.push(label),
  });
  pi.events.handler({ state: "blocked", kind: "question", message: "First try?", source: "lane-card" });
  await new Promise((resolve) => setTimeout(resolve, 0));
  pi.events.handler({ state: "blocked", kind: "question", message: "Second try?", source: "lane-card" });
  await new Promise((resolve) => setTimeout(resolve, 0));

  assert.equal(inspections, 2);
  assert.deepEqual(labels, ["? question · Second try?"]);
});

test("Rex restores an open question's block label on session shutdown", async () => {
  const lifecycle = new Map();
  const pi = {
    on(event, handler) { lifecycle.set(event, handler); },
    events: { on(event, handler) { this.handler = handler; }, emit() {} },
  };
  const labels = [];
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-shutdown" },
    isTTY: () => true,
    write() {},
    inspectBlockLabel: async () => "shell",
    renameBlock: async (label) => labels.push(label),
  });
  pi.events.handler({ state: "blocked", kind: "question", message: "Quit while blocked?", source: "lane-card" });
  await new Promise((resolve) => setTimeout(resolve, 0));
  await lifecycle.get("session_shutdown")({}, {});

  assert.deepEqual(labels, ["? question · Quit while blocked?", "shell"]);
});

test("a lane card report follows Pi's trailing native done report", async () => {
  const pi = {
    on() {},
    events: {
      on(event, handler) { this.handler = handler; },
      emit() {},
    },
  };
  const writes = [];
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-card-order" },
    isTTY: () => true,
    write: (text) => writes.push(text),
    inspectBlockLabel: async () => "shell",
    renameBlock: async () => {},
  });

  pi.events.handler({
    state: "blocked",
    kind: "question",
    message: "Keep this card open?",
    source: "lane-card",
  });
  writes.push(rexProgramStatusReport({ state: "done" }));
  await new Promise((resolve) => setImmediate(resolve));

  assert.deepEqual(writes, [
    rexProgramStatusReport({ state: "done" }),
    rexProgramStatusReport({
      state: "blocked",
      kind: "question",
      message: "Keep this card open?",
    }),
  ]);
});

test("Rex OSC reports encode app, kind, and one-line message", () => {
  assert.equal(
    rexProgramStatusReport({
      state: "blocked",
      kind: "permission",
      message: "Approve\nthis",
    }),
    `\u001b]7501;state=blocked:kind=permission:app=pi:msg=${Buffer.from("Approve this").toString("base64")}\u001b\\`,
  );
});
