// Shared Pi lifecycle and blocked state for terminal status consumers.
// @ts-nocheck

import { createHash } from "node:crypto";
import { closeSync, fstatSync, lstatSync, openSync, readSync } from "node:fs";
import path from "node:path";

type AgentState = "working" | "blocked" | "idle" | "done";
type BlockedKind = "permission" | "question";

type LaneQuestionCard = {
  fingerprint: string;
  message?: string;
};

type BoundedFileRead = {
  content?: string;
  fingerprint: string;
};

type AgentStateOptions = {
  env?: NodeJS.ProcessEnv;
};

const MAX_LANE_QUESTION_BYTES = 64 * 1024;
const CONSUMED_LANE_QUESTIONS = Symbol.for("dotfiles.pi.consumed-lane-questions");

function consumedLaneQuestions(): Map<string, string> {
  const root = globalThis as unknown as Record<symbol, unknown>;
  const existing = root[CONSUMED_LANE_QUESTIONS];
  if (existing instanceof Map) return existing as Map<string, string>;
  const created = new Map<string, string>();
  root[CONSUMED_LANE_QUESTIONS] = created;
  return created;
}

function laneSessionKey(ctx: any, env: NodeJS.ProcessEnv): string | undefined {
  const sessionId = ctx?.sessionManager?.getSessionId?.();
  const sessionFile = ctx?.sessionManager?.getSessionFile?.();
  const session = typeof sessionId === "string" && sessionId.length > 0
    ? sessionId
    : typeof sessionFile === "string" && sessionFile.length > 0 ? sessionFile : undefined;
  return session ? JSON.stringify([env.REX_BLOCK, session]) : undefined;
}

function readBoundedFile(file: string): BoundedFileRead | undefined {
  let stat;
  try {
    stat = lstatSync(file);
  } catch (error) {
    const code = (error as NodeJS.ErrnoException | undefined)?.code;
    return code === "ENOENT" || code === "ENOTDIR"
      ? undefined
      : { fingerprint: createHash("sha256").update(`${file}:${code ?? "error"}`).digest("hex") };
  }
  const fingerprint = `${stat.dev}:${stat.ino}:${stat.size}:${stat.mtimeMs}`;
  if (!stat.isFile() || stat.size > MAX_LANE_QUESTION_BYTES) return { fingerprint };

  let fd: number | undefined;
  try {
    fd = openSync(file, "r");
    const opened = fstatSync(fd);
    if (opened.dev !== stat.dev || opened.ino !== stat.ino) return { fingerprint };
    const buffer = Buffer.allocUnsafe(stat.size);
    let offset = 0;
    while (offset < buffer.length) {
      const count = readSync(fd, buffer, offset, buffer.length - offset, offset);
      if (count === 0) break;
      offset += count;
    }
    if (offset !== stat.size) return { fingerprint };
    return {
      content: buffer.toString("utf8"),
      fingerprint: createHash("sha256").update(buffer).digest("hex"),
    };
  } catch {
    return { fingerprint };
  } finally {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {
        // A completed bounded read must not affect Pi state reporting.
      }
    }
  }
}

function firstLineQuestion(value: string): string | undefined {
  const first = value
    .replace(/\r\n/g, "\n")
    .split("\n", 1)[0]
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")
    .trim();
  if (!first) return undefined;
  return first.length <= 120 ? first : `${first.slice(0, 117).trimEnd()}...`;
}

function laneQuestionCard(ctx: any, env: NodeJS.ProcessEnv): LaneQuestionCard | undefined {
  if (!env.REX_BLOCK) return undefined;
  const cwd = ctx?.cwd;
  const sessionName = ctx?.sessionManager?.getSessionName?.();
  if (typeof cwd !== "string" || typeof sessionName !== "string") return undefined;

  const number = path.basename(cwd);
  const worktrees = path.dirname(cwd);
  if (!/^\d+$/.test(number) || path.basename(worktrees) !== "worktrees") return undefined;
  if (!sessionName.endsWith(`-${number}`)) return undefined;

  const reports = path.join(path.dirname(worktrees), "reports");
  const cardPath = path.join(reports, `${number}-question.json`);
  const cardRead = readBoundedFile(cardPath);
  if (cardRead === undefined) return undefined;
  const { fingerprint } = cardRead;
  if (cardRead.content === undefined) return { fingerprint };

  try {
    const card = JSON.parse(cardRead.content);
    if (!card || typeof card !== "object" || card.lane !== sessionName ||
        typeof card.id !== "string" ||
        !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(card.id)) {
      return { fingerprint };
    }
    const message = typeof card.question === "string"
      ? firstLineQuestion(card.question)
      : undefined;
    const answerRead = readBoundedFile(path.join(reports, `answer-${card.id}.json`));
    if (answerRead?.content !== undefined) {
      try {
        const answer = JSON.parse(answerRead.content);
        if (answer?.id === card.id && answer?.lane === sessionName &&
            answer?.card_sha256 === fingerprint && answer?.stage === "Sent") {
          return undefined;
        }
      } catch {
        // A malformed answer receipt never closes a question.
      }
    }
    return { fingerprint, message };
  } catch {
    return { fingerprint };
  }
}

export default function (pi, options: AgentStateOptions = {}) {
  const env = options.env ?? process.env;
  let agentActive = false;
  let turnSettled = false;
  let laneQuestionActive: string | undefined;
  let laneQuestionMessage: string | undefined;
  let laneQuestionConsumed: string | undefined;
  let laneQuestionSession: string | undefined;
  let sessionContext: any;
  const blocked = {
    permission: { count: 0, message: undefined as string | undefined },
    question: { count: 0, message: undefined as string | undefined },
  };
  let lastState: AgentState | undefined;
  let lastKind: BlockedKind | undefined;
  let lastMessage: string | undefined;
  let lastSource: "lane-card" | undefined;
  let rootSession = false;

  function desiredState(): {
    state: AgentState;
    kind?: BlockedKind;
    message?: string;
    source?: "lane-card";
  } {
    if (blocked.permission.count > 0) {
      return { state: "blocked", kind: "permission", message: blocked.permission.message };
    }
    if (blocked.question.count > 0) {
      return {
        state: "blocked",
        kind: "question",
        message: blocked.question.message,
        source: laneQuestionActive ? "lane-card" : undefined,
      };
    }
    if (agentActive) {
      return { state: "working" };
    }
    return { state: turnSettled ? "done" : "idle" };
  }

  function setLaneQuestion(ctx: any): void {
    const card = laneQuestionCard(ctx, env);
    if (!card || card.fingerprint === laneQuestionConsumed) {
      laneQuestionActive = undefined;
      laneQuestionMessage = undefined;
      blocked.question.count = 0;
      blocked.question.message = undefined;
      return;
    }
    laneQuestionActive = card.fingerprint;
    laneQuestionMessage = card.message;
    blocked.question.count = 1;
    blocked.question.message = laneQuestionMessage;
  }

  function publishState(force = false) {
    const next = desiredState();
    if (
      !force &&
      next.state === lastState &&
      next.kind === lastKind &&
      next.message === lastMessage &&
      next.source === lastSource
    ) {
      return;
    }
    lastState = next.state;
    lastKind = next.kind;
    lastMessage = next.message;
    lastSource = next.source;
    pi.events.emit?.("dotfiles:pi-agent-state", next);
  }

  pi.events.on("dotfiles:pi-blocked", (data) => {
    if (!rootSession) {
      return;
    }
    const kind: BlockedKind = data?.kind === "permission" ? "permission" : "question";
    if (!data?.active) {
      blocked[kind].count = Math.max(0, blocked[kind].count - 1);
      if (blocked[kind].count === 0) {
        blocked[kind].message = undefined;
      } else if (kind === "question" && blocked[kind].count === 1 && laneQuestionActive) {
        blocked[kind].message = laneQuestionMessage;
      }
      publishState();
      return;
    }

    blocked[kind].count += 1;
    blocked[kind].message = typeof data.label === "string" ? data.label : undefined;
    publishState();
  });

  pi.on("session_start", (_event, ctx) => {
    sessionContext = ctx;
    // RPC can report hasUI=true, so mode is the reliable TUI gate.
    if (ctx?.mode !== "tui") {
      return;
    }
    rootSession = true;
    for (const kind of ["permission", "question"] as const) {
      blocked[kind].count = 0;
      blocked[kind].message = undefined;
    }
    laneQuestionActive = undefined;
    laneQuestionMessage = undefined;
    laneQuestionSession = laneSessionKey(ctx, env);
    laneQuestionConsumed = laneQuestionSession
      ? consumedLaneQuestions().get(laneQuestionSession)
      : undefined;
    // A reload can replace this extension mid-run without emitting another agent_start.
    agentActive = ctx?.isIdle?.() === false;
    turnSettled = false;
    if (!agentActive) setLaneQuestion(ctx);
    publishState(true);
  });

  pi.on("agent_start", (_event, ctx) => {
    if (!rootSession) {
      return;
    }
    sessionContext = ctx;
    if (laneQuestionActive) {
      laneQuestionConsumed = laneQuestionActive;
      if (laneQuestionSession) {
        consumedLaneQuestions().set(laneQuestionSession, laneQuestionActive);
      }
      laneQuestionActive = undefined;
      laneQuestionMessage = undefined;
      blocked.question.count = 0;
      blocked.question.message = undefined;
    }
    agentActive = true;
    turnSettled = false;
    publishState();
  });

  pi.on("agent_settled", (_event, ctx) => {
    if (!rootSession || ctx?.isIdle?.() !== true) {
      return;
    }

    agentActive = false;
    turnSettled = true;
    blocked.permission.count = 0;
    blocked.permission.message = undefined;
    blocked.question.count = 0;
    blocked.question.message = undefined;
    setLaneQuestion(sessionContext ?? ctx);
    publishState();
  });
}
