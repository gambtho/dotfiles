import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const PROMPT_KIND_LABELS: Record<string, string> = {
  select: "Select",
  confirm: "Confirm",
  input: "Input",
  editor: "Editor",
  custom: "Custom prompt",
};

function promptLabel(event: { kind?: string; title?: string }): string {
  if (typeof event.title === "string" && event.title.trim().length > 0) {
    return event.title;
  }
  if (typeof event.kind === "string" && Object.hasOwn(PROMPT_KIND_LABELS, event.kind)) {
    return PROMPT_KIND_LABELS[event.kind];
  }
  return "Prompt";
}

function permissionLabel(): string {
  return "Permission required";
}

export default function herdrPromptState(pi: ExtensionAPI): void {
  const openPermissions = new Set<string>();
  let nativePromptIsPermission = false;

  pi.events.on("permissions:ui_prompt", (raw) => {
    const event = raw as {
      requestId?: unknown;
      surface?: unknown;
      value?: unknown;
    };
    if (typeof event?.requestId !== "string" || openPermissions.has(event.requestId)) {
      return;
    }
    const wasIdle = openPermissions.size === 0;
    openPermissions.add(event.requestId);
    if (wasIdle) {
      pi.events.emit("herdr:blocked", {
        active: true,
        kind: "permission",
        label: permissionLabel(),
      });
    }
  });

  pi.events.on("permissions:decision", (raw) => {
    const requestId = (raw as { requestId?: unknown } | undefined)?.requestId;
    if (typeof requestId !== "string" || !openPermissions.delete(requestId)) {
      return;
    }
    if (openPermissions.size === 0) {
      pi.events.emit("herdr:blocked", { active: false, kind: "permission" });
    }
  });

  pi.on("session_start", () => {
    openPermissions.clear();
    nativePromptIsPermission = false;
  });

  pi.on("agent_settled", (_event, ctx) => {
    if (ctx?.isIdle?.() !== true || openPermissions.size === 0) return;
    openPermissions.clear();
    nativePromptIsPermission = false;
  });

  pi.on("ui_prompt_start", (event) => {
    if (openPermissions.size > 0) {
      nativePromptIsPermission = true;
      return;
    }
    pi.events.emit("herdr:blocked", {
      active: true,
      kind: "question",
      label: promptLabel(event),
    });
  });

  pi.on("ui_prompt_end", () => {
    if (nativePromptIsPermission) {
      nativePromptIsPermission = false;
      return;
    }
    pi.events.emit("herdr:blocked", { active: false, kind: "question" });
  });
}
