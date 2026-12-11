import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

// The child runs in a real Rex PTY. Drive each transition only after the server
// has observed the previous one. No Pi credentials or provider calls are needed.
const driver = `
  import { createInterface } from 'node:readline';
  import installAgent from './ai/pi/extensions/pi-agent-state.ts';
  import installPrompt from './ai/pi/extensions/pi-prompt-state.ts';
  import installRex from './ai/pi/extensions/rex-agent-state.ts';
  const lifecycle = new Map(), events = new Map();
  function add(map, event, handler) {
    if (!map.has(event)) map.set(event, []);
    map.get(event).push(handler);
  }
  const pi = {
    on: (event, handler) => add(lifecycle, event, handler),
    events: {
      on: (event, handler) => add(events, event, handler),
      emit: (event, data) => events.get(event)?.forEach(handler => handler(data)),
    },
  };
  installPrompt(pi);
  installAgent(pi);
  installRex(pi);
  const idle = { mode: 'tui', isIdle: () => true };
  async function emit(event, data = {}, ctx = idle) {
    for (const handler of lifecycle.get(event) ?? []) await handler(data, ctx);
  }
  await emit('session_start');
  for await (const line of createInterface({ input: process.stdin })) {
    if (line === 'work') await emit('agent_start', {}, { ...idle, isIdle: () => false });
    if (line === 'question') await emit('ui_prompt_start', { kind: 'input', title: 'Continue?' });
    if (line === 'permission') {
      await emit('ui_prompt_end');
      pi.events.emit('permissions:ui_prompt', { requestId: 'test', surface: 'bash', value: 'echo ok' });
      await emit('ui_prompt_start', { kind: 'custom' });
    }
    if (line === 'done') {
      pi.events.emit('permissions:decision', { requestId: 'test' });
      await emit('ui_prompt_end');
      await emit('agent_settled');
    }
  }
`;

async function eventually(read, matches, label) {
  const deadline = Date.now() + 5000;
  let value;
  do {
    value = read();
    if (matches(value)) return value;
    await delay(50);
  } while (Date.now() < deadline);
  assert.fail(`Rex did not report ${label}: ${JSON.stringify(value)}`);
}

test("Rex observes Pi working, question, permission and done in a real PTY", { timeout: 35_000 }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "rex-pi-"));
  const address = `unix://${join(dir, "server.sock")}`;
  const config = join(dir, "init.lua");
  writeFileSync(config, "");
  const env = { HOME: dir, PATH: process.env.PATH, REX_RUNTIME_DIR: dir, XDG_CONFIG_HOME: dir, XDG_STATE_HOME: dir };
  const rex = (args) => execFileSync("rex", ["--autostart=false", "--server", address, "--timeout", "1s", ...args], {
    env, encoding: "utf8", timeout: 2000, stdio: ["ignore", "pipe", "pipe"],
  });
  const server = spawn("rex", ["server", "run", "--listen", address, "--restore=false", "--config", config, "--state-dir", dir], {
    env, stdio: "ignore",
  });
  const closed = new Promise((resolve) => server.once("close", resolve));
  t.after(async () => {
    server.kill();
    await closed;
    rmSync(dir, { recursive: true, force: true });
  });
  await once(server, "spawn");
  await eventually(() => {
    try { return JSON.parse(rex(["api", "call", "server.version"])); } catch { return null; }
  }, (release) => typeof release?.rex_version === "string", "its version");
  const repo = fileURLToPath(new URL("../", import.meta.url));
  const { session_id } = JSON.parse(rex(["new", "--json", "--shell=none", "--cwd", repo, "pi-state-test", "--", process.execPath, "--input-type=module", "-e", driver]));
  assert.ok(session_id);
  const view = JSON.parse(rex(["api", "call", "session.view", JSON.stringify({ session_id })]));
  const block_id = view.windows[0].focused_block_id;
  assert.ok(block_id);
  const terminal = (method, args = {}) => JSON.parse(rex([
    "api", "call", `com.superlogical.terminal.${method}`,
    JSON.stringify({ session_id, block_id, args }),
  ]));
  const status = (state, kind, msg) => eventually(
    () => terminal("program_status").records.find((record) => record.app === "pi" && !record.id),
    (record) => record?.state === state && record.kind === kind && record.msg === msg,
    kind ?? state,
  );
  await status("idle");
  for (const [command, state, kind, message] of [
    ["work", "working"],
    ["question", "blocked", "question", "Continue?"],
    ["permission", "blocked", "permission", "Permission: bash echo ok"],
    ["done", "done"],
  ]) {
    terminal("write", { data: `${command}\r` });
    await status(state, kind, message);
  }
});
