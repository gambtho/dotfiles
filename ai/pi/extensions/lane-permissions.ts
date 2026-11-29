import { spawnSync } from "node:child_process";
import { closeSync, fstatSync, lstatSync, openSync, readdirSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import type {
  Authorizer,
  AuthorizerVerdict,
  PermissionsReadyEvent,
} from "@gotgenes/pi-permission-system";

const AUTHORIZER_NAME = "lane-owned-operations";
const SIMPLE_TOKEN = /^[A-Za-z0-9_./:+,=@~^-]+$/;
const DEFAULT_BRANCHES = new Set(["main", "master", "trunk"]);
const GIT_PROGRAMS = new Set(["git", "/usr/bin/git", "/bin/git"]);
const ENV_PROGRAMS = new Set(["env", "/usr/bin/env", "/bin/env"]);
const RM_PROGRAMS = new Set(["rm", "/usr/bin/rm", "/bin/rm"]);
const GH_PROGRAMS = new Set(["gh", "/usr/bin/gh", "/bin/gh"]);
const LANE_SESSION_NAME = /^[a-z0-9][a-z0-9-]*-\d+$/;
const SCRATCH_ROOTS_KEY = Symbol.for("@gotgenes/dotfiles:lane-permission-scratch-roots");

type ScratchGrant = {
  references: number;
  device: number;
  inode: number;
  handle: number;
};

function scratchRoots(): Map<string, Map<string, ScratchGrant>> {
  const store = globalThis as Record<symbol, unknown>;
  const existing = store[SCRATCH_ROOTS_KEY] as Map<string, Map<string, ScratchGrant>> | undefined;
  if (existing) return existing;
  const created = new Map<string, Map<string, ScratchGrant>>();
  store[SCRATCH_ROOTS_KEY] = created;
  return created;
}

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

type LaneEnvironment = Readonly<Record<string, string | undefined>>;

export type LaneAuthorizationContext = {
  forwarded?: boolean;
  sessionId?: string;
  sessionName?: string;
  env?: LaneEnvironment;
  boundOriginUrl?: string;
  askingUnitCount?: number;
  fullCommand?: string;
};

type RepoInfo = {
  root: string;
  branch: string;
  defaultBranch: string | undefined;
  followTags: boolean;
  recurseSubmodules: boolean;
  externalStatusHelper: boolean;
  mirrorOrigin: boolean;
  pushConfigReadable: boolean;
};

type GitRead =
  | { state: "value"; lines: string[] }
  | { state: "unset" }
  | { state: "failed" };

function gitProcess(cwd: string, ...args: string[]) {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  return spawnSync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...env, GIT_PAGER: "cat" },
    timeout: 5_000,
  });
}

function git(cwd: string, ...args: string[]): string | undefined {
  const result = gitProcess(cwd, ...args);
  if (result.error || result.status !== 0) return undefined;
  return result.stdout.trim();
}

function gitRead(cwd: string, ...args: string[]): GitRead {
  const result = gitProcess(cwd, ...args);
  if (result.error || result.status === null || result.status > 1) return { state: "failed" };
  if (result.status === 1) return { state: "unset" };
  const text = result.stdout.endsWith("\n") ? result.stdout.slice(0, -1) : result.stdout;
  const normalized = process.platform === "win32" ? text.replaceAll("\r\n", "\n") : text;
  if (normalized.includes("\r") || (normalized.includes("\n") && args[0] !== "config" && args[1] === undefined)) {
    return { state: "failed" };
  }
  return { state: "value", lines: normalized === "" ? [] : normalized.split("\n") };
}

function gitLines(cwd: string, ...args: string[]): string[] | undefined {
  const read = gitRead(cwd, ...args);
  return read.state === "value" ? read.lines : read.state === "unset" ? [] : undefined;
}

function configRead(cwd: string, key: string, bool = false): GitRead {
  return gitRead(cwd, "config", ...(bool ? ["--bool"] : []), "--get", key);
}

function configAll(cwd: string, key: string): GitRead {
  return gitRead(cwd, "config", "--get-all", key);
}

function linkedRepoInfo(cwd: string): RepoInfo | undefined {
  try {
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
    const followTagsRead = configRead(root, "push.followTags", true);
    const recurseSubmodulesRead = configRead(root, "push.recurseSubmodules");
    const submoduleRecurseRead = configRead(root, "submodule.recurse", true);
    const mirrorRead = configRead(root, "remote.origin.mirror", true);
    const fsMonitorRead = configRead(root, "core.fsmonitor");
    const reads = [followTagsRead, recurseSubmodulesRead, submoduleRecurseRead, mirrorRead];
    const pushConfigReadable = reads.every((read) => read.state !== "failed");
    const followTags = followTagsRead.state === "value" && followTagsRead.lines[0] === "true";
    const recurseValue = recurseSubmodulesRead.state === "value" ? recurseSubmodulesRead.lines[0] : undefined;
    const recurseSubmodules =
      recurseValue === "true" ||
      recurseValue === "on-demand" ||
      recurseValue === "check" ||
      recurseValue === "only" ||
      (submoduleRecurseRead.state === "value" && submoduleRecurseRead.lines[0] === "true");
    const externalStatusHelper = fsMonitorRead.state === "failed" ||
      (fsMonitorRead.state === "value" && fsMonitorRead.lines[0] !== "false" && fsMonitorRead.lines[0] !== "0");
    const mirrorOrigin = mirrorRead.state === "value" && mirrorRead.lines[0] === "true";
    return {
      root,
      branch,
      defaultBranch,
      followTags,
      recurseSubmodules,
      externalStatusHelper,
      mirrorOrigin,
      pushConfigReadable,
    };
  } catch {
    return undefined;
  }
}

type GraphqlToken = { kind: "name" | "punct" | "value"; text: string };

function shellWords(command: string): string[] | undefined {
  const words: string[] = [];
  let index = 0;
  while (index < command.length) {
    while (command[index] === " " || command[index] === "\t") index += 1;
    if (index >= command.length) break;
    let word = "";
    let started = false;
    while (index < command.length && command[index] !== " " && command[index] !== "\t") {
      const char = command[index]!;
      if (char === "\n" || char === "\r" || char === ";" || char === "&" || char === "|" || char === "<" || char === ">" || char === "`" || char === "(" || char === ")") return undefined;
      if (char === "'") {
        started = true;
        const end = command.indexOf("'", index + 1);
        if (end < 0) return undefined;
        word += command.slice(index + 1, end);
        index = end + 1;
        continue;
      }
      if (char === '"') {
        started = true;
        index += 1;
        while (index < command.length && command[index] !== '"') {
          const next = command[index]!;
          if (next === "$" || next === "`" || next === "\n" || next === "\r") return undefined;
          if (next === "\\") {
            const escaped = command[index + 1];
            if (escaped === "\\" || escaped === '"' || escaped === "$" || escaped === "`") {
              if (escaped === "$" || escaped === "`") return undefined;
              word += escaped;
              index += 2;
              continue;
            }
            return undefined;
          }
          word += next;
          index += 1;
        }
        if (command[index] !== '"') return undefined;
        index += 1;
        continue;
      }
      if (char === "\\" || char === "$" || char === "#" || "*?[]{}~!".includes(char)) return undefined;
      word += char;
      started = true;
      index += 1;
    }
    if (!started) return undefined;
    words.push(word);
  }
  return words.length > 0 ? words : undefined;
}

function graphqlTokens(source: string): GraphqlToken[] | undefined {
  const tokens: GraphqlToken[] = [];
  let index = 0;
  while (index < source.length) {
    const char = source[index]!;
    if (char === " " || char === "\t" || char === "\n" || char === "\r" || char === "," || char === "\ufeff") {
      index += 1;
      continue;
    }
    if (char === "#") {
      let end = index + 1;
      while (end < source.length && source[end] !== "\n" && source[end] !== "\r") end += 1;
      index = end;
      continue;
    }
    if (source.slice(index, index + 3) === '"""') {
      let end = index + 3;
      while (end < source.length) {
        if (source.slice(end, end + 4) === '\\"""') {
          end += 4;
          continue;
        }
        if (source.slice(end, end + 3) === '"""') break;
        end += 1;
      }
      if (source.slice(end, end + 3) !== '"""') return undefined;
      tokens.push({ kind: "value", text: source.slice(index + 3, end) });
      index = end + 3;
      continue;
    }
    if (char === '"') {
      let text = "";
      index += 1;
      let closed = false;
      while (index < source.length) {
        const current = source[index++]!;
        if (current === '"') {
          closed = true;
          break;
        }
        if (current.charCodeAt(0) < 0x20 || current === "\n" || current === "\r") return undefined;
        if (current !== "\\") {
          text += current;
          continue;
        }
        const escape = source[index++];
        if (escape === "u") {
          const hex = source.slice(index, index + 4);
          if (!/^[0-9A-Fa-f]{4}$/.test(hex)) return undefined;
          const codeUnit = Number.parseInt(hex, 16);
          index += 4;
          if (codeUnit >= 0xd800 && codeUnit <= 0xdbff) {
            const lowEscape = source.slice(index, index + 6).match(/^\\u([0-9A-Fa-f]{4})$/)?.[1];
            const low = lowEscape ? Number.parseInt(lowEscape, 16) : 0;
            if (low < 0xdc00 || low > 0xdfff) return undefined;
            text += String.fromCharCode(codeUnit, low);
            index += 6;
          } else if (codeUnit >= 0xdc00 && codeUnit <= 0xdfff) return undefined;
          else text += String.fromCodePoint(codeUnit);
          continue;
        }
        if (!escape || !['"', "\\", "/", "b", "f", "n", "r", "t"].includes(escape)) return undefined;
        text += escape;
      }
      if (!closed) return undefined;
      tokens.push({ kind: "value", text });
      continue;
    }
    const name = source.slice(index).match(/^[_A-Za-z][_0-9A-Za-z]*/)?.[0];
    if (name) {
      tokens.push({ kind: "name", text: name });
      index += name.length;
      continue;
    }
    const number = source.slice(index).match(/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/)?.[0];
    if (number) {
      index += number.length;
      if (/[_0-9A-Za-z.]/.test(source[index] ?? "")) return undefined;
      tokens.push({ kind: "value", text: number });
      continue;
    }
    if (source.slice(index, index + 3) === "...") {
      tokens.push({ kind: "punct", text: "..." });
      index += 3;
      continue;
    }
    if ("!$&():=@[]{|}".includes(char)) {
      tokens.push({ kind: "punct", text: char });
      index += 1;
      continue;
    }
    return undefined;
  }
  return tokens;
}

class GraphqlDocumentParser {
  private index = 0;
  private operations: string[] = [];
  private anonymous = false;
  private readonly tokens: readonly GraphqlToken[];

  constructor(tokens: readonly GraphqlToken[]) {
    this.tokens = tokens;
  }

  parse(): boolean {
    if (this.tokens.length === 0) return false;
    while (this.index < this.tokens.length) {
      const next = this.tokens[this.index];
      if (next?.kind === "punct" && next.text === "{") {
        if (!this.anonymous && this.operations.length === 0) this.anonymous = true;
        else return false;
        this.operations.push("query");
        this.selectionSet();
      } else if (next?.kind === "name" && ["query", "mutation", "subscription"].includes(next.text)) {
        this.operation();
      } else if (next?.kind === "name" && next.text === "fragment") {
        this.fragment();
      } else return false;
    }
    return this.operations.length > 0 && this.operations.every((operation) => operation === "query");
  }

  private peek(text: string): boolean {
    const token = this.tokens[this.index];
    return token?.kind !== "value" && token?.text === text;
  }

  private take(text?: string): GraphqlToken | undefined {
    const token = this.tokens[this.index];
    if (!token || (text !== undefined && (token.kind === "value" || token.text !== text))) return undefined;
    this.index += 1;
    return token;
  }

  private name(): boolean {
    const token = this.tokens[this.index];
    if (token?.kind !== "name") return false;
    this.index += 1;
    return true;
  }

  private operation(): void {
    const operation = this.take()!.text;
    this.operations.push(operation);
    if (this.anonymous) throw new Error("anonymous query cannot share a document");
    if (this.tokens[this.index]?.kind === "name") this.index += 1;
    this.variableDefinitions();
    this.directives();
    this.selectionSet();
  }

  private fragment(): void {
    this.take("fragment");
    if (!this.name() || this.tokens[this.index - 1]?.text === "on" || !this.take("on") || !this.name()) {
      throw new Error("invalid fragment");
    }
    this.directives();
    this.selectionSet();
  }

  private variableDefinitions(): void {
    if (!this.take("(")) return;
    let count = 0;
    while (!this.take(")")) {
      if (!this.take("$") || !this.name() || !this.take(":")) throw new Error("invalid variable");
      this.typeReference();
      if (this.take("=")) this.value(true);
      this.directives(true);
      count += 1;
    }
    if (count === 0) throw new Error("empty variables");
  }

  private typeReference(): void {
    if (this.take("[")) {
      this.typeReference();
      if (!this.take("]")) throw new Error("invalid list type");
    } else if (!this.name()) throw new Error("invalid type");
    this.take("!");
  }

  private directives(constant = false): void {
    while (this.take("@")) {
      if (!this.name()) throw new Error("invalid directive");
      this.arguments(constant);
    }
  }

  private arguments(constant = false): void {
    if (!this.take("(")) return;
    let count = 0;
    while (!this.take(")")) {
      if (!this.name() || !this.take(":")) throw new Error("invalid argument");
      this.value(constant);
      count += 1;
    }
    if (count === 0) throw new Error("empty arguments");
  }

  private value(constant: boolean): void {
    if (this.tokens[this.index]?.kind === "value") {
      this.index += 1;
      return;
    }
    if (this.take("$")) {
      if (constant || !this.name()) throw new Error("invalid variable value");
      return;
    }
    if (this.take("[")) {
      while (!this.take("]")) this.value(constant);
      return;
    }
    if (this.take("{")) {
      let count = 0;
      while (!this.take("}")) {
        if (!this.name() || !this.take(":")) throw new Error("invalid object value");
        this.value(constant);
        count += 1;
      }
      return;
    }
    if (!this.name()) throw new Error("invalid value");
  }

  private selectionSet(): void {
    if (!this.take("{")) throw new Error("selection set expected");
    let count = 0;
    while (!this.take("}")) {
      if (this.index >= this.tokens.length) throw new Error("unterminated selection set");
      this.selection();
      count += 1;
    }
    if (count === 0) throw new Error("empty selection set");
  }

  private selection(): void {
    if (this.take("...")) {
      if (this.take("on")) {
        if (!this.name()) throw new Error("invalid inline fragment");
        this.directives();
        this.selectionSet();
        return;
      }
      if (this.peek("@")) {
        this.directives();
        this.selectionSet();
        return;
      }
      if (!this.name() || this.tokens[this.index - 1]?.text === "on") throw new Error("invalid fragment spread");
      this.directives();
      return;
    }
    if (!this.name()) throw new Error("field expected");
    if (this.take(":")) {
      if (!this.name()) throw new Error("field alias expected");
    }
    this.arguments();
    this.directives();
    if (this.peek("{")) this.selectionSet();
  }
}

function graphqlDocumentIsReadOnly(source: string): boolean {
  const tokens = graphqlTokens(source);
  if (!tokens) return false;
  try {
    return new GraphqlDocumentParser(tokens).parse();
  } catch {
    return false;
  }
}

function simpleWords(command: string): string[] | undefined {
  const trimmed = command.trim();
  if (!trimmed || /[\r\n;&|<>`$\\'"(){}\[\]*?!]/.test(trimmed)) return undefined;
  const words = trimmed.split(/\s+/);
  if (words.some((word) => word.startsWith("~"))) return undefined;
  return words.every((word) => SIMPLE_TOKEN.test(word)) ? words : undefined;
}

function inside(root: string, target: string): boolean {
  const path = relative(root, target);
  return path !== "" && path !== ".." && !path.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) && !isAbsolute(path);
}

function insideOrEqual(root: string, target: string): boolean {
  return relative(root, target) === "" || inside(root, target);
}

function isNamedLaneSession(name: string | undefined, env: LaneEnvironment): boolean {
  return env.HERDR_ENV === "1" &&
    Boolean(env.HERDR_PANE_ID) &&
    Boolean(env.HERDR_WORKSPACE_ID) &&
    typeof name === "string" &&
    LANE_SESSION_NAME.test(name);
}

function inheritedGitEnvironment(env: LaneEnvironment): boolean {
  return Object.entries(env).some(([name]) => name.startsWith("GIT_") && name !== "GIT_PAGER");
}

function canonicalPath(path: string): string | undefined {
  try {
    return realpathSync(path);
  } catch {
    return undefined;
  }
}

function laneRepo(cwd: unknown, context: LaneAuthorizationContext): RepoInfo | undefined {
  if (typeof cwd !== "string" || cwd.length === 0) return undefined;
  const env = context.env ?? process.env;
  if (
    context.forwarded ||
    !isNamedLaneSession(context.sessionName, env) ||
    inheritedGitEnvironment(env) ||
    inheritedGitEnvironment(process.env)
  ) return undefined;
  try {
    const repo = linkedRepoInfo(cwd);
    if (
      !repo ||
      DEFAULT_BRANCHES.has(repo.branch) ||
      repo.defaultBranch === repo.branch ||
      repo.branch !== `lane/${context.sessionName}` ||
      !insideOrEqual(repo.root, realpathSync(cwd))
    ) return undefined;
    return repo;
  } catch {
    return undefined;
  }
}

function originIsBound(repo: RepoInfo, boundOriginUrl: string | undefined): boolean {
  if (!boundOriginUrl) return false;
  const fetchUrls = gitLines(repo.root, "remote", "get-url", "--all", "origin");
  const pushUrls = gitLines(repo.root, "remote", "get-url", "--push", "--all", "origin");
  return fetchUrls?.length === 1 &&
    pushUrls?.length === 1 &&
    fetchUrls[0] === boundOriginUrl &&
    pushUrls[0] === boundOriginUrl;
}

function authorizePush(words: string[], repo: RepoInfo, boundOriginUrl: string | undefined): AuthorizerVerdict {
  if (
    !repo.defaultBranch ||
    !originIsBound(repo, boundOriginUrl) ||
    !repo.pushConfigReadable ||
    repo.followTags ||
    repo.recurseSubmodules ||
    repo.mirrorOrigin
  ) {
    return { kind: "defer" };
  }

  const args = words.slice(2);
  const branch = repo.branch;
  const safeRefspec = `${branch}:refs/heads/${branch}`;
  const remotePushRead = configAll(repo.root, "remote.origin.push");
  if (remotePushRead.state === "failed") return { kind: "defer" };
  const remotePushRefspec = remotePushRead.state === "value" ? remotePushRead.lines : [];
  if (args.length === 0) {
    const branchRemoteRead = configRead(repo.root, `branch.${branch}.remote`);
    const branchMergeRead = configRead(repo.root, `branch.${branch}.merge`);
    const branchPushRemoteRead = configRead(repo.root, `branch.${branch}.pushRemote`);
    const pushRemoteRead = configRead(repo.root, "remote.pushDefault");
    const pushDefaultRead = configRead(repo.root, "push.default");
    if ([
      branchRemoteRead,
      branchMergeRead,
      branchPushRemoteRead,
      pushRemoteRead,
      pushDefaultRead,
    ].some((read) => read.state === "failed")) return { kind: "defer" };
    const value = (read: GitRead) => read.state === "value" ? read.lines[0] : undefined;
    const pushDefault = value(pushDefaultRead);
    const effectivePushRemote = value(branchPushRemoteRead) ?? value(pushRemoteRead) ?? value(branchRemoteRead);
    if (
      value(branchRemoteRead) !== "origin" ||
      value(branchMergeRead) !== `refs/heads/${branch}` ||
      effectivePushRemote !== "origin" ||
      (pushDefault !== undefined && !["simple", "current", "upstream"].includes(pushDefault)) ||
      remotePushRefspec.length > 0
    ) return { kind: "defer" };
    const upstream = git(repo.root, "rev-parse", "--verify", `refs/remotes/origin/${branch}`);
    return upstream ? { kind: "allow" } : { kind: "defer" };
  }

  let refspec: string | undefined;
  if (args.length === 2 && args[0] === "origin") refspec = args[1];
  if (
    args.length === 3 &&
    (args[0] === "-u" || args[0] === "--set-upstream") &&
    args[1] === "origin"
  ) refspec = args[2];
  if (refspec === safeRefspec) return { kind: "allow" };
  return refspec === branch && remotePushRefspec.length === 0
    ? { kind: "allow" }
    : { kind: "defer" };
}

function scratchIdentityKey(context: LaneAuthorizationContext, repo: RepoInfo): string | undefined {
  const env = context.env ?? process.env;
  if (
    !context.sessionId ||
    !context.sessionName ||
    !env.HERDR_WORKSPACE_ID ||
    !env.HERDR_PANE_ID
  ) return undefined;
  return JSON.stringify([
    context.sessionId,
    context.sessionName,
    env.HERDR_WORKSPACE_ID,
    env.HERDR_PANE_ID,
    repo.root,
  ]);
}

function containsGitMetadata(root: string): boolean | undefined {
  try {
    for (const entry of readdirSync(root, { withFileTypes: true })) {
      if (entry.name === ".git") return true;
      if (entry.isDirectory()) {
        const nested = containsGitMetadata(join(root, entry.name));
        if (nested !== false) return nested;
      }
    }
    return false;
  } catch {
    return undefined;
  }
}

function authorizeRemove(words: string[], cwd: string, repo: RepoInfo, context: LaneAuthorizationContext): AuthorizerVerdict {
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

  const identityKey = scratchIdentityKey(context, repo);
  const registered = identityKey ? scratchRoots().get(identityKey) : undefined;
  for (const operand of operands) {
    if (operand.split(/[\\/]/).includes("..")) return { kind: "defer" };
    try {
      const target = resolve(cwd, operand);
      const worktreePath = relative(repo.root, target);
      if (
        worktreePath !== "" &&
        inside(repo.root, target) &&
        worktreePath.split(/[\\/]/).includes(".git")
      ) return { kind: "defer" };
      const stat = lstatSync(target);
      if (stat.isDirectory() && !recursive) return { kind: "defer" };
      if (stat.isDirectory() && recursive && containsGitMetadata(target) !== false) return { kind: "defer" };
      const canonical = realpathSync(target);
      const lexicalInsideWorktree = inside(repo.root, target);
      const canonicalWorktreePath = relative(repo.root, canonical);
      if (
        lexicalInsideWorktree &&
        canonicalWorktreePath.split(/[\\/]/).includes(".git")
      ) return { kind: "defer" };
      const inWorktree = lexicalInsideWorktree && inside(repo.root, canonical);
      const inScratch = [...(registered?.entries() ?? [])].some(([root, grant]) => {
        const lexicalScratchPath = relative(root, target);
        const canonicalScratchPath = relative(root, canonical);
        if (
          !inside(root, target) ||
          !inside(root, canonical) ||
          lexicalScratchPath.split(/[\\/]/).includes(".git") ||
          canonicalScratchPath.split(/[\\/]/).includes(".git")
        ) return false;
        try {
          const current = statSync(root);
          const held = fstatSync(grant.handle);
          return current.dev === grant.device &&
            current.ino === grant.inode &&
            held.dev === grant.device &&
            held.ino === grant.inode;
        } catch {
          return false;
        }
      });
      if (!inWorktree && !inScratch) return { kind: "defer" };
    } catch {
      return { kind: "defer" };
    }
  }
  return { kind: "allow" };
}

function stripLiteralEnvironment(words: string[]): string[] | undefined {
  const remaining = [...words];
  const assignment = /^([A-Za-z_][A-Za-z0-9_]*)=[A-Za-z0-9_./:+,@~^-]*$/;
  const safeName = (name: string) =>
    name === "CI" ||
    name.startsWith("CI_") ||
    name === "TERM" ||
    name === "NO_COLOR" ||
    name === "FORCE_COLOR" ||
    name === "TZ" ||
    name === "LANG" ||
    name.startsWith("LC_") ||
    name === "PAGER";
  const consumeAssignments = () => {
    let count = 0;
    while (remaining.length > 0) {
      const match = remaining[0]?.match(assignment);
      if (!match || !safeName(match[1]!)) break;
      remaining.shift();
      count += 1;
    }
    return count;
  };

  if (remaining[0] && ENV_PROGRAMS.has(remaining[0])) {
    remaining.shift();
    if (consumeAssignments() === 0) return undefined;
  } else {
    consumeAssignments();
  }
  return remaining.length > 0 && !assignment.test(remaining[0]!) ? remaining : undefined;
}

function parseGitC(words: string[], baseCwd: string, repo: RepoInfo): { words: string[]; cwd: string } | undefined {
  if (!GIT_PROGRAMS.has(words[0]!)) return undefined;
  if (words[1] !== "-C") return { words, cwd: baseCwd };
  if (
    !words[2] ||
    words[2].startsWith("-") ||
    words[2].split(/[\\/]/).includes("..") ||
    words.length < 4
  ) return undefined;
  try {
    const cwd = realpathSync(resolve(baseCwd, words[2]));
    const selectedRepo = linkedRepoInfo(cwd);
    if (
      !insideOrEqual(repo.root, cwd) ||
      !selectedRepo ||
      selectedRepo.root !== repo.root
    ) return undefined;
    return { words: [words[0]!, ...words.slice(3)], cwd };
  } catch {
    return undefined;
  }
}

function safeReadOnlyChainUnit(command: string, cwd: string, repo: RepoInfo): boolean {
  const parsed = simpleWords(command);
  const words = parsed ? stripLiteralEnvironment(parsed) : undefined;
  if (!words) return false;
  if (words.length === 1 && words[0] === "pwd") return true;
  const invocation = GIT_PROGRAMS.has(words[0]!) ? parseGitC(words, cwd, repo) : undefined;
  if (!invocation) return false;
  const args = invocation.words.slice(2);
  if (invocation.words[1] === "status") {
    return !repo.externalStatusHelper &&
      (args.length === 0 || (args.length === 1 && args[0] === "--short"));
  }
  if (invocation.words[1] === "branch") return args.length === 1 && args[0] === "--show-current";
  return invocation.words[1] === "rev-parse" && args.length >= 1 && !args.some((arg) => arg.startsWith("-"));
}

function chainIsConservative(
  fullCommand: string,
  askingUnits: readonly string[],
  cwd: string,
  repo: RepoInfo,
): boolean {
  if (/[^&]&[^&]|\|\||[;\n\r<>|()]/.test(fullCommand)) return false;
  const commands = fullCommand.split("&&").map((unit) => unit.trim());
  if (commands.length === 0 || commands.some((command) => simpleWords(command) === undefined)) return false;
  if (commands.some((command) => {
    const parsed = simpleWords(command);
    const words = parsed ? stripLiteralEnvironment(parsed) : undefined;
    if (words && ["cd", "pushd", "popd"].includes(words[0]!)) return true;
    if (words && RM_PROGRAMS.has(words[0]!) && words.slice(1).some((word) => word === ".git")) return true;
    const invocation = words && GIT_PROGRAMS.has(words[0]!) ? parseGitC(words, cwd, repo) : undefined;
    if (!invocation) return false;
    if (
      invocation.words[1] === "switch" ||
      invocation.words[1] === "checkout" ||
      invocation.words[1] === "remote" ||
      invocation.words[1] === "config"
    ) return true;
    return invocation.words[1] === "branch" &&
      (invocation.words.length !== 3 || invocation.words[2] !== "--show-current");
  })) return false;
  const asking = new Set(askingUnits);
  return askingUnits.every((unit) => commands.includes(unit)) &&
    commands.every((command) => asking.has(command) || safeReadOnlyChainUnit(command, cwd, repo));
}

function authorizeGraphql(words: string[]): AuthorizerVerdict {
  if (!GH_PROGRAMS.has(words[0]!) || words[1] !== "api" || words[2] !== "graphql") return { kind: "defer" };
  let query: string | undefined;
  for (let index = 3; index < words.length; index += 1) {
    const option = words[index]!;
    let field: string | undefined;
    let typed = false;
    if (["-f", "--raw-field", "-F", "--field"].includes(option)) {
      typed = option === "-F" || option === "--field";
      field = words[++index];
    } else if (option.startsWith("--raw-field=") || option.startsWith("--field=")) {
      typed = option.startsWith("--field=");
      field = option.slice(option.indexOf("=") + 1);
    } else if (option.startsWith("-f") && option.length > 2) {
      field = option.slice(2);
    } else if (option.startsWith("-F") && option.length > 2) {
      typed = true;
      field = option.slice(2);
    } else return { kind: "defer" };
    if (!field || !field.includes("=")) return { kind: "defer" };
    const separator = field.indexOf("=");
    const key = field.slice(0, separator);
    const value = field.slice(separator + 1);
    if (!key) return { kind: "defer" };
    // gh expands typed @file and @- values outside the permission pipeline.
    if (typed && value.startsWith("@")) return { kind: "defer" };
    if (key === "query") {
      if (typed || query !== undefined) return { kind: "defer" };
      query = value;
    }
  }
  return query !== undefined && graphqlDocumentIsReadOnly(query) ? { kind: "allow" } : { kind: "defer" };
}

function authorizeSingleCommand(
  command: string,
  cwd: string,
  context: LaneAuthorizationContext,
  repo: RepoInfo,
): AuthorizerVerdict {
  const quoted = shellWords(command);
  const quotedWords = quoted ? stripLiteralEnvironment(quoted) : undefined;
  if (quotedWords && GH_PROGRAMS.has(quotedWords[0]!)) return authorizeGraphql(quotedWords);
  const parsed = simpleWords(command);
  if (!parsed) return { kind: "defer" };
  const words = stripLiteralEnvironment(parsed);
  if (!words || words.length < 2) return { kind: "defer" };

  if (GIT_PROGRAMS.has(words[0]!)) {
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation || invocation.words[1]?.startsWith("-")) return { kind: "defer" };
    if (invocation.words[1] === "push") return authorizePush(invocation.words, repo, context.boundOriginUrl);
    if (invocation.words[1] === "switch" && invocation.words.length === 3) {
      const target = invocation.words[2];
      if (
        !repo.defaultBranch ||
        !target ||
        DEFAULT_BRANCHES.has(target) ||
        target === repo.defaultBranch
      ) return { kind: "defer" };
      const branchExists = git(repo.root, "rev-parse", "--verify", `refs/heads/${target}`) !== undefined;
      return branchExists ? { kind: "allow" } : { kind: "defer" };
    }
    if (invocation.words[1] === "rm") {
      const args = invocation.words.slice(2);
      if (args.some((arg) => arg.startsWith(":"))) return { kind: "defer" };
      return authorizeRemove(["rm", ...args], invocation.cwd, repo, context);
    }
    return { kind: "defer" };
  }
  if (RM_PROGRAMS.has(words[0]!)) {
    return authorizeRemove(words, cwd, repo, context);
  }
  return { kind: "defer" };
}

export type LaneScratchIdentity = {
  sessionId: string;
  sessionName: string;
  workspaceId: string;
  paneId: string;
  repoRoot: string;
};

export function registerLaneScratchRoot(identity: LaneScratchIdentity, root: string): () => void {
  if (
    !LANE_SESSION_NAME.test(identity.sessionName) ||
    !identity.sessionId ||
    !identity.workspaceId ||
    !identity.paneId
  ) throw new Error("scratch roots require an exact named lane session");
  const canonicalRepoRoot = realpathSync(identity.repoRoot);
  const repo = linkedRepoInfo(canonicalRepoRoot);
  if (!repo || repo.root !== canonicalRepoRoot || repo.branch !== `lane/${identity.sessionName}`) {
    throw new Error("scratch registration must bind a linked lane worktree");
  }
  const canonical = realpathSync(root);
  const stat = statSync(root);
  if (!stat.isDirectory()) throw new Error("scratch root must be an existing directory");
  if (canonical === realpathSync("/")) throw new Error("filesystem root cannot be a scratch root");
  if (typeof process.getuid === "function" && stat.uid !== process.getuid()) {
    throw new Error("scratch root must be owned by the lane user");
  }
  const identityKey = JSON.stringify([
    identity.sessionId,
    identity.sessionName,
    identity.workspaceId,
    identity.paneId,
    canonicalRepoRoot,
  ]);
  const store = scratchRoots();
  const roots = store.get(identityKey) ?? new Map<string, ScratchGrant>();
  const existing = roots.get(canonical);
  let acquired: ScratchGrant;
  if (existing && existing.device === stat.dev && existing.inode === stat.ino) {
    existing.references += 1;
    acquired = existing;
  } else {
    const handle = openSync(canonical, "r");
    const held = fstatSync(handle);
    if (
      !held.isDirectory() ||
      held.dev !== stat.dev ||
      held.ino !== stat.ino ||
      (typeof process.getuid === "function" && held.uid !== process.getuid())
    ) {
      closeSync(handle);
      throw new Error("scratch root changed while it was being registered");
    }
    acquired = {
      references: 1,
      device: held.dev,
      inode: held.ino,
      handle,
    };
    roots.set(canonical, acquired);
  }
  store.set(identityKey, roots);
  let disposed = false;
  return () => {
    if (disposed) return;
    disposed = true;
    acquired.references -= 1;
    if (acquired.references === 0) {
      closeSync(acquired.handle);
      if (roots.get(canonical) === acquired) roots.delete(canonical);
    }
    if (roots.size === 0) store.delete(identityKey);
  };
}

export function authorizeLaneBashCommand(
  command: string,
  cwd: string,
  context: LaneAuthorizationContext = {},
): AuthorizerVerdict {
  const repo = laneRepo(cwd, context);
  if (
    !repo ||
    (context.askingUnitCount ?? 1) > 1 ||
    (context.fullCommand !== undefined && context.fullCommand !== command)
  ) return { kind: "defer" };
  const canonicalCwd = canonicalPath(cwd);
  return canonicalCwd ? authorizeSingleCommand(command, canonicalCwd, context, repo) : { kind: "defer" };
}

export function authorizeLaneBashUnits(
  units: readonly string[],
  cwd: string,
  context: LaneAuthorizationContext = {},
): AuthorizerVerdict {
  const repo = laneRepo(cwd, context);
  if (!repo || units.length === 0) return { kind: "defer" };
  const canonicalCwd = canonicalPath(cwd);
  if (!canonicalCwd) return { kind: "defer" };
  const fullCommand = context.fullCommand;
  if (units.length === 1 && (!fullCommand || !fullCommand.includes("&&"))) {
    const verdict = authorizeSingleCommand(fullCommand ?? units[0]!, canonicalCwd, context, repo);
    return verdict.kind === "allow" ? { kind: "allow_units", units: [units[0]!] } : { kind: "defer" };
  }
  if (fullCommand === undefined || !chainIsConservative(fullCommand, units, canonicalCwd, repo)) return { kind: "defer" };
  const allowed: string[] = [];
  for (const unit of units) {
    if (typeof unit !== "string") continue;
    const verdict = authorizeSingleCommand(unit, canonicalCwd, context, repo);
    if (verdict.kind === "allow") allowed.push(unit);
  }
  return allowed.length > 0 ? { kind: "allow_units", units: allowed } : { kind: "defer" };
}

export default function installLanePermissions(pi: ExtensionAPI): void {
  const sessions = new Map<string, {
    cwd: string;
    sessionName: string | undefined;
    env: LaneEnvironment;
    boundOriginUrl: string | undefined;
  }>();
  const registered = new Set<string>();

  const rememberSession = (_event: unknown, ctx: {
    sessionManager: { getSessionId(): string; getSessionName?(): string | undefined };
    cwd: string;
  }) => {
    const sessionId = ctx.sessionManager.getSessionId();
    const existing = sessions.get(sessionId);
    let boundOriginUrl = existing?.boundOriginUrl;
    if (!existing) {
      const repo = linkedRepoInfo(ctx.cwd);
      const fetchUrls = repo ? gitLines(repo.root, "remote", "get-url", "--all", "origin") : undefined;
      boundOriginUrl = fetchUrls?.length === 1 ? fetchUrls[0] : undefined;
    }
    sessions.set(sessionId, {
      cwd: ctx.cwd,
      sessionName: ctx.sessionManager.getSessionName?.(),
      boundOriginUrl,
      env: {
        HERDR_ENV: process.env.HERDR_ENV,
        HERDR_PANE_ID: process.env.HERDR_PANE_ID,
        HERDR_WORKSPACE_ID: process.env.HERDR_WORKSPACE_ID,
        ...Object.fromEntries(Object.entries(process.env).filter(([name]) => name.startsWith("GIT_"))),
      },
    });
  };
  pi.on("session_start", rememberSession);
  pi.on("before_agent_start", rememberSession);

  pi.events.on("permissions:ready", (raw) => {
    const sessionId = (raw as PermissionsReadyEvent | undefined)?.sessionId;
    const session = sessionId ? sessions.get(sessionId) : undefined;
    if (!sessionId || !session || registered.has(sessionId)) return;

    void (async () => {
      try {
        const agentDir = process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent");
        const moduleUrl = pathToFileURL(permissionServiceModulePath(agentDir)).href;
        const loaded = (await import(moduleUrl)) as {
          getPermissionsService(id: string): unknown;
        };
        const permissions = loaded.getPermissionsService(sessionId) as {
          registerAuthorizer(name: string, authorize: Authorizer["authorize"]): () => void;
        } | undefined;
        if (!permissions) return;
        permissions.registerAuthorizer(AUTHORIZER_NAME, async (details, _query, log) => {
          const current = sessions.get(sessionId) ?? session;
          const askingUnits = details.accessIntent?.askingUnits?.map((unit) => unit.command);
          const verdict = askingUnits && askingUnits.length > 0
            ? authorizeLaneBashUnits(askingUnits, current.cwd, {
                forwarded: details.forwarding !== undefined,
                sessionId,
                sessionName: current.sessionName,
                env: current.env,
                boundOriginUrl: current.boundOriginUrl,
                fullCommand: details.payload.evidence.find(
                  (entry) => entry.label === "full command" && typeof entry.text === "string",
                )?.text,
              })
            : authorizeLaneBashCommand(
                details.command ?? details.value ?? details.payload.request.value,
                current.cwd,
                {
                  forwarded: details.forwarding !== undefined,
                  sessionId,
                  sessionName: current.sessionName,
                  env: current.env,
                  boundOriginUrl: current.boundOriginUrl,
                  askingUnitCount: details.accessIntent?.askingUnits?.length ?? 1,
                  fullCommand: details.payload.evidence.find(
                    (entry) => entry.label === "full command" && typeof entry.text === "string",
                  )?.text,
                },
              );
          if (verdict.kind === "allow" || verdict.kind === "allow_units") {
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
