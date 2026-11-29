import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

type EditorComponent = unknown;

const RALPH_UI_NAME = "ralph";

const POWERLINE_WIDGETS = [
  "powerline-status",
  "powerline-top",
  "powerline-secondary",
  "powerline-bash-transcript",
  "powerline-pending-send",
  "powerline-queue-preview",
  "powerline-last-prompt",
] as const;

type LaneEditorUi = {
  setEditorComponent(component: EditorComponent | undefined): void;
  getEditorText(): string;
  setFooter(component: unknown | undefined): void;
  setStatus(name: string, component: unknown | undefined): void;
  setWidget(name: string, component: unknown | undefined, options?: unknown): void;
  onTerminalInput(listener: (data: string) => unknown): () => void;
};

type SessionStartContext = {
  hasUI: boolean;
  ui: LaneEditorUi;
  sessionManager?: {
    getSessionName?(): string | undefined;
    getSessionId?(): string;
    getHeader?(): { parentSession?: string } | null;
  };
};

type SessionShutdownContext = {
  sessionManager?: {
    getSessionId?(): string;
  };
};

type BashSpawnContext = {
  command: string;
  cwd: string;
  env: Record<string, string | undefined>;
};

type BashToolOptions = {
  commandPrefix?: string;
  shellPath?: string;
  spawnHook?: (context: BashSpawnContext) => BashSpawnContext;
};

type BashToolFactory<Tool> = (cwd: string, options: BashToolOptions) => Tool;

type ExtensionApi<Tool> = {
  on(event: "session_start", listener: (event: unknown, ctx: SessionStartContext) => void): void;
  on(event: "session_shutdown", listener: (event: unknown, ctx: SessionShutdownContext) => void): void;
  registerTool(tool: Tool): void;
  getSettings(): { shellCommandPrefix?: string; shellPath?: string };
};

const LANE_SESSION_IDS = Symbol.for("dotfiles.pi.lane-session-ids");

function laneSessionIds(): Set<string> {
  const root = globalThis as unknown as Record<symbol, unknown>;
  const existing = root[LANE_SESSION_IDS];
  if (existing instanceof Set) return existing as Set<string>;
  const created = new Set<string>();
  root[LANE_SESSION_IDS] = created;
  return created;
}

function normalizeShellPath(input: string | undefined): string | undefined {
  if (!input) return input;
  let normalized = input;
  if (process.platform === "win32" && normalized.startsWith("/") && !normalized.startsWith("//") && !normalized.includes("\\")) {
    const drive = normalized.match(/^\/(?:mnt\/|cygdrive\/)?([a-z])(?:\/(.*))?$/i);
    if (drive) normalized = `${drive[1].toUpperCase()}:\\${drive[2]?.replaceAll("/", "\\") ?? ""}`;
  }
  if (normalized === "~") return homedir();
  if (normalized.startsWith("~/") || (process.platform === "win32" && normalized.startsWith("~\\"))) {
    return join(homedir(), normalized.slice(2));
  }
  if (/^file:\/\//.test(normalized)) return fileURLToPath(normalized);
  return normalized;
}

function isTerminalCellSizeResponse(data: string): boolean {
  return data.startsWith("\u001b[6;") && /^6;\d+;\d+t$/.test(data.slice(2));
}

export function isLaneSession(
  name: string | undefined,
  env: Readonly<Record<string, string | undefined>> = process.env,
): boolean {
  return env.HERDR_ENV === "1" &&
    Boolean(env.HERDR_PANE_ID) &&
    Boolean(env.HERDR_WORKSPACE_ID) &&
    typeof name === "string" &&
    /^[a-z0-9][a-z0-9-]*-\d+$/.test(name);
}

export function installLaneNativeEditor<Tool>(
  pi: ExtensionApi<Tool>,
  createBashTool: BashToolFactory<Tool>,
): void {
  let laneBashRegistered = false;

  pi.on("session_start", (_event, ctx) => {
    const sessionId = ctx.sessionManager?.getSessionId?.();
    const parentSession = ctx.sessionManager?.getHeader?.()?.parentSession;
    const laneSession = isLaneSession(ctx.sessionManager?.getSessionName?.());
    const ids = laneSessionIds();
    const laneBashSession = laneSession || Boolean(parentSession && ids.has(parentSession));
    if (laneBashSession && sessionId) ids.add(sessionId);
    if (laneBashSession && !laneBashRegistered) {
      const settings = pi.getSettings();
      pi.registerTool(createBashTool(process.cwd(), {
        commandPrefix: settings.shellCommandPrefix,
        shellPath: normalizeShellPath(settings.shellPath),
        spawnHook: (spawn) => {
          const env = { ...spawn.env };
          delete env.PI_CODING_AGENT_DIR;
          delete env.PI_CODING_AGENT_SESSION_DIR;
          return { ...spawn, env };
        },
      }));
      laneBashRegistered = true;
    }
    if (!ctx.hasUI || !laneSession) return;

    const setEditorComponent = ctx.ui.setEditorComponent.bind(ctx.ui);
    const setFooter = ctx.ui.setFooter.bind(ctx.ui);
    const setStatus = ctx.ui.setStatus.bind(ctx.ui);
    const setWidget = ctx.ui.setWidget.bind(ctx.ui);

    // Lane startup needs Pi's complete native input frame. Suppress Powerline
    // and pi-ralph-wiggum's exact registered status/widget name regardless of
    // extension listener order, without changing ordinary interactive Pi.
    ctx.ui.setEditorComponent = () => setEditorComponent(undefined);
    ctx.ui.setFooter = () => setFooter(undefined);
    ctx.ui.setStatus = (name, component) => {
      if (name === RALPH_UI_NAME) {
        setStatus(name, undefined);
        return;
      }
      setStatus(name, component);
    };
    ctx.ui.setWidget = (name, component, options) => {
      if (name.startsWith("powerline-") || name === RALPH_UI_NAME) {
        setWidget(name, undefined);
        return;
      }
      setWidget(name, component, options);
    };

    setEditorComponent(undefined);
    setFooter(undefined);
    setStatus(RALPH_UI_NAME, undefined);
    setWidget(RALPH_UI_NAME, undefined);
    for (const name of POWERLINE_WIDGETS) setWidget(name, undefined);

    // Powerline checks the editor text before opening its delayed welcome
    // overlay. Report a non-empty value to that startup check without writing a
    // visible draft, and restore the native empty result as soon as lane input
    // starts. Existing resumed drafts already block the welcome themselves.
    const getEditorText = ctx.ui.getEditorText.bind(ctx.ui);
    if (!getEditorText()) {
      const guardedGetEditorText = () => getEditorText() || " ";
      let unsubscribe: (() => void) | undefined;
      const restoreEditorText = () => {
        if (ctx.ui.getEditorText === guardedGetEditorText) {
          ctx.ui.getEditorText = getEditorText;
        }
        unsubscribe?.();
      };
      ctx.ui.getEditorText = guardedGetEditorText;
      unsubscribe = ctx.ui.onTerminalInput((data) => {
        if (!isTerminalCellSizeResponse(data)) restoreEditorText();
      });
    }
  });

  pi.on("session_shutdown", (_event, ctx) => {
    const sessionId = ctx.sessionManager?.getSessionId?.();
    if (sessionId) laneSessionIds().delete(sessionId);
  });
}
