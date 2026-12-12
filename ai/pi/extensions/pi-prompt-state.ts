import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const PROMPT_KIND_LABELS: Record<string, string> = {
  select: "Select",
  confirm: "Confirm",
  input: "Input",
  editor: "Editor",
  custom: "Custom prompt",
};

const MAX_PROMPT_SUMMARY_LENGTH = 120;
const REDACTED = "[redacted]";

function oneLine(value: string): string {
  return value.replace(/[\r\n].*$/s, "").replace(/[\u0000-\u001f\u007f-\u009f]/g, " ").trim();
}

function truncate(value: string, limit = MAX_PROMPT_SUMMARY_LENGTH): string {
  if (value.length <= limit) return value;
  return `${value.slice(0, Math.max(0, limit - 3)).trimEnd()}...`;
}

function promptLabel(event: { kind?: string; title?: string }): string {
  if (typeof event.title === "string") {
    const title = oneLine(event.title);
    if (title.length > 0) return truncate(title);
  }
  if (typeof event.kind === "string" && Object.hasOwn(PROMPT_KIND_LABELS, event.kind)) {
    return PROMPT_KIND_LABELS[event.kind];
  }
  return "Prompt";
}

function redactPermissionValue(value: string): string {
  return oneLine(value)
    .replace(
      /\s+(?:-H|--header)\s+(?:["'])[^"']*(?:authorization|proxy-authorization|cookie)[^"']*(?:["'])/gi,
      ` ${REDACTED}`,
    )
    .replace(
      /\b([A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|API_KEY|AUTH)[A-Z0-9_]*)=("[^"]*"|'[^']*'|[^\s]+)/gi,
      `$1=${REDACTED}`,
    )
    .replace(
      /((?:--?)(?:token|secret|password|passwd|credential|api[-_]?key|auth(?:orization)?))(?:=|\s+)("[^"]*"|'[^']*'|[^\s]+)/gi,
      `$1=${REDACTED}`,
    )
    .replace(/\b(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]+/g, REDACTED)
    .replace(/\b[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}(?:\.[A-Za-z0-9_-]*)?/g, REDACTED)
    .replace(/(\b[a-z][a-z0-9+.-]*:\/\/)[^\s/@]+@/gi, `$1${REDACTED}@`);
}

function permissionLabel(event: {
  surface?: unknown;
  value?: unknown;
}): string {
  const surface = typeof event.surface === "string" ? oneLine(event.surface) : "";
  const value = typeof event.value === "string" ? redactPermissionValue(event.value) : "";
  return truncate(["Permission:", surface, value].filter(Boolean).join(" "));
}

export default function piPromptState(pi: ExtensionAPI): void {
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
      pi.events.emit("dotfiles:pi-blocked", {
        active: true,
        kind: "permission",
        label: permissionLabel(event),
      });
    }
  });

  pi.events.on("permissions:decision", (raw) => {
    const requestId = (raw as { requestId?: unknown } | undefined)?.requestId;
    if (typeof requestId !== "string" || !openPermissions.delete(requestId)) {
      return;
    }
    if (openPermissions.size === 0) {
      pi.events.emit("dotfiles:pi-blocked", { active: false, kind: "permission" });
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
    pi.events.emit("dotfiles:pi-blocked", {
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
    pi.events.emit("dotfiles:pi-blocked", { active: false, kind: "question" });
  });
}
