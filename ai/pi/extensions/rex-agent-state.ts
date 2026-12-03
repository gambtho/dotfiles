import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

type RexState = "idle" | "working" | "done" | "blocked";
type BlockedKind = "permission" | "question";

export type RexStateEvent = {
  state: RexState;
  kind?: BlockedKind;
  message?: string;
  source?: "lane-card";
};

type RexAgentStateOptions = {
  env?: NodeJS.ProcessEnv;
  isTTY?: () => boolean;
  write?: (text: string) => unknown;
};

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

  let pendingLaneCardReport: ReturnType<typeof setImmediate> | undefined;

  pi.events.on("dotfiles:pi-agent-state", (raw) => {
    const event = raw as RexStateEvent | undefined;
    if (!event || !["idle", "working", "done", "blocked"].includes(event.state)) {
      return;
    }
    const report = () => {
      try {
        write(rexProgramStatusReport(event));
      } catch {
        // Status is best-effort and must not interrupt Pi or Herdr reporting.
      }
    };
    if (event.source === "lane-card") {
      if (pendingLaneCardReport) clearImmediate(pendingLaneCardReport);
      // Pi's TUI writes its native turn-done OSC after agent_settled listeners.
      // Let that trailing report land first, then publish the card state last.
      pendingLaneCardReport = setImmediate(() => {
        pendingLaneCardReport = undefined;
        report();
      });
    } else {
      if (pendingLaneCardReport) {
        clearImmediate(pendingLaneCardReport);
        pendingLaneCardReport = undefined;
      }
      report();
    }
  });
}
