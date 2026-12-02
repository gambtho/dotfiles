import assert from "node:assert/strict";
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

function createHarness({ normalLabel = "shell" } = {}) {
  const lifecycle = new Map();
  const broadcastHandlers = new Map();
  const broadcasts = new Map();
  const writes = [];
  const labels = [];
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
        broadcasts.get(event)?.(data);
      },
    },
  };

  installPiPromptState(pi);
  installPiAgentState(pi);
  installRexAgentState(pi, {
    env: { REX_BLOCK: "block-1", REX_SERVER: "server-1" },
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
    flushLabels: () => new Promise((resolve) => setTimeout(resolve, 0)),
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
