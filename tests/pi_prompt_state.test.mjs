import assert from "node:assert/strict";
import test from "node:test";

import installPiPromptState from "../ai/pi/extensions/pi-prompt-state.ts";

function createHarness() {
  const handlers = new Map();
  const emitted = [];
  const pi = {
    on(event, handler) {
      handlers.set(event, handler);
    },
    events: {
      on(event, handler) {
        handlers.set(event, handler);
      },
      emit(event, data) {
        emitted.push({ event, data });
      },
    },
  };

  installPiPromptState(pi);
  return { emitted, handlers };
}

function piPermissionPrompt(handlers, requestId, surface, value) {
  handlers.get("permissions:ui_prompt")({ requestId, surface, value });
}

function piPermissionDecision(handlers, requestId) {
  handlers.get("permissions:decision")({ requestId });
}

test("reports Pi UI prompts as blocked questions until the prompt ends", () => {
  const { emitted, handlers } = createHarness();

  handlers.get("ui_prompt_start")({ kind: "confirm", title: "Choose a provider" });
  handlers.get("ui_prompt_end")({ kind: "confirm", title: "Choose a provider" });

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "question", label: "Choose a provider" },
    },
    {
      event: "dotfiles:pi-blocked",
      data: { active: false, kind: "question" },
    },
  ]);
});

test("uses permission broadcasts instead of classifying a custom prompt as a question", () => {
  const { emitted, handlers } = createHarness();

  piPermissionPrompt(handlers, "request-1", "bash", "git push origin lane/example-1");
  handlers.get("ui_prompt_start")({ kind: "custom", title: "Permission required" });
  piPermissionDecision(handlers, "request-1");
  handlers.get("ui_prompt_end")({ kind: "custom", title: "Permission required" });

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: {
        active: true,
        kind: "permission",
        label: "Permission: bash git push origin lane/example-1",
      },
    },
    {
      event: "dotfiles:pi-blocked",
      data: { active: false, kind: "permission" },
    },
  ]);
});

test("ignores decisions for permission requests that never displayed a prompt", () => {
  const { emitted, handlers } = createHarness();

  piPermissionDecision(handlers, "request-never-shown");

  assert.deepEqual(emitted, []);
});

test("balances overlapping permission broadcasts on one active UI span", () => {
  const { emitted, handlers } = createHarness();

  piPermissionPrompt(handlers, "request-1", "bash", "secret-a");
  piPermissionPrompt(handlers, "request-2", "bash", "secret-b");
  piPermissionDecision(handlers, "request-1");
  piPermissionDecision(handlers, "request-2");

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "permission", label: "Permission: bash secret-a" },
    },
    {
      event: "dotfiles:pi-blocked",
      data: { active: false, kind: "permission" },
    },
  ]);
});

test("settling the turn clears stale permission prompt tracking", () => {
  const { emitted, handlers } = createHarness();

  piPermissionPrompt(handlers, "request-stale", "bash", "secret");
  handlers.get("ui_prompt_start")({ kind: "custom" });
  handlers.get("agent_settled")({}, { isIdle: () => true });
  handlers.get("ui_prompt_start")({ kind: "input", title: "Question" });

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "permission", label: "Permission: bash secret" },
    },
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "question", label: "Question" },
    },
  ]);
});

test("a new session clears stale permission tracking", () => {
  const { emitted, handlers } = createHarness();

  piPermissionPrompt(handlers, "request-stale", "bash", "secret");
  handlers.get("ui_prompt_start")({ kind: "custom" });
  handlers.get("session_start")({ reason: "resume" });
  piPermissionPrompt(handlers, "request-fresh", "bash", "secret");

  assert.equal(emitted.filter(({ data }) => data.active === true).length, 2);
  assert.equal(emitted.at(-1).data.kind, "permission");
});

test("uses a readable fallback when a prompt has no title", () => {
  const { emitted, handlers } = createHarness();

  handlers.get("ui_prompt_start")({ kind: "select" });

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "question", label: "Select" },
    },
  ]);
});

test("uses a generic fallback for an unknown prompt kind", () => {
  const { emitted, handlers } = createHarness();

  handlers.get("ui_prompt_start")({ kind: "future-prompt", title: "  " });

  assert.deepEqual(emitted, [
    {
      event: "dotfiles:pi-blocked",
      data: { active: true, kind: "question", label: "Prompt" },
    },
  ]);
});

test("uses a string fallback for an inherited prompt-kind key", () => {
  const { emitted, handlers } = createHarness();

  handlers.get("ui_prompt_start")({ kind: "constructor" });

  assert.equal(typeof emitted[0].data.label, "string");
  assert.equal(emitted[0].data.label, "Prompt");
});
