// Registers the lane permission rules with Pi. The rules live in ./lane-permissions/, which is not linked
// into the agent directory: Pi would load each file there as an extension of its own.
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { isLaneSession } from "./lane-native-editor-core.ts";
import {
  gitLines,
  linkedRepoInfo,
  ownLaneBranch,
  validPushBranch,
} from "./lane-permissions/git.ts";
import { blockLaneForbiddenBash } from "./lane-permissions/guard.ts";
import {
  authorizeLaneBashCommand,
  authorizeLaneBashUnits,
  authorizeLanePathAccess,
} from "./lane-permissions/authorize.ts";

export { registerLaneScratchRoot } from "./lane-permissions/own-files.ts";
export {
  authorizeLaneBashCommand,
  authorizeLaneBashUnits,
  authorizeLanePathAccess,
  blockLaneForbiddenBash,
};

const AUTHORIZER_NAME = "lane-owned-operations";

export function permissionServiceModulePath(agentDir) {
  return join(
    resolve(agentDir),
    "npm",
    "node_modules",
    "@gotgenes",
    "pi-permission-system",
    "src",
    "service.ts",
  );
}

function authorizeRequest(details, cwd, context) {
  const intent = details.accessIntent;
  if (["path_read", "path_write"].includes(intent?.surface)) {
    const path = details.path ?? intent.boundaryValue ?? intent.matchValues?.[0];
    return authorizeLanePathAccess(path, intent.surface, cwd, context);
  }
  const fullCommand = details.payload.evidence.find(
    (entry) => entry.label === "full command" && typeof entry.text === "string",
  )?.text;
  const askingUnits = intent?.askingUnits?.map((unit) => unit.command) ?? [];
  if (askingUnits.length > 0)
    return authorizeLaneBashUnits(askingUnits, cwd, { ...context, fullCommand });
  const command = details.command ?? details.value ?? details.payload.request.value;
  return authorizeLaneBashCommand(command, cwd, { ...context, fullCommand });
}

export default function installLanePermissions(pi) {
  const sessions = new Map();
  const registered = new Set();
  const rememberSession = (_event, ctx) => {
    const sessionId = ctx.sessionManager.getSessionId();
    const existing = sessions.get(sessionId);
    let boundOriginUrl = existing?.boundOriginUrl;
    if (!existing) {
      const repo = linkedRepoInfo(ctx.cwd);
      const fetchUrls = repo
        ? gitLines(repo.root, "remote", "get-url", "--all", "origin")
        : undefined;
      boundOriginUrl = fetchUrls?.length === 1 ? fetchUrls[0] : undefined;
    }
    const linked = linkedRepoInfo(ctx.cwd);
    const sessionName = ctx.sessionManager.getSessionName?.();
    const env = {
      REX_BLOCK: process.env.REX_BLOCK,
      VIRTUAL_ENV: process.env.VIRTUAL_ENV,
      UV_PYTHON: process.env.UV_PYTHON,
      UV_SYSTEM_PYTHON: process.env.UV_SYSTEM_PYTHON,
      GH_REPO: process.env.GH_REPO,
      GH_HOST: process.env.GH_HOST,
      PATH: process.env.PATH,
      ...Object.fromEntries(
        Object.entries(process.env).filter(([name]) => name.startsWith("GIT_")),
      ),
    };
    const laneBranch =
      existing?.laneBranch ??
      (isLaneSession(sessionName, env) ? ownLaneBranch(sessionName, linked?.branch) : undefined);
    const pushBranch = existing
      ? existing.pushBranch
      : validPushBranch(process.env.LANE_PUSH_BRANCH, linked);
    sessions.set(sessionId, {
      cwd: ctx.cwd,
      sessionName: sessionName,
      boundOriginUrl: boundOriginUrl,
      laneBranch: laneBranch,
      pushBranch: pushBranch,
      env: env,
    });
  };
  pi.on("session_start", rememberSession);
  pi.on("before_agent_start", rememberSession);
  pi.on("tool_call", (event, ctx) => {
    if (event.toolName !== "bash") return;
    const input = event.input;
    if (typeof input?.command !== "string") return;
    const sessionId = ctx.sessionManager.getSessionId();
    const session = sessions.get(sessionId);
    return blockLaneForbiddenBash(input.command, ctx.cwd, {
      sessionId: sessionId,
      sessionName: session?.sessionName ?? ctx.sessionManager.getSessionName?.(),
      env: session?.env,
      laneBranch: session?.laneBranch,
      pushBranch: session?.pushBranch,
    });
  });
  pi.events.on("permissions:ready", (raw) => {
    const sessionId = raw?.sessionId;
    const session = sessionId ? sessions.get(sessionId) : undefined;
    if (!sessionId || !session || registered.has(sessionId)) return;
    void (async () => {
      try {
        const agentDir = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
        const moduleUrl = pathToFileURL(permissionServiceModulePath(agentDir)).href;
        const loaded = await import(moduleUrl);
        const permissions = loaded.getPermissionsService(sessionId);
        if (!permissions) return;
        permissions.registerAuthorizer(AUTHORIZER_NAME, async (details, _query, log) => {
          const { cwd, ...current } = sessions.get(sessionId) ?? session;
          const matchedRules = new Set();
          const context = {
            ...current,
            sessionId,
            forwarded: details.forwarding !== undefined,
            matchedRules,
          };
          const verdict = authorizeRequest(details, cwd, context);
          if (verdict.kind === "allow" || verdict.kind === "allow_units")
            log.review("lane_permission.authorized", {
              requestId: details.requestId,
              rules: [...matchedRules],
            });
          return verdict;
        });
        registered.add(sessionId);
      } catch (error) {
        console.warn(
          `[lane-permissions] Failed to register the lane authorizer: ${error instanceof Error ? error.message : String(error)}`,
        );
      }
    })();
  });
}
