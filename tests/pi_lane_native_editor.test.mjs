import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import test from "node:test";

import {
  installLaneNativeEditor,
  isLaneSession,
  sessionDirMatchesAlias,
  withoutPiDirectoryEnvironment,
} from "../ai/pi/extensions/lane-native-editor-core.ts";

function laneCheckout() {
  const root = mkdtempSync(join(tmpdir(), "pi-lane-worktree-"));
  execFileSync("git", ["init", "-q", "-b", "lane/dotfiles-6", root]);
  return root;
}

function sessionHarness(name, editor, initialEditorText = "", identity = {}) {
  const listeners = new Map();
  const sessionId = identity.sessionId ?? `session-${name ?? "unnamed"}`;
  const header = identity.parentSession ? { parentSession: identity.parentSession } : null;
  const sessionFile = identity.fileless
    ? undefined
    : identity.sessionFile ?? `${identity.sessionId ?? name ?? "unnamed"}.jsonl`;
  const cwd = identity.cwd ?? process.cwd();
  const tools = new Map();
  let activeTools = identity.activeTools ?? ["bash"];
  let bashOptions;
  let userBashEnv;
  let footer = Symbol("custom footer");
  let editorText = initialEditorText;
  const terminalListeners = new Set();
  const statuses = new Map([["ralph", "Ralph loop status"]]);
  const widgets = new Map([
    ["powerline-top", Symbol("powerline widget")],
    ["ralph", Symbol("ralph widget")],
    ["other", Symbol("other widget")],
  ]);
  const ui = {
    get editor() {
      return editor;
    },
    get footer() {
      return footer;
    },
    getEditorComponent() {
      return editor;
    },
    setEditorComponent(value) {
      editor = value;
    },
    getEditorText() {
      return editorText;
    },
    actualEditorText() {
      return editorText;
    },
    setEditorText(value) {
      editorText = value;
    },
    setFooter(value) {
      footer = value;
    },
    setStatus(name, value) {
      if (value === undefined) statuses.delete(name);
      else statuses.set(name, value);
    },
    status(name) {
      return statuses.get(name);
    },
    setWidget(name, value) {
      if (value === undefined) widgets.delete(name);
      else widgets.set(name, value);
    },
    onTerminalInput(listener) {
      terminalListeners.add(listener);
      return () => terminalListeners.delete(listener);
    },
    widget(name) {
      return widgets.get(name);
    },
  };
  const ready = installLaneNativeEditor({
    on(event, listener) {
      listeners.set(event, listener);
    },
    registerTool(tool) {
      tools.set(tool.name, tool);
      if (!activeTools.includes(tool.name)) activeTools.push(tool.name);
    },
    getSettings() {
      return identity.settings ?? {};
    },
    getActiveTools() {
      return [...activeTools];
    },
    setActiveTools(names) {
      activeTools = [...names];
    },
  }, (cwd, options) => {
    bashOptions = options;
    return {
    name: "bash",
    async execute(_toolCallId, { command }, _signal, _onUpdate, ctx) {
      const spawn = options.spawnHook?.({
        command,
        cwd: ctx.cwd || cwd,
        env: { ...process.env },
      }) ?? { command, cwd: ctx.cwd || cwd, env: { ...process.env } };
      const result = spawnSync("bash", ["-lc", spawn.command], {
        cwd: spawn.cwd,
        encoding: "utf8",
        env: spawn.env,
      });
      return { status: result.status, stdout: result.stdout, stderr: result.stderr };
    },
    };
  }, ({ shellPath }) => ({
    async exec(command, commandCwd, options) {
      userBashEnv = { ...options.env };
      const result = spawnSync(shellPath || "bash", ["-lc", command], {
        cwd: commandCwd,
        encoding: "utf8",
        env: options.env,
      });
      options.onData?.(Buffer.from(result.stdout + result.stderr));
      return {
        exitCode: result.status,
        output: result.stdout + result.stderr,
      };
    },
  }));
  return {
    async start(event = {}) {
      await ready;
      await listeners.get("session_start")?.(event, {
        cwd,
        hasUI: true,
        ui,
        sessionManager: {
          getSessionName: () => name,
          getSessionId: () => sessionId,
          getSessionFile: () => sessionFile,
          getSessionDir: () => identity.sessionDir,
          getHeader: () => header,
        },
      });
    },
    ui,
    async stop(event = {}) {
      await listeners.get("session_shutdown")?.(event, {
        sessionManager: {
          getSessionId: () => sessionId,
          getSessionFile: () => sessionFile,
        },
      });
    },
    async userBash(command) {
      const event = { type: "user_bash", command, cwd, excludeFromContext: false };
      return listeners.get("user_bash")?.(event, {
        cwd,
        sessionManager: {
          getSessionName: () => name,
          getSessionId: () => sessionId,
        },
      });
    },
    tool(name) {
      return tools.get(name);
    },
    bashOptions() {
      return bashOptions;
    },
    userBashEnv() {
      return userBashEnv;
    },
    activeTools() {
      return activeTools;
    },
    input(value) {
      for (const listener of terminalListeners) listener(value);
    },
  };
}

test("lane backend detection covers Herdr and Rex without treating ordinary Pi as a lane", () => {
  assert.equal(isLaneSession("dotfiles-6", {
    HERDR_ENV: "1",
    HERDR_PANE_ID: "lane:p1",
    HERDR_WORKSPACE_ID: "lane",
  }), true, "Herdr lane detection is unchanged");
  assert.equal(isLaneSession("dotfiles-6", { REX_BLOCK: "block-1" }), true, "Rex lane is detected");
  assert.equal(isLaneSession("Refactor auth", { REX_BLOCK: "block-1" }), false, "Rex non-lane Pi is not detected");
  assert.equal(isLaneSession("dotfiles-6", {}), false, "plain terminal Pi is not detected");
});

test("lane session markers stay outside the real agent root", () => {
  const root = mkdtempSync(join(tmpdir(), "pi-lane-session-root-"));
  const agent = join(root, "agent");
  mkdirSync(join(agent, "dotfiles-6", "pi-sessions"), { recursive: true });
  const linked = join(root, "linked-agent");
  const external = join(root, "runtime", "dotfiles-6", "pi-sessions");
  mkdirSync(external, { recursive: true });
  symlinkSync(agent, linked);
  const savedAgentDir = process.env.PI_CODING_AGENT_DIR;
  try {
    assert.equal(
      sessionDirMatchesAlias(join(linked, "dotfiles-6", "pi-sessions"), "dotfiles-6", agent),
      false,
    );
    assert.equal(
      sessionDirMatchesAlias(join(linked, "missing-6", "pi-sessions"), "missing-6", agent),
      false,
    );
    assert.equal(sessionDirMatchesAlias(`${external}/.`, "dotfiles-6", agent), true);
    process.env.PI_CODING_AGENT_DIR = "";
    assert.equal(
      sessionDirMatchesAlias(
        join(process.env.HOME, ".pi", "agent", "sessions", "dotfiles-6"),
        "dotfiles-6",
      ),
      false,
    );
  } finally {
    if (savedAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = savedAgentDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("lane bash cleanup matches Pi's Windows environment casing", () => {
  const environment = {
    pi_coding_agent_dir: "shared-agent",
    PI_CODING_AGENT_SESSION_DIR: "shared-sessions",
    KEEP: "yes",
  };
  assert.deepEqual(withoutPiDirectoryEnvironment(environment, "win32"), { KEEP: "yes" });
  assert.deepEqual(withoutPiDirectoryEnvironment({ pi_coding_agent_dir: "keep" }, "linux"), {
    pi_coding_agent_dir: "keep",
  });
});

test("lane-started Pi preserves normalized Bash settings", async () => {
  process.env.HERDR_ENV = "1";
  process.env.HERDR_PANE_ID = "lane:p1";
  process.env.HERDR_WORKSPACE_ID = "lane";
  const cwd = laneCheckout();
  const lane = sessionHarness("dotfiles-6", undefined, "", {
    cwd,
    activeTools: [],
    settings: {
      shellCommandPrefix: "source ~/.profile",
      shellPath: "~/bin/custom-bash",
    },
  });
  await lane.start();
  assert.equal(lane.bashOptions().commandPrefix, "source ~/.profile");
  assert.equal(lane.bashOptions().shellPath, `${process.env.HOME}/bin/custom-bash`);
  assert.equal(lane.activeTools().includes("bash"), false);
  rmSync(cwd, { recursive: true, force: true });
});

test("lane identity survives new sessions and duplicate live instances", async () => {
  process.env.HERDR_ENV = "1";
  process.env.HERDR_PANE_ID = "lane:p1";
  process.env.HERDR_WORKSPACE_ID = "lane";
  const cwd = laneCheckout();
  const first = sessionHarness("dotfiles-6", undefined, "", {
    cwd,
    sessionId: "shared-lane-session",
    sessionFile: "/shared/lane.jsonl",
  });
  const duplicate = sessionHarness("dotfiles-6", undefined, "", {
    cwd,
    sessionId: "shared-lane-session",
    sessionFile: "/shared/lane.jsonl",
  });
  await first.start();
  await duplicate.start();

  const restartedWhileLive = sessionHarness(undefined, undefined, "", {
    sessionId: "child-from-live-lane",
    parentSession: "shared-lane-session",
  });
  await restartedWhileLive.start();
  assert.ok(restartedWhileLive.tool("bash"), "a child inherits a live lane session identity");

  await first.stop({ reason: "new" });
  const afterFirstNew = sessionHarness(undefined, undefined, "", {
    cwd,
    sessionId: "after-first-new",
    sessionDir: "/runtime/unmarked-sessions",
  });
  await afterFirstNew.start({
    reason: "new",
    previousSessionFile: "/shared/lane.jsonl",
  });
  assert.ok(afterFirstNew.tool("bash"), "/new preserves one live instance's outgoing identity");
  await afterFirstNew.stop({ reason: "reload" });
  const reloaded = sessionHarness(undefined, undefined, "", {
    cwd: tmpdir(),
    sessionId: "after-first-new",
    sessionFile: "after-first-new.jsonl",
    sessionDir: "/runtime/unmarked-sessions",
  });
  await reloaded.start({ reason: "reload" });
  assert.ok(reloaded.tool("bash"), "/reload preserves the current lane session identity");
  await reloaded.stop({ reason: "resume" });
  const resumedOrdinary = sessionHarness(undefined, undefined, "", {
    cwd,
    sessionId: "ordinary-resume",
  });
  await resumedOrdinary.start({
    reason: "resume",
    previousSessionFile: "after-first-new.jsonl",
  });
  assert.equal(resumedOrdinary.tool("bash"), undefined, "resume does not transfer lane identity");

  const ordinary = sessionHarness("ordinary", undefined, "", { sessionId: "ordinary-session" });
  await ordinary.start();
  await ordinary.stop({ reason: "new" });
  const afterOrdinaryNew = sessionHarness(undefined, undefined, "", {
    sessionId: "after-ordinary-new",
  });
  await afterOrdinaryNew.start({
    reason: "new",
    previousSessionFile: "ordinary-session.jsonl",
  });
  assert.equal(afterOrdinaryNew.tool("bash"), undefined, "ordinary /new stays ordinary");

  const child = sessionHarness(undefined, undefined, "", {
    sessionId: "later-lane-child",
    parentSession: "shared-lane-session",
  });
  await child.start();
  assert.ok(child.tool("bash"), "one duplicate shutdown does not erase a live lane identity");

  await duplicate.stop({ reason: "new" });
  const afterNew = sessionHarness(undefined, undefined, "", {
    cwd,
    sessionId: "after-new-session",
    sessionDir: "/runtime/unmarked-sessions",
  });
  await afterNew.start({
    reason: "new",
    previousSessionFile: "/shared/lane.jsonl",
  });
  assert.ok(afterNew.tool("bash"), "/new preserves identity when the final instance stops");

  const customEditor = Symbol("custom editor");
  const genericNumericSessionDir = sessionHarness(undefined, undefined, "", {
    cwd: tmpdir(),
    sessionId: "ordinary-numeric-session-dir",
    sessionFile: "/runtime/review-42/current.jsonl",
    sessionDir: "/runtime/review-42",
  });
  await genericNumericSessionDir.start({ reason: "startup" });
  assert.equal(genericNumericSessionDir.tool("bash"), undefined);

  const restartedWithSessionDir = sessionHarness(undefined, customEditor, "", {
    cwd,
    sessionId: "fresh-process-session",
    sessionFile: "/runtime/dotfiles-6/pi-sessions/current.jsonl",
    sessionDir: "/runtime/dotfiles-6/pi-sessions",
  });
  await restartedWithSessionDir.start({ reason: "startup" });
  assert.ok(restartedWithSessionDir.tool("bash"), "a per-lane session directory identifies restarts");
  assert.equal(restartedWithSessionDir.ui.editor, undefined, "directory-bound lanes use native UI");

  const insideAgentRoot = sessionHarness(undefined, undefined, "", {
    cwd,
    sessionId: "inside-agent-root",
    sessionDir: `${process.env.PI_CODING_AGENT_DIR ?? join(process.env.HOME, ".pi", "agent")}/sessions/dotfiles-6`,
  });
  await insideAgentRoot.start({ reason: "startup" });
  assert.equal(insideAgentRoot.tool("bash"), undefined, "agent-root sessions are not lane markers");

  const filelessLane = sessionHarness("dotfiles-6", undefined, "", {
    cwd,
    sessionId: "fileless-lane",
    fileless: true,
  });
  await filelessLane.start();
  assert.equal(filelessLane.tool("bash"), undefined, "lane roots need persisted transcripts");
  rmSync(cwd, { recursive: true, force: true });
});

test("lane-started Pi strips agent directories from bash children only in lanes", async () => {
  const savedAgentDir = process.env.PI_CODING_AGENT_DIR;
  const savedSessionDir = process.env.PI_CODING_AGENT_SESSION_DIR;
  const savedBashEnv = process.env.BASH_ENV;
  const fixture = mkdtempSync(join(tmpdir(), "pi-lane-bash-env-"));
  const bashEnv = join(fixture, "startup.sh");
  const cwd = join(fixture, "lane-worktree");
  execFileSync("git", ["init", "-q", "-b", "lane/dotfiles-6", cwd]);
  writeFileSync(
    bashEnv,
    "printf '%s|%s\\n' \"$PI_CODING_AGENT_DIR\" \"$PI_CODING_AGENT_SESSION_DIR\" >&2\n",
  );
  process.env.HERDR_ENV = "1";
  process.env.HERDR_PANE_ID = "lane:p1";
  process.env.HERDR_WORKSPACE_ID = "lane";
  process.env.PI_CODING_AGENT_DIR = "/shared/pi-agent";
  process.env.PI_CODING_AGENT_SESSION_DIR = "/shared/pi-sessions";
  process.env.BASH_ENV = bashEnv;

  try {
    const command = "node -e 'process.stdout.write(JSON.stringify([process.env.PI_CODING_AGENT_DIR ?? null, process.env.PI_CODING_AGENT_SESSION_DIR ?? null]))'";
    const runBash = async harness => {
      const tool = harness.tool("bash");
      const result = tool
        ? await tool.execute("fixture", { command }, undefined, undefined, { cwd: process.cwd() })
        : spawnSync("bash", ["-lc", command], {
            cwd: process.cwd(),
            encoding: "utf8",
            env: process.env,
          });
      assert.equal(result.status, 0, result.stderr);
      return { stdout: result.stdout, stderr: result.stderr };
    };

    const lane = sessionHarness("dotfiles-6", undefined, "", {
      cwd,
      sessionId: "lane-session",
    });
    await lane.start();
    assert.deepEqual(await runBash(lane), { stdout: "[null,null]", stderr: "|\n" });

    const laneChild = sessionHarness(undefined, undefined, "", {
      cwd,
      sessionId: "lane-child",
      parentSession: "lane-session",
    });
    await laneChild.start();
    assert.deepEqual(await runBash(laneChild), { stdout: "[null,null]", stderr: "|\n" });
    const laneUserBash = await lane.userBash(command);
    assert.ok(laneUserBash?.operations, "lane user Bash must supply sanitized operations");
    const userResult = await laneUserBash.operations.exec(command, process.cwd(), { onData: () => {} });
    assert.equal(userResult.exitCode, 0);
    assert.equal(userResult.output, "[null,null]|\n");
    assert.ok(
      lane.userBashEnv().PATH.split(delimiter).includes("/shared/pi-agent/bin"),
      "interactive Bash keeps Pi's managed bin directory",
    );

    const interactive = sessionHarness("Refactor auth", undefined);
    await interactive.start();
    assert.deepEqual(await runBash(interactive), {
      stdout: '["/shared/pi-agent","/shared/pi-sessions"]',
      stderr: "/shared/pi-agent|/shared/pi-sessions\n",
    });

    const numericSameBranch = sessionHarness("review-42", undefined, "", { cwd });
    await numericSameBranch.start();
    assert.deepEqual(await runBash(numericSameBranch), {
      stdout: '["/shared/pi-agent","/shared/pi-sessions"]',
      stderr: "/shared/pi-agent|/shared/pi-sessions\n",
    });

    const numericOutsideLane = sessionHarness("review-42", undefined, "", {
      cwd: tmpdir(),
    });
    await numericOutsideLane.start();
    assert.deepEqual(await runBash(numericOutsideLane), {
      stdout: '["/shared/pi-agent","/shared/pi-sessions"]',
      stderr: "/shared/pi-agent|/shared/pi-sessions\n",
    });

    const interactiveChild = sessionHarness(undefined, undefined, "", {
      sessionId: "ordinary-child",
      parentSession: "session-Refactor auth",
    });
    await interactiveChild.start();
    assert.deepEqual(await runBash(interactiveChild), {
      stdout: '["/shared/pi-agent","/shared/pi-sessions"]',
      stderr: "/shared/pi-agent|/shared/pi-sessions\n",
    });
  } finally {
    if (savedAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = savedAgentDir;
    if (savedSessionDir === undefined) delete process.env.PI_CODING_AGENT_SESSION_DIR;
    else process.env.PI_CODING_AGENT_SESSION_DIR = savedSessionDir;
    if (savedBashEnv === undefined) delete process.env.BASH_ENV;
    else process.env.BASH_ENV = savedBashEnv;
    rmSync(fixture, { recursive: true, force: true });
  }
});

test("Rex lane-started Pi uses the native editor", async () => {
  const saved = Object.fromEntries(["HERDR_ENV", "HERDR_PANE_ID", "HERDR_WORKSPACE_ID", "REX_BLOCK"].map((name) => [name, process.env[name]]));
  delete process.env.HERDR_ENV;
  delete process.env.HERDR_PANE_ID;
  delete process.env.HERDR_WORKSPACE_ID;
  process.env.REX_BLOCK = "block-1";
  const cwd = laneCheckout();
  try {
    const lane = sessionHarness("dotfiles-6", Symbol("custom editor"), "", { cwd });
    await lane.start();
    assert.equal(lane.ui.editor, undefined, "a Rex lane must use Pi's native editor");
  } finally {
    rmSync(cwd, { recursive: true, force: true });
    for (const [name, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  }
});

test("lane-started Pi rejects custom editors but keeps ordinary sessions unchanged", async () => {
  const original = Symbol("original editor");
  const late = Symbol("late editor");

  process.env.HERDR_ENV = "1";
  process.env.HERDR_PANE_ID = "lane:p1";
  process.env.HERDR_WORKSPACE_ID = "lane";
  const lane = sessionHarness("dotfiles-183", original);
  await lane.start();
  assert.equal(lane.ui.editor, undefined, "a lane must start with Pi's native editor");
  assert.equal(lane.ui.footer, undefined, "a lane must use Pi's native footer");
  assert.equal(lane.ui.widget("powerline-top"), undefined, "a lane must remove Powerline widgets");
  assert.equal(lane.ui.status("ralph"), undefined, "a lane must remove Ralph status");
  assert.equal(lane.ui.widget("ralph"), undefined, "a lane must remove Ralph widgets");
  assert.ok(lane.ui.widget("other"), "a lane keeps unrelated widgets");
  assert.ok(lane.ui.getEditorText(), "a lane briefly blocks startup welcome overlays");
  assert.equal(lane.ui.actualEditorText(), "", "the startup guard must not create a visible draft");
  lane.input("\u001b[6;20;10t");
  assert.ok(lane.ui.getEditorText(), "terminal protocol replies must keep the welcome guard active");
  lane.input("R");
  assert.equal(lane.ui.getEditorText(), "", "the startup guard ends when lane input begins");
  lane.ui.setEditorComponent(late);
  lane.ui.setFooter(late);
  lane.ui.setWidget("powerline-late", late);
  lane.ui.setStatus("ralph", "late Ralph status");
  lane.ui.setWidget("ralph", late);
  assert.equal(lane.ui.editor, undefined, "a later extension cannot replace the lane editor");
  assert.equal(lane.ui.footer, undefined, "a later Powerline setup cannot replace the lane footer");
  assert.equal(lane.ui.widget("powerline-late"), undefined, "later Powerline widgets stay disabled");
  assert.equal(lane.ui.status("ralph"), undefined, "later Ralph status stays disabled");
  assert.equal(lane.ui.widget("ralph"), undefined, "later Ralph widgets stay disabled");

  const interactive = sessionHarness("Refactor auth", original);
  await interactive.start();
  assert.equal(interactive.ui.editor, original, "ordinary named Pi keeps its configured editor");
  assert.ok(interactive.ui.footer, "ordinary Pi keeps its configured footer");
  assert.ok(interactive.ui.widget("powerline-top"), "ordinary Pi keeps its Powerline widget");
  assert.ok(interactive.ui.status("ralph"), "ordinary Pi keeps its Ralph status");
  assert.ok(interactive.ui.widget("ralph"), "ordinary Pi keeps its Ralph widget");
  interactive.ui.setEditorComponent(late);
  assert.equal(interactive.ui.editor, late, "ordinary Pi keeps accepting editor changes");

  const resumed = sessionHarness("dotfiles-184", original, "existing draft");
  await resumed.start();
  assert.equal(resumed.ui.actualEditorText(), "existing draft", "lane reloads preserve existing draft text");
});
