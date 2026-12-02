import { execFile } from "node:child_process";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

type RexState = "idle" | "working" | "done" | "blocked";
type BlockedKind = "permission" | "question";

export type RexStateEvent = {
  state: RexState;
  kind?: BlockedKind;
  message?: string;
};

type RexAgentStateOptions = {
  env?: NodeJS.ProcessEnv;
  isTTY?: () => boolean;
  write?: (text: string) => unknown;
  inspectBlockLabel?: () => string | undefined | Promise<string | undefined>;
  renameBlock?: (label: string) => unknown | Promise<unknown>;
};

function runRex(server: string | undefined, args: string[]): Promise<string> {
  return new Promise((resolve, reject) => {
    const commandArgs = server ? ["-S", server, ...args] : args;
    execFile("rex", commandArgs, { encoding: "utf8", timeout: 5000 }, (error, stdout) => {
      if (error) reject(error);
      else resolve(stdout);
    });
  });
}

function compactLabel(value: string, limit = 48): string {
  const oneLine = value.replace(/[\u0000-\u001f\u007f-\u009f]/g, " ").trim();
  if (oneLine.length <= limit) return oneLine;
  return `${oneLine.slice(0, Math.max(0, limit - 3)).trimEnd()}...`;
}

function blockedBlockLabel(event: RexStateEvent): string {
  if (event.kind === "permission") {
    const tool = event.message?.match(/^Permission:\s+([^\s]+)/)?.[1] ?? "permission";
    return compactLabel(`? permission · ${tool}`);
  }
  const question = typeof event.message === "string" ? event.message : "question";
  return compactLabel(`? question · ${question}`);
}

function oneLine(value: string): string {
  const encoder = new TextEncoder();
  let output = "";
  let bytes = 0;
  for (const character of value.replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")) {
    const size = encoder.encode(character).byteLength;
    if (bytes + size > 2048) break;
    output += character;
    bytes += size;
  }
  return output;
}

export function rexProgramStatusReport(event: RexStateEvent): string {
  const fields = [`state=${event.state}`];
  if (
    event.state === "blocked" &&
    (event.kind === "permission" || event.kind === "question")
  ) {
    fields.push(`kind=${event.kind}`);
  }
  fields.push("app=pi");
  if (typeof event.message === "string") {
    const message = oneLine(event.message);
    if (message.length > 0) {
      fields.push(`msg=${Buffer.from(message, "utf8").toString("base64")}`);
    }
  }
  return `\u001b]7501;${fields.join(":")}\u001b\\`;
}

export default function installRexAgentState(
  pi: ExtensionAPI,
  options: RexAgentStateOptions = {},
): void {
  const env = options.env ?? process.env;
  const isTTY = options.isTTY ?? (() => process.stdout.isTTY === true);
  const write = options.write ?? ((text) => process.stdout.write(text));
  const enabled = typeof env.REX_BLOCK === "string" &&
    env.REX_BLOCK.length > 0 &&
    isTTY();
  if (!enabled) return;

  const server = env.REX_SERVER;
  const block = env.REX_BLOCK!;
  const inspectBlockLabel = options.inspectBlockLabel ?? (async () => {
    const output = await runRex(server, ["block", "inspect", block, "--json"]);
    const label = JSON.parse(output)?.block?.label;
    return typeof label === "string" && label.length > 0 ? label : undefined;
  });
  const renameBlock = options.renameBlock ?? (
    (label: string) => runRex(server, ["block", "rename", block, label])
  );
  let normalLabel: Promise<string | undefined> | undefined;
  let blockedLabelActive = false;
  let labelQueue = Promise.resolve();

  function updateBlockLabel(event: RexStateEvent): void {
    labelQueue = labelQueue.then(async () => {
      if (event.state === "blocked") {
        normalLabel ??= Promise.resolve().then(inspectBlockLabel).catch(() => undefined);
        if (await normalLabel === undefined) return;
        await renameBlock(blockedBlockLabel(event));
        blockedLabelActive = true;
        return;
      }
      if (!blockedLabelActive) return;
      const restored = await normalLabel;
      if (restored !== undefined) await renameBlock(restored);
      blockedLabelActive = false;
    }).catch(() => {
      // Labels are best-effort; OSC status remains the source of truth.
    });
  }

  pi.events.on("dotfiles:pi-agent-state", (raw) => {
    const event = raw as RexStateEvent | undefined;
    if (!event || !["idle", "working", "done", "blocked"].includes(event.state)) {
      return;
    }
    try {
      write(rexProgramStatusReport(event));
    } catch {
      // Status is best-effort and must not interrupt Pi or Herdr reporting.
    }
    updateBlockLabel(event);
  });
}
