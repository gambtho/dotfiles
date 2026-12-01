import { execFileSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, delimiter, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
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
  cwd: string;
  hasUI: boolean;
  ui: LaneEditorUi;
  sessionManager?: {
    getSessionName?(): string | undefined;
    getSessionId?(): string;
    getSessionFile?(): string | undefined;
    getSessionDir?(): string;
    getHeader?(): { parentSession?: string } | null;
  };
};

type SessionStartEvent = {
  reason?: "startup" | "reload" | "new" | "resume" | "fork";
  previousSessionFile?: string;
};

type SessionShutdownEvent = {
  reason?: "quit" | "reload" | "new" | "resume" | "fork";
};

type SessionShutdownContext = {
  sessionManager?: {
    getSessionId?(): string;
    getSessionFile?(): string | undefined;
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

type BashOperationOptions = {
  onData(data: Buffer): void;
  signal?: AbortSignal;
  timeout?: number;
  env?: Record<string, string | undefined>;
};

type BashOperations = {
  exec(command: string, cwd: string, options: BashOperationOptions): Promise<{ exitCode: number | null }>;
};

type BashOperationsFactory = (options: { shellPath?: string }) => BashOperations;

type ExtensionApi<Tool> = {
  on(event: "session_start", listener: (event: SessionStartEvent, ctx: SessionStartContext) => void): void;
  on(event: "session_shutdown", listener: (event: SessionShutdownEvent, ctx: SessionShutdownContext) => void): void;
  on(event: "user_bash", listener: () => { operations: BashOperations } | undefined): void;
  registerTool(tool: Tool): void;
  getActiveTools(): string[];
  setActiveTools(names: string[]): void;
  getSettings(): { shellCommandPrefix?: string; shellPath?: string };
};

const LANE_SESSION_IDS = Symbol.for("dotfiles.pi.lane-session-ids");
const LANE_SESSION_TRANSITIONS = Symbol.for("dotfiles.pi.lane-session-transitions");

function laneSessionIds(): Map<string, number> {
  const root = globalThis as unknown as Record<symbol, unknown>;
  const existing = root[LANE_SESSION_IDS];
  if (existing instanceof Map) return existing as Map<string, number>;
  const created = new Map<string, number>();
  root[LANE_SESSION_IDS] = created;
  return created;
}

function laneSessionTransitions(): Map<string, number> {
  const root = globalThis as unknown as Record<symbol, unknown>;
  const existing = root[LANE_SESSION_TRANSITIONS];
  if (existing instanceof Map) return existing as Map<string, number>;
  const created = new Map<string, number>();
  root[LANE_SESSION_TRANSITIONS] = created;
  return created;
}

export function withoutPiDirectoryEnvironment(
  env: Readonly<Record<string, string | undefined>>,
  platform = process.platform,
): Record<string, string | undefined> {
  const cleaned = { ...env };
  if (platform === "win32") {
    for (const name of Object.keys(cleaned)) {
      const key = name.toLowerCase();
      if (key === "pi_coding_agent_dir" || key === "pi_coding_agent_session_dir") {
        delete cleaned[name];
      }
    }
    return cleaned;
  }
  delete cleaned.PI_CODING_AGENT_DIR;
  delete cleaned.PI_CODING_AGENT_SESSION_DIR;
  return cleaned;
}

function normalizeShellPath(input: string | undefined): string | undefined {
  if (!input) return undefined;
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

function laneBranchAlias(cwd: string): string | undefined {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  try {
    const branch = execFileSync("git", ["-C", cwd, "branch", "--show-current"], {
      encoding: "utf8",
      env: { ...env, GIT_PAGER: "cat" },
      timeout: 5_000,
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    return branch.startsWith("lane/") ? branch.slice("lane/".length) : undefined;
  } catch {
    return undefined;
  }
}

function pathKey(path: string, platform = process.platform): string {
  let current = resolve(path);
  const suffix: string[] = [];
  for (;;) {
    try {
      const resolved = realpathSync(current);
      current = join(resolved, ...suffix);
      break;
    } catch {
      const parent = dirname(current);
      if (parent === current) break;
      suffix.unshift(basename(current));
      current = parent;
    }
  }
  return platform === "win32" ? current.toLowerCase() : current;
}

function isInside(root: string, target: string, platform = process.platform): boolean {
  const rootKey = pathKey(root, platform);
  const targetKey = pathKey(target, platform);
  const rel = relative(rootKey, targetKey);
  return rel === "" || (rel !== ".." && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
}

export function sessionDirMatchesAlias(
  sessionDir: string | undefined,
  alias: string,
  configuredAgentDir = normalizeShellPath(process.env.PI_CODING_AGENT_DIR) ?? join(homedir(), ".pi", "agent"),
): boolean {
  if (!sessionDir) return false;
  if (isInside(configuredAgentDir, sessionDir)) return false;
  const normalized = resolve(sessionDir);
  const compare = process.platform === "win32" ? (value: string) => value.toLowerCase() : (value: string) => value;
  const aliasName = compare(alias);
  return compare(basename(normalized)) === "pi-sessions" &&
    compare(basename(dirname(normalized))) === aliasName;
}

function sessionDirLaneAlias(sessionDir: string | undefined): string | undefined {
  if (!sessionDir) return undefined;
  const normalized = resolve(sessionDir);
  const finalName = basename(normalized);
  if (finalName.toLowerCase() !== "pi-sessions") return undefined;
  const candidate = basename(dirname(normalized));
  if (!/^[a-z0-9][a-z0-9-]*-\d+$/i.test(candidate)) return undefined;
  return sessionDirMatchesAlias(sessionDir, candidate) ? candidate : undefined;
}

function laneShellEnvironment(env: Readonly<Record<string, string | undefined>>): Record<string, string | undefined> {
  const withPiBin = { ...env };
  const pathKey = Object.keys(withPiBin).find((name) => name.toLowerCase() === "path") ?? "PATH";
  const path = withPiBin[pathKey] ?? "";
  const agentDir = normalizeShellPath(process.env.PI_CODING_AGENT_DIR) ?? join(homedir(), ".pi", "agent");
  const binDir = join(agentDir, "bin");
  const entries = path.split(delimiter).filter(Boolean);
  withPiBin[pathKey] = entries.includes(binDir) ? path : [binDir, path].filter(Boolean).join(delimiter);
  return withoutPiDirectoryEnvironment(withPiBin);
}

function isTerminalCellSizeResponse(data: string): boolean {
  return data.startsWith("\u001b[6;") && /^6;\d+;\d+t$/.test(data.slice(2));
}

export function laneSessionBackendKey(
  env: Readonly<Record<string, string | undefined>> = process.env,
): string | undefined {
  if (env.REX_BLOCK) return JSON.stringify(["rex", env.REX_BLOCK]);
  if (env.HERDR_ENV === "1" && env.HERDR_WORKSPACE_ID && env.HERDR_PANE_ID) {
    return JSON.stringify(["herdr", env.HERDR_WORKSPACE_ID, env.HERDR_PANE_ID]);
  }
  return undefined;
}

export function isLaneSession(
  name: string | undefined,
  env: Readonly<Record<string, string | undefined>> = process.env,
): boolean {
  return Boolean(laneSessionBackendKey(env)) &&
    typeof name === "string" &&
    /^[a-z0-9][a-z0-9-]*-\d+$/.test(name);
}

export function installLaneNativeEditor<Tool>(
  pi: ExtensionApi<Tool>,
  createBashTool: BashToolFactory<Tool>,
  createBashOperations: BashOperationsFactory,
): void {
  let laneBashRegistered = false;
  let laneUserBashOperations: BashOperations | undefined;
  const ownedIds = new Set<string>();

  pi.on("session_start", (event, ctx) => {
    const sessionId = ctx.sessionManager?.getSessionId?.();
    const sessionFile = ctx.sessionManager?.getSessionFile?.();
    const sessionDir = ctx.sessionManager?.getSessionDir?.();
    const parentSession = ctx.sessionManager?.getHeader?.()?.parentSession;
    const sessionName = ctx.sessionManager?.getSessionName?.();
    const laneSession = isLaneSession(sessionName);
    const branchAlias = laneBranchAlias(ctx.cwd);
    const sessionDirAlias = sessionDirLaneAlias(sessionDir);
    const laneBashRoot = Boolean(sessionFile && (
      (branchAlias && laneSession && branchAlias === sessionName) ||
      (sessionDirAlias && isLaneSession(sessionDirAlias))
    ));
    const ids = laneSessionIds();
    const transitions = laneSessionTransitions();
    const transitionFile = event.reason === "reload"
      ? sessionFile
      : event.previousSessionFile;
    const transitionAllowed = event.reason === "new" || event.reason === "reload" ||
      event.reason === "fork";
    let transitioned = Boolean(
      transitionAllowed && transitionFile && (transitions.get(transitionFile) ?? 0) > 0,
    );
    if (transitioned && transitionFile) {
      const count = transitions.get(transitionFile) ?? 0;
      if (count <= 1) transitions.delete(transitionFile);
      else transitions.set(transitionFile, count - 1);
    }
    const laneBashSession = laneBashRoot ||
      Boolean(transitioned && sessionFile) ||
      Boolean(parentSession && ids.has(parentSession));
    if (laneBashSession && sessionId && !ownedIds.has(sessionId)) {
      ids.set(sessionId, (ids.get(sessionId) ?? 0) + 1);
      ownedIds.add(sessionId);
    }
    if (laneBashSession && !laneBashRegistered) {
      const settings = pi.getSettings();
      const activeTools = pi.getActiveTools();
      const shellPath = normalizeShellPath(settings.shellPath);
      pi.registerTool(createBashTool(process.cwd(), {
        commandPrefix: settings.shellCommandPrefix,
        shellPath,
        spawnHook: (spawn) => ({
          ...spawn,
          env: withoutPiDirectoryEnvironment(spawn.env),
        }),
      }));
      pi.setActiveTools(activeTools);
      const operations = createBashOperations({ shellPath });
      laneUserBashOperations = {
        exec: (command, cwd, options) => operations.exec(command, cwd, {
          ...options,
          env: laneShellEnvironment(options.env ?? process.env),
        }),
      };
      laneBashRegistered = true;
    }
    if (!ctx.hasUI || !(laneSession || laneBashSession)) return;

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

  pi.on("user_bash", () => laneUserBashOperations ? {
    operations: laneUserBashOperations,
  } : undefined);

  pi.on("session_shutdown", (event, ctx) => {
    const sessionId = ctx.sessionManager?.getSessionId?.();
    if (!sessionId) return;
    const ids = laneSessionIds();
    const sessionFile = ctx.sessionManager?.getSessionFile?.();
    const keepTransition = event.reason === "new" || event.reason === "reload" ||
      event.reason === "fork";
    const wasLaneSession = ownedIds.has(sessionId);
    if (keepTransition && wasLaneSession) {
      if (sessionFile) {
        const transitions = laneSessionTransitions();
        transitions.set(sessionFile, (transitions.get(sessionFile) ?? 0) + 1);
      }
    }
    if (ownedIds.delete(sessionId)) {
      const count = ids.get(sessionId) ?? 0;
      if (count <= 1) ids.delete(sessionId);
      else ids.set(sessionId, count - 1);
    }
  });
}
