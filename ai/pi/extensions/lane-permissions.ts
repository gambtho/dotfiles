import { spawnSync } from "node:child_process";
import { lstatSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import type {
  AuthorizerVerdict,
  PermissionsReadyEvent,
} from "@gotgenes/pi-permission-system";

const AUTHORIZER_NAME = "lane-owned-operations";
const SIMPLE_TOKEN = /^[A-Za-z0-9_./:+,@~^-]+$/;
const DEFAULT_BRANCHES = new Set(["main", "master", "trunk"]);
const GIT_PROGRAMS = new Set(["git", "/usr/bin/git", "/bin/git"]);
const RM_PROGRAMS = new Set(["rm", "/usr/bin/rm", "/bin/rm"]);

export function permissionServiceModulePath(agentDir: string): string {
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

type RepoInfo = {
  root: string;
  branch: string;
  defaultBranch: string | undefined;
  followTags: boolean;
  recurseSubmodules: boolean;
};

function git(cwd: string, ...args: string[]): string | undefined {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  const result = spawnSync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...env, GIT_PAGER: "cat" },
    timeout: 5_000,
  });
  if (result.error || result.status !== 0) return undefined;
  return result.stdout.trim();
}

function linkedRepoInfo(cwd: string): RepoInfo | undefined {
  const topLevel = git(cwd, "rev-parse", "--show-toplevel");
  const gitDir = git(cwd, "rev-parse", "--absolute-git-dir");
  const commonDir = git(cwd, "rev-parse", "--git-common-dir");
  const branch = git(cwd, "branch", "--show-current");
  if (!topLevel || !gitDir || !commonDir || !branch) return undefined;

  const root = realpathSync(topLevel);
  const actualGitDir = realpathSync(gitDir);
  const actualCommonDir = realpathSync(resolve(topLevel, commonDir));
  if (actualGitDir === actualCommonDir) return undefined;

  const symbolicDefault = git(
    root,
    "symbolic-ref",
    "--quiet",
    "--short",
    "refs/remotes/origin/HEAD",
  );
  const defaultBranch = symbolicDefault?.replace(/^origin\//, "");
  const followTags = git(root, "config", "--bool", "--get", "push.followTags") === "true";
  const recurseSubmodules =
    git(root, "config", "--get", "push.recurseSubmodules") !== undefined ||
    git(root, "config", "--get", "submodule.recurse") !== undefined;
  return { root, branch, defaultBranch, followTags, recurseSubmodules };
}

function simpleWords(command: string): string[] | undefined {
  const trimmed = command.trim();
  if (!trimmed || /[\r\n;&|<>`$\\'"(){}\[\]*?!]/.test(trimmed)) return undefined;
  const words = trimmed.split(/\s+/);
  if (words.some((word) => word === "~" || word.startsWith("~/"))) return undefined;
  return words.every((word) => SIMPLE_TOKEN.test(word)) ? words : undefined;
}

function inside(root: string, target: string): boolean {
  const path = relative(root, target);
  return path !== "" && path !== ".." && !path.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) && !isAbsolute(path);
}

function authorizePush(words: string[], cwd: string): AuthorizerVerdict {
  const repo = linkedRepoInfo(cwd);
  if (
    !repo ||
    !repo.defaultBranch ||
    DEFAULT_BRANCHES.has(repo.branch) ||
    !repo.branch.startsWith("lane/") ||
    repo.defaultBranch === repo.branch ||
    repo.followTags ||
    repo.recurseSubmodules
  ) return { kind: "defer" };

  const [, , ...args] = words;
  let refspec: string | undefined;
  if (args.length === 2 && args[0] === "origin") refspec = args[1];
  if (
    args.length === 3 &&
    (args[0] === "-u" || args[0] === "--set-upstream") &&
    args[1] === "origin"
  ) refspec = args[2];

  const safeRefspec = `${repo.branch}:refs/heads/${repo.branch}`;
  return refspec === safeRefspec ? { kind: "allow" } : { kind: "defer" };
}

function authorizeRemove(words: string[], cwd: string): AuthorizerVerdict {
  const repo = linkedRepoInfo(cwd);
  if (!repo || !repo.branch.startsWith("lane/")) return { kind: "defer" };

  const operands = words.slice(1);
  let recursive = false;
  while (operands[0]?.startsWith("-")) {
    const options = operands.shift();
    if (options === "--") break;
    if (!options || !/^-(r|R|f|rf|fr|rR|Rf|fR|Rr|rRf|rfR|Rrf|Rfr|frR|fRr)$/.test(options)) {
      return { kind: "defer" };
    }
    recursive ||= /[rR]/.test(options);
  }
  if (operands.length === 0) return { kind: "defer" };

  for (const operand of operands) {
    if (operand.split(/[\\/]/).includes("..")) return { kind: "defer" };
    try {
      const target = resolve(cwd, operand);
      const stat = lstatSync(target);
      if (stat.isDirectory() && !recursive) return { kind: "defer" };
      if (!inside(repo.root, realpathSync(target))) return { kind: "defer" };
    } catch {
      return { kind: "defer" };
    }
  }
  return { kind: "allow" };
}

function authorizeWorktreeGit(words: string[], cwd: string): AuthorizerVerdict {
  const repo = linkedRepoInfo(cwd);
  if (
    !repo ||
    !repo.defaultBranch ||
    DEFAULT_BRANCHES.has(repo.branch) ||
    !repo.branch.startsWith("lane/") ||
    repo.defaultBranch === repo.branch
  ) {
    return { kind: "defer" };
  }

  const [, subcommand, ...args] = words;
  if (subcommand === "switch" || (subcommand === "checkout" && args[0] !== "--")) {
    const plain = args.length === 1;
    const forced = args.length === 2 && (args[0] === "-f" || args[0] === "--force");
    if (!plain && !forced) return { kind: "defer" };
    const target = args.at(-1);
    if (!target || DEFAULT_BRANCHES.has(target) || target === repo.defaultBranch) return { kind: "defer" };
    const branchExists = git(repo.root, "rev-parse", "--verify", `refs/heads/${target}`) !== undefined
      || git(repo.root, "rev-parse", "--verify", `refs/remotes/origin/${target}`) !== undefined;
    return branchExists ? { kind: "allow" } : { kind: "defer" };
  }
  if (subcommand === "restore" && args.length > 0 && args.every((arg) => !arg.startsWith("-"))) return { kind: "allow" };
  if (subcommand === "checkout" && args[0] === "--" && args.slice(1).every((arg) => !arg.startsWith("-"))) return { kind: "allow" };
  if (subcommand === "rm") return authorizeRemove(["rm", ...args], cwd);
  if (subcommand === "reset" && args.length === 2 && args[0] === "--hard") {
    return { kind: "allow" };
  }
  if (subcommand === "commit" && args.includes("--amend")) return { kind: "allow" };
  return { kind: "defer" };
}

export function authorizeLaneBashCommand(
  command: string,
  cwd: string,
  context: { forwarded?: boolean; askingUnitCount?: number; fullCommand?: string } = {},
): AuthorizerVerdict {
  if (
    context.forwarded ||
    Object.keys(process.env).some((name) => name.startsWith("GIT_") && name !== "GIT_PAGER") ||
    (context.askingUnitCount ?? 1) > 1 ||
    (context.fullCommand !== undefined && context.fullCommand !== command)
  ) return { kind: "defer" };
  const words = simpleWords(command);
  if (!words || words.length < 2) return { kind: "defer" };
  if (GIT_PROGRAMS.has(words[0]!) && words[1] === "push") return authorizePush(words, cwd);
  if (GIT_PROGRAMS.has(words[0]!)) return authorizeWorktreeGit(words, cwd);
  if (RM_PROGRAMS.has(words[0]!)) return authorizeRemove(words, cwd);
  return { kind: "defer" };
}

export default function installLanePermissions(pi: ExtensionAPI): void {
  const cwdBySession = new Map<string, string>();
  const registered = new Set<string>();

  const rememberCwd = (_event: unknown, ctx: { sessionManager: { getSessionId(): string }; cwd: string }) => {
    cwdBySession.set(ctx.sessionManager.getSessionId(), ctx.cwd);
  };
  pi.on("session_start", rememberCwd);
  pi.on("before_agent_start", rememberCwd);

  pi.events.on("permissions:ready", (raw) => {
    const sessionId = (raw as PermissionsReadyEvent | undefined)?.sessionId;
    const cwd = sessionId ? cwdBySession.get(sessionId) : undefined;
    if (!sessionId || !cwd || registered.has(sessionId)) return;

    void (async () => {
      try {
        const agentDir = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
        const moduleUrl = pathToFileURL(permissionServiceModulePath(agentDir)).href;
        const loaded = (await import(moduleUrl)) as {
          getPermissionsService(id: string): unknown;
        };
        const permissions = loaded.getPermissionsService(sessionId) as {
          registerAuthorizer(name: string, authorize: unknown): () => void;
        } | undefined;
        if (!permissions) return;
        permissions.registerAuthorizer(AUTHORIZER_NAME, async (details, _query, log) => {
          const command = details.command ?? details.value ?? details.payload.request.value;
          const currentCwd = cwdBySession.get(sessionId) ?? cwd;
          const verdict = authorizeLaneBashCommand(command, currentCwd, {
            forwarded: details.forwarding !== undefined,
            askingUnitCount: details.accessIntent?.askingUnits?.length ?? 1,
            fullCommand: details.payload.evidence.find(
              (entry) => entry.label === "full command" && typeof entry.text === "string",
            )?.text,
          });
          if (verdict.kind === "allow") {
            log.review("lane_permission.authorized", { requestId: details.requestId });
          }
          return verdict;
        });
        registered.add(sessionId);
      } catch (error) {
        console.warn(
          `[lane-permissions] Failed to register the lane authorizer: ${
            error instanceof Error ? error.message : String(error)
          }`,
        );
      }
    })();
  });
}
