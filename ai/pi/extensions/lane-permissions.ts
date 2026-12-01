import { spawnSync } from "node:child_process";
import { closeSync, fstatSync, lstatSync, openSync, readdirSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, isAbsolute, join, relative, resolve } from "node:path";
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
const LANE_MERGE_DENIAL_REASON = "lanes never merge; Tom merges";
const OPAQUE_SHELL_DENIAL_REASON = "opaque shell syntax could hide a merge or push";
const OPAQUE_SHELL_TOKEN = "\0opaque-shell";
const OPAQUE_HEREDOC_TOKEN = "\0opaque-heredoc";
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
  laneBranch?: string;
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

function linkedRepoInfo(cwd: string, allowDetached = false): RepoInfo | undefined {
  try {
    const topLevel = git(cwd, "rev-parse", "--show-toplevel");
    const gitDir = git(cwd, "rev-parse", "--absolute-git-dir");
    const commonDir = git(cwd, "rev-parse", "--git-common-dir");
    const branch = git(cwd, "branch", "--show-current");
    if (!topLevel || !gitDir || !commonDir || (!branch && !allowDetached)) return undefined;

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
      branch: branch ?? "",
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

function simpleWords(command: string, allowHome = false): string[] | undefined {
  const trimmed = command.trim();
  if (
    !trimmed ||
    /[\r\n\v\f\u0085\u00a0\u1680\u180e\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff;&|<>`$\\'"(){}\[\]*?!]/.test(trimmed)
  ) return undefined;
  const words = trimmed.split(/[ \t]+/);
  if (!allowHome && words.some((word) => word.startsWith("~"))) return undefined;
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

function isLaneDenialSession(cwd: unknown, context: LaneAuthorizationContext): boolean {
  if (typeof cwd !== "string" || cwd.length === 0) return false;
  const env = context.env ?? process.env;
  if (
    env.HERDR_ENV !== "1" ||
    !env.HERDR_PANE_ID ||
    !env.HERDR_WORKSPACE_ID
  ) return false;
  if (context.laneBranch) return true;
  try {
    const repo = linkedRepoInfo(cwd, true);
    const expectedLaneBranch = context.laneBranch ?? (
      context.sessionName && LANE_SESSION_NAME.test(context.sessionName)
        ? `lane/${context.sessionName}`
        : undefined
    );
    if (!expectedLaneBranch) return false;
    if (context.laneBranch) return true;
    return Boolean(repo && insideOrEqual(repo.root, realpathSync(cwd)) && repo.branch === expectedLaneBranch);
  } catch {
    return false;
  }
}

type ShellQuote = "single" | "double" | "ansi-single" | undefined;

function ansiShellEscape(source: string, start: number): { text: string; next: number } {
  const char = source[start];
  if (char === "\n") return { text: "", next: start + 1 };
  if (char === "u" || char === "U") {
    const width = char === "u" ? 4 : 8;
    const hex = source.slice(start + 1).match(new RegExp(`^[0-9A-Fa-f]{1,${width}}`))?.[0];
    if (hex) {
      const codePoint = Number.parseInt(hex, 16);
      if (codePoint <= 0x10ffff && !(codePoint >= 0xd800 && codePoint <= 0xdfff)) {
        return { text: String.fromCodePoint(codePoint), next: start + 1 + hex.length };
      }
    }
    return { text: "", next: start + 1 };
  }
  if (char === "x") {
    const hex = source.slice(start + 1).match(/^[0-9A-Fa-f]{1,2}/)?.[0];
    return hex
      ? { text: String.fromCharCode(Number.parseInt(hex, 16)), next: start + 1 + hex.length }
      : { text: "x", next: start + 1 };
  }
  const octal = source.slice(start).match(/^[0-7]{1,3}/)?.[0];
  if (octal) return { text: String.fromCharCode(Number.parseInt(octal, 8)), next: start + octal.length };
  const escapes: Record<string, string> = {
    a: "\u0007",
    b: "\b",
    e: "\u001b",
    E: "\u001b",
    f: "\f",
    n: "\n",
    r: "\r",
    t: "\t",
    v: "\v",
    "\\": "\\",
    "'": "'",
    '"': '"',
  };
  return { text: escapes[char ?? ""] ?? (char ?? ""), next: start + 1 };
}

function unquotedHeredocOffset(line: string): number | undefined {
  let single = false;
  let double = false;
  let wordStarted = false;
  for (let index = 0; index < line.length; index += 1) {
    const char = line[index]!;
    if (char === "\\" && !single) {
      wordStarted = true;
      index += 1;
      continue;
    }
    if (char === "'" && !double) {
      single = !single;
      continue;
    }
    if (char === '"' && !single) {
      double = !double;
      continue;
    }
    if (!single && !double && char === "#" && !wordStarted) return undefined;
    if (!single && !double && ";&|()".includes(char)) wordStarted = false;
    if (!single && !double && char === "<" && line[index + 1] === "<") return index;
    wordStarted = !" \t;&|()".includes(char);
  }
  return undefined;
}

function withoutHeredocBodies(command: string): string {
  const lines = command.match(/.*(?:\r\n|\n|\r|$)/g)?.filter((line) => line.length > 0) ?? [];
  const output: string[] = [];
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!;
    output.push(line);
    const heredocs: Array<{ stripTabs: boolean; delimiter: string; expands: boolean }> = [];
    let cursor = 0;
    while (cursor < line.length) {
      const relativeOffset = unquotedHeredocOffset(line.slice(cursor));
      if (relativeOffset === undefined) break;
      const offset = cursor + relativeOffset;
      const delimiterMatch = line.slice(offset).match(
        /^<<(-?)\s*((?:\\.|'[^']*'|"[^"]*"|[^\s;&|<>()'"]+)+)/,
      );
      if (!delimiterMatch) break;
      const parsedDelimiter = shellTokens(`parse ${delimiterMatch[2]}`)[0]?.[1];
      if (parsedDelimiter === undefined) break;
      heredocs.push({
        stripTabs: delimiterMatch[1] === "-",
        delimiter: parsedDelimiter,
        expands: !/[\\'"]/.test(delimiterMatch[2]),
      });
      cursor = offset + delimiterMatch[0].length;
    }
    for (const { stripTabs, delimiter, expands } of heredocs) {
      const body: string[] = [];
      while (++index < lines.length) {
        const bodyLine = lines[index]!;
        const candidate = bodyLine.replace(/\r?\n$|\r$/, "");
        if ((stripTabs ? candidate.replace(/^\t+/, "") : candidate) === delimiter) break;
        body.push(bodyLine);
      }
      if (expands) {
        const source = body.join("");
        for (let bodyIndex = 0; bodyIndex < source.length; bodyIndex += 1) {
          if (source[bodyIndex] === "$" && source[bodyIndex + 1] === "(") {
            const end = commandSubstitutionEnd(source, bodyIndex + 2);
            if (end !== undefined) {
              output.push(`${source.slice(bodyIndex + 2, end)}\n`);
              bodyIndex = end;
            } else {
              output.push(`${OPAQUE_HEREDOC_TOKEN}\n`);
            }
          } else if (source[bodyIndex] === "`") {
            const end = backtickEnd(source, bodyIndex + 1);
            if (end !== undefined) {
              output.push(`${source.slice(bodyIndex + 1, end)}\n`);
              bodyIndex = end;
            }
          }
        }
      }
    }
  }
  return output.join("");
}

function commandSubstitutionEnd(command: string, start: number): number | undefined {
  let depth = 1;
  let quote: ShellQuote;
  let commandStart = true;
  const caseDepths: number[] = [];
  for (let index = start; index < command.length; index += 1) {
    const char = command[index]!;
    if (quote === "single") {
      if (char === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (char === '"') quote = undefined;
      continue;
    }
    const word = /[A-Za-z_]/.test(char) ? command.slice(index).match(/^[A-Za-z_][A-Za-z0-9_]*/)?.[0] : undefined;
    if (word) {
      if (commandStart && word === "case") caseDepths.push(depth);
      if (commandStart && word === "esac" && caseDepths.at(-1) === depth) caseDepths.pop();
      commandStart = false;
      index += word.length - 1;
      continue;
    }
    if (char === "'" || char === '"') {
      quote = char === "'" ? "single" : "double";
      commandStart = false;
      continue;
    }
    if (char === "\\") {
      index += 1;
      commandStart = false;
      continue;
    }
    if (char === "$" && command[index + 1] === "(") {
      depth += 1;
      index += 1;
      commandStart = false;
      continue;
    }
    if (char === "(") {
      depth += 1;
      commandStart = true;
      continue;
    }
    if (char === ")") {
      if (caseDepths.at(-1) === depth) {
        commandStart = true;
        continue;
      }
      if (--depth === 0) return index;
      commandStart = true;
      continue;
    }
    if (";&|\n".includes(char)) commandStart = true;
    else if (!/\s/.test(char)) commandStart = false;
  }
  return undefined;
}

function backtickEnd(command: string, start: number): number | undefined {
  for (let index = start; index < command.length; index += 1) {
    if (command[index] === "`") return index;
    if (command[index] === "\\") index += 1;
  }
  return undefined;
}

function shellTokens(command: string): string[][] {
  command = withoutHeredocBodies(command);
  const segments: string[][] = [];
  let tokens: string[] = [];
  let word = "";
  let started = false;
  let quote: ShellQuote;
  let ansiTruncated = false;
  const flushWord = () => {
    if (!started) return;
    tokens.push(word);
    word = "";
    started = false;
  };
  const flushSegment = () => {
    flushWord();
    if (tokens.length > 0) segments.push(tokens);
    tokens = [];
  };
  const appendNested = (start: number, end: number) => {
    segments.push(...shellTokens(command.slice(start, end)));
    started = true;
  };

  for (let index = 0; index < command.length; index += 1) {
    const char = command[index]!;
    const next = command[index + 1];
    if (quote === "single") {
      if (char === "'") quote = undefined;
      else {
        started = true;
        word += char;
      }
      continue;
    }
    if (quote === "ansi-single") {
      if (char === "'") {
        quote = undefined;
        ansiTruncated = false;
      } else if (!ansiTruncated && char === "\\") {
        const decoded = ansiShellEscape(command, index + 1);
        started = true;
        ansiTruncated = decoded.text.includes("\0");
        if (!ansiTruncated) word += decoded.text;
        index = decoded.next - 1;
      } else if (!ansiTruncated) {
        started = true;
        word += char;
      }
      continue;
    }
    if (quote === "double") {
      if (char === '"') quote = undefined;
      else if (char === "$" && next === "(") {
        const end = commandSubstitutionEnd(command, index + 2);
        if (end === undefined) segments.push([OPAQUE_SHELL_TOKEN]);
        else {
          appendNested(index + 2, end);
          index = end;
        }
      } else if (char === "`") {
        const end = backtickEnd(command, index + 1);
        if (end !== undefined) {
          appendNested(index + 1, end);
          index = end;
        }
      } else if (char === "\\" && (next === "\n" || next === '"' || next === "\\" || next === "$" || next === "`")) {
        if (next === "\n") index += 1;
        else {
          started = true;
          word += next;
          index += 1;
        }
      } else {
        started = true;
        word += char;
      }
      continue;
    }

    if (char === "'" || (char === "$" && next === "'")) {
      started = true;
      quote = char === "$" ? "ansi-single" : "single";
      if (char === "$") index += 1;
      continue;
    }
    if (char === '"' || (char === "$" && next === '"')) {
      started = true;
      quote = "double";
      if (char === "$") index += 1;
      continue;
    }
    if (char === "`") {
      const end = backtickEnd(command, index + 1);
      if (end !== undefined) {
        appendNested(index + 1, end);
        index = end;
      }
      continue;
    }
    if (char === "\\") {
      if (next === "\n" || next === "\r") {
        index += 1;
        if (next === "\r" && command[index + 1] === "\n") index += 1;
      } else if (next !== undefined) {
        started = true;
        word += next;
        index += 1;
      }
      continue;
    }
    if (char === "#" && !started) {
      while (index < command.length && command[index] !== "\n" && command[index] !== "\r") index += 1;
      flushSegment();
      continue;
    }
    if (char === " " || char === "\t" || char === "\r" || char === "\n") {
      flushWord();
      if (char === "\n" || char === "\r") flushSegment();
      continue;
    }
    if (char === "<" || char === ">") {
      if (/^\d+$/.test(word)) {
        word = "";
        started = false;
      } else flushWord();
      index += 1;
      while (index < command.length && "<>&|".includes(command[index]!)) index += 1;
      while (index < command.length && (command[index] === " " || command[index] === "\t")) index += 1;
      const redirectStart = index;
      let redirectQuote: ShellQuote;
      while (index < command.length) {
        const redirectChar = command[index]!;
        if (redirectQuote === "single") {
          if (redirectChar === "'") redirectQuote = undefined;
        } else if (redirectQuote === "double") {
          if (redirectChar === '"') redirectQuote = undefined;
        } else if (redirectChar === "'" || redirectChar === '"') redirectQuote = redirectChar === "'" ? "single" : "double";
        else if (redirectChar === "\\") index += 1;
        else if (/\s/.test(redirectChar) || ";|&()<>".includes(redirectChar)) break;
        index += 1;
      }
      const operand = command.slice(redirectStart, index);
      if (operand) segments.push(...shellTokens(operand));
      index -= 1;
      continue;
    }
    if (";&|()".includes(char)) {
      flushSegment();
      continue;
    }
    started = true;
    word += char;
  }
  flushSegment();
  return segments;
}

function commandProgram(token: string, basename: string): boolean {
  if (token.replace(/\\/g, "/").split("/").at(-1) === basename) return true;
  const candidates = token.includes("/")
    ? [resolve(token)]
    : (process.env.PATH ?? "").split(delimiter).map((entry) => join(entry, token));
  for (const candidate of candidates) {
    try {
      if (realpathSync(candidate).replace(/\\/g, "/").split("/").at(-1) === basename) return true;
    } catch {
      // A missing PATH candidate cannot be this command.
    }
  }
  return false;
}

function trustedShellProgram(token: string, cwd: string): boolean {
  const trusted = new Set(["/bin/sh", "/usr/bin/sh", "/bin/bash", "/usr/bin/bash"]
    .map((path) => canonicalPath(path)).filter((path): path is string => Boolean(path)));
  const candidates = token.includes("/")
    ? [resolve(cwd, token)]
    : (process.env.PATH ?? "").split(delimiter).map((entry) => resolve(entry || cwd, token));
  for (const candidate of candidates) {
    const canonical = canonicalPath(candidate);
    if (canonical) return trusted.has(canonical);
  }
  return false;
}

function hasUnquotedShellExpansion(command: string): boolean {
  let quote: "single" | "double" | "ansi-single" | undefined;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index]!;
    const next = command[index + 1];
    if (quote === "single") {
      if (char === "'") quote = undefined;
      continue;
    }
    if (quote === "ansi-single") {
      if (char === "\\") index += 1;
      else if (char === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (char === '"') quote = undefined;
      else if (char === "$" || char === "`") return true;
      else if (char === "\\" && (next === '"' || next === "\\" || next === "$" || next === "`" || next === "\n")) index += 1;
      continue;
    }
    if (char === "'") quote = "single";
    else if (char === '"') quote = "double";
    else if (char === "$" && next === "'") {
      quote = "ansi-single";
      index += 1;
    } else if (char === "\\") index += 1;
    else if ("$`*?[]{}~".includes(char)) return true;
  }
  return quote !== undefined;
}

function shellAssignment(token: string): boolean {
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(token);
}

const SHELL_WRAPPER_PROGRAMS = ["command", "exec", "nohup"] as const;
const SHELL_CONTROL_WORDS = new Set(["!", "{", "}", "if", "then", "else", "elif", "do", "while", "until", "for", "case", "fi", "done", "esac"]);
const NESTED_SHELL_PROGRAMS = ["sh", "bash", "zsh", "dash", "ksh"] as const;

function commandMatches(token: string, names: readonly string[]): boolean {
  return names.some((name) => commandProgram(token, name));
}

function leadingCommand(
  tokens: readonly string[],
  cwd: string,
): {
  index: number;
  cwd: string;
  unsafeGitEnvironment: boolean;
  unsafeTraversal: boolean;
} | undefined {
  let index = 0;
  let effectiveCwd = cwd;
  let unsafeGitEnvironment = false;
  for (let wrappers = 0; wrappers < 8; wrappers += 1) {
    while (index < tokens.length && shellAssignment(tokens[index]!)) {
      const name = tokens[index]!.slice(0, tokens[index]!.indexOf("="));
      unsafeGitEnvironment ||= name.startsWith("GIT_") && name !== "GIT_PAGER";
      index += 1;
    }
    const program = tokens[index] ?? "";
    if (commandProgram(program, "env")) {
      index += 1;
      while (index < tokens.length) {
        const token = tokens[index]!;
        if (shellAssignment(token)) {
          const name = token.slice(0, token.indexOf("="));
          unsafeGitEnvironment ||= name.startsWith("GIT_") && name !== "GIT_PAGER";
          index += 1;
        } else if (token === "-" || token === "--ignore-environment" || token === "-i" || token.startsWith("--unset=") || /^-u.+/.test(token)) {
          index += 1;
        } else if (token === "-u" || token === "--unset") index += 2;
        else if (token === "-C" || token === "--chdir") {
          if (tokens[index + 1]) effectiveCwd = resolve(effectiveCwd, tokens[index + 1]!);
          index += 2;
        } else if (token.startsWith("--chdir=")) {
          effectiveCwd = resolve(effectiveCwd, token.slice("--chdir=".length));
          index += 1;
        } else {
          if (token === "--") index += 1;
          break;
        }
      }
      continue;
    }
    if (commandMatches(program, SHELL_WRAPPER_PROGRAMS)) {
      index += 1;
      while (tokens[index]?.startsWith("-")) {
        if (tokens[index] === "-a" || tokens[index] === "--argv0") index += 1;
        index += 1;
      }
      continue;
    }
    if (SHELL_CONTROL_WORDS.has(program)) {
      index += 1;
      continue;
    }
    break;
  }
  const remaining = tokens[index] ?? "";
  return remaining
    ? {
      index,
      cwd: effectiveCwd,
      unsafeGitEnvironment,
      unsafeTraversal: commandProgram(remaining, "env") || commandMatches(remaining, SHELL_WRAPPER_PROGRAMS) || SHELL_CONTROL_WORDS.has(remaining),
    }
    : undefined;
}

type ShellExecution =
  | { kind: "command"; tokens: string[]; cwd: string; unsafeGitEnvironment: boolean }
  | { kind: "opaque"; publicationRelevant: boolean; cwd: string; unsafeGitEnvironment: boolean };

function shellGlobMatches(pattern: string, target: string): boolean {
  if (pattern.length === 0) return target.length === 0;
  if (pattern[0] === "*") return shellGlobMatches(pattern.slice(1), target) ||
    (target.length > 0 && shellGlobMatches(pattern, target.slice(1)));
  if (pattern[0] === "?" || pattern[0] === target[0]) {
    return target.length > 0 && shellGlobMatches(pattern.slice(1), target.slice(1));
  }
  return false;
}

function publicationToken(tokens: readonly string[]): boolean {
  return tokens.some((token) => {
    if (commandProgram(token, "gh") || commandProgram(token, "git")) return true;
    if (!/[?*[{]/.test(token)) return false;
    if (token.includes("[") || token.includes("{")) return true;
    const basename = token.replace(/\\/g, "/").split("/").at(-1)!;
    return shellGlobMatches(basename, "gh") || shellGlobMatches(basename, "git");
  });
}

function publicationText(command: string, depth = 0): boolean {
  if ((command.match(/\$\(/g)?.length ?? 0) > 1) return true;
  if (/(?:^|[^A-Za-z0-9_])(?:gh|git)(?:$|[^A-Za-z0-9_])/.test(command)) return true;
  return shellTokens(command).some((tokens) => publicationToken(tokens) ||
    tokens.some((token) => /[\s'"$`]/.test(token) &&
      (depth >= 16 || publicationText(token, depth + 1))));
}

function executedShellCommands(
  command: string,
  cwd: string,
  depth = 0,
  inheritedUnsafeGitEnvironment = false,
): ShellExecution[] {
  if (depth > 4) return [{
    kind: "opaque",
    publicationRelevant: true,
    cwd,
    unsafeGitEnvironment: inheritedUnsafeGitEnvironment,
  }];
  const commands: ShellExecution[] = [];
  for (const segment of shellTokens(command)) {
    if (segment.includes(OPAQUE_SHELL_TOKEN) || segment.includes(OPAQUE_HEREDOC_TOKEN)) {
      commands.push({
        kind: "opaque",
        publicationRelevant: segment.includes(OPAQUE_HEREDOC_TOKEN) || publicationText(command),
        cwd,
        unsafeGitEnvironment: inheritedUnsafeGitEnvironment,
      });
      continue;
    }
    const leading = leadingCommand(segment, cwd);
    if (!leading) continue;
    const unsafeGitEnvironment = inheritedUnsafeGitEnvironment || leading.unsafeGitEnvironment;
    if (leading.unsafeTraversal) {
      commands.push({
        kind: "opaque",
        publicationRelevant: true,
        cwd: leading.cwd,
        unsafeGitEnvironment,
      });
      continue;
    }
    const tokens = segment.slice(leading.index);
    if (commandMatches(tokens[0] ?? "", NESTED_SHELL_PROGRAMS)) {
      const cOption = tokens.findIndex((token) => token.startsWith("-") && token.includes("c"));
      const nested = cOption >= 0 ? tokens[cOption + 1] : undefined;
      if (nested) commands.push(...executedShellCommands(nested, leading.cwd, depth + 1, unsafeGitEnvironment));
      continue;
    }
    commands.push({ kind: "command", tokens, cwd: leading.cwd, unsafeGitEnvironment });
  }
  return commands;
}

function gitPushInvocation(
  tokens: readonly string[],
  cwd: string,
  fallbackRepo: RepoInfo | undefined,
): {
  args: string[];
  repo: RepoInfo | undefined;
  unsafeImplicit: boolean;
  unsafeRepository: boolean;
} | undefined {
  if (!commandProgram(tokens[0] ?? "", "git")) return undefined;
  let index = 1;
  let selectedCwd = cwd;
  let repo: RepoInfo | undefined;
  try {
    repo = fallbackRepo && insideOrEqual(fallbackRepo.root, realpathSync(cwd))
      ? fallbackRepo
      : linkedRepoInfo(cwd);
  } catch {
    repo = undefined;
  }
  let unsafeImplicit = false;
  let unsafeRepository = false;
  while (index < tokens.length) {
    const token = tokens[index]!;
    if (token === "-C") {
      const directory = tokens[index + 1];
      if (!directory) return undefined;
      selectedCwd = resolve(selectedCwd, directory);
      repo = linkedRepoInfo(selectedCwd);
      index += 2;
      continue;
    }
    if (token.startsWith("-C") && token.length > 2) {
      selectedCwd = resolve(selectedCwd, token.slice(2));
      repo = linkedRepoInfo(selectedCwd);
      index += 1;
      continue;
    }
    if (token === "-c") {
      const config = tokens[index + 1] ?? "";
      unsafeImplicit ||= /^(?:push\.|remote\..*\.(?:push|mirror)(?:$|=)|branch\..*\.merge(?:$|=))/.test(config);
      index += 2;
      continue;
    }
    if (["--namespace", "--exec-path"].includes(token)) {
      index += 2;
      continue;
    }
    if (token === "--config-env") {
      unsafeImplicit = true;
      index += 2;
      continue;
    }
    if (["--git-dir", "--work-tree"].includes(token) || /^(?:--git-dir|--work-tree)=/.test(token)) {
      repo = undefined;
      unsafeRepository = true;
      index += token.includes("=") ? 1 : 2;
      continue;
    }
    if (/^(?:--namespace|--config-env|--exec-path)=/.test(token) || token.startsWith("-")) {
      index += 1;
      continue;
    }
    break;
  }
  return tokens[index] === "push"
    ? { args: tokens.slice(index + 1), repo, unsafeImplicit, unsafeRepository }
    : undefined;
}

function gitReadFirst(read: GitRead): string | undefined {
  return read.state === "value" ? read.lines[0] : undefined;
}

function hasPattern(value: string): boolean {
  return value.includes("*") || value.includes("?") || value.includes("[");
}

function laneDestination(destination: string, laneBranch: string): boolean {
  return destination === laneBranch || destination === `refs/heads/${laneBranch}`;
}

function remotePushPolicy(
  repo: RepoInfo,
  remote: string,
  laneBranch: string,
  sourceRefspec?: string,
): { configured: boolean; escapes: boolean; failed: boolean } {
  const configuredRefspecs = configAll(repo.root, `remote.${remote}.push`);
  if (configuredRefspecs.state === "failed") return { configured: false, escapes: true, failed: true };
  if (configuredRefspecs.state !== "value" || configuredRefspecs.lines.length === 0) {
    return { configured: false, escapes: false, failed: false };
  }
  const requested = sourceRefspec?.replace(/^refs\/heads\//, "");
  const escapes = configuredRefspecs.lines.some((configured) => {
    const normalized = configured.replace(/^\+/, "");
    const source = normalized.includes(":") ? normalized.slice(0, normalized.indexOf(":")) : normalized;
    const sourceName = source.replace(/^refs\/heads\//, "");
    const destination = normalized.includes(":") ? normalized.slice(normalized.indexOf(":") + 1) : normalized;
    if (requested && !(sourceName === requested || hasPattern(source))) return false;
    return hasPattern(destination) || !laneDestination(destination, laneBranch);
  });
  return { configured: true, escapes, failed: false };
}

function pushesAwayFromLaneBranch(
  tokens: readonly string[],
  cwd: string,
  context: LaneAuthorizationContext,
  fallbackRepo: RepoInfo | undefined,
  priorMayChangeState: boolean,
): boolean {
  const invocation = gitPushInvocation(tokens, cwd, fallbackRepo);
  if (!invocation) return false;
  const { args, repo, unsafeImplicit, unsafeRepository } = invocation;
  if (unsafeRepository) return true;

  const operands: string[] = [];
  let selectedRepository: string | undefined;
  let dryRun = false;
  let bulkPush = false;
  let publishTags = repo?.followTags ?? false;
  let recurseSubmodules = repo?.recurseSubmodules ?? false;
  for (let index = 0; index < args.length; index += 1) {
    const token = args[index]!;
    if (token === "--") {
      operands.push(...args.slice(index + 1));
      break;
    }
    if (token === "--dry-run" || token === "-n") dryRun = true;
    else if (token === "--no-dry-run") dryRun = false;
    else if (token === "--all" || token === "--branches" || token === "--mirror" || token === "--tags") bulkPush = true;
    else if (token === "--follow-tags") publishTags = true;
    else if (token === "--no-follow-tags") publishTags = false;
    else if (token === "--no-recurse-submodules") recurseSubmodules = false;
    else if (token === "--recurse-submodules") recurseSubmodules = true;
    else if (token.startsWith("--recurse-submodules=")) recurseSubmodules = token.slice("--recurse-submodules=".length) !== "no";
    else if (token === "--repo") {
      selectedRepository = args[index + 1];
      index += 1;
    } else if (token.startsWith("--repo=")) selectedRepository = token.slice("--repo=".length);
    else if (token === "--receive-pack" || token === "--push-option" || token === "-o") index += 1;
    else if (!token.startsWith("-")) operands.push(token);
  }

  if (dryRun) return false;
  if (bulkPush || publishTags || recurseSubmodules) return true;
  const laneBranch = context.laneBranch ?? (context.sessionName && LANE_SESSION_NAME.test(context.sessionName)
    ? `lane/${context.sessionName}`
    : undefined);
  if (laneBranch && repo?.defaultBranch === laneBranch) return true;
  if (priorMayChangeState || unsafeImplicit) return true;

  const explicitRemote = operands[0] ?? selectedRepository;
  const refspecs = operands.slice(operands.length > 0 ? 1 : 0);
  if (refspecs.length === 0) {
    if (!laneBranch || !repo || repo.branch !== laneBranch) return true;
    const branchPushRemote = configRead(repo.root, `branch.${laneBranch}.pushRemote`);
    const defaultPushRemote = configRead(repo.root, "remote.pushDefault");
    const branchRemote = configRead(repo.root, `branch.${laneBranch}.remote`);
    if ([branchPushRemote, defaultPushRemote, branchRemote].some((read) => read.state === "failed")) return true;
    const effectiveRemote = explicitRemote ??
      gitReadFirst(branchPushRemote) ?? gitReadFirst(defaultPushRemote) ?? gitReadFirst(branchRemote) ?? "origin";
    if (/^[A-Za-z0-9_.-]+$/.test(effectiveRemote)) {
      const mirror = configRead(repo.root, `remote.${effectiveRemote}.mirror`, true);
      if (mirror.state === "failed" || gitReadFirst(mirror) === "true") return true;
      const remotePolicy = remotePushPolicy(repo, effectiveRemote, laneBranch);
      if (remotePolicy.failed || remotePolicy.escapes) return true;
      if (remotePolicy.configured) return false;
    }
    const pushDefault = configRead(repo.root, "push.default");
    if (pushDefault.state === "failed") return true;
    const mode = gitReadFirst(pushDefault) ?? "simple";
    if (mode === "matching" || mode === "nothing") return true;
    if (mode === "simple" && effectiveRemote !== gitReadFirst(branchRemote)) return false;
    if (mode === "simple" || mode === "upstream") {
      const merge = configRead(repo.root, `branch.${laneBranch}.merge`);
      if (merge.state === "failed") return true;
      if (merge.state === "unset" && mode === "simple") {
        const autoSetup = configRead(repo.root, "push.autoSetupRemote", true);
        if (gitReadFirst(autoSetup) === "true") return false;
      }
      return gitReadFirst(merge) !== `refs/heads/${laneBranch}`;
    }
    return mode !== "current";
  }

  for (const token of refspecs) {
    const refspec = token.replace(/^\+/, "");
    if (!refspec.includes(":")) {
      if (repo && laneBranch && explicitRemote && /^[A-Za-z0-9_.-]+$/.test(explicitRemote)) {
        const remotePolicy = remotePushPolicy(repo, explicitRemote, laneBranch, refspec);
        if (remotePolicy.failed || remotePolicy.escapes) return true;
      }
      if (repo && laneBranch && gitReadFirst(configRead(repo.root, "push.default")) === "upstream") {
        const merge = configRead(repo.root, `branch.${laneBranch}.merge`);
        if (merge.state !== "value" || merge.lines[0] !== `refs/heads/${laneBranch}`) return true;
      }
    }
    if (refspec === ":" || hasPattern(refspec)) return true;
    const destination = refspec.includes(":") ? refspec.slice(refspec.indexOf(":") + 1) : refspec;
    if (!laneBranch || !laneDestination(destination, laneBranch)) return true;
  }
  return false;
}

function braceContains(token: string, word: string): boolean {
  return token.startsWith("{") && token.endsWith("}") &&
    token.slice(1, -1).split(",").some((part) => part.replace(/^['"]|['"]$/g, "") === word);
}

function ghPrSubcommand(args: readonly string[]): string | undefined {
  let prIndex = -1;
  for (let index = 0; index < args.length; index += 1) {
    const token = args[index]!;
    if (token === "-R" || token === "--repo" || token === "--hostname") {
      index += 1;
      continue;
    }
    if (token.startsWith("--repo=") || token.startsWith("--hostname=") || token.startsWith("-R=") || token.startsWith("-R") && token.length > 2) continue;
    if (token.startsWith("-")) continue;
    if (token !== "pr" && !braceContains(token, "pr")) return undefined;
    prIndex = index;
    break;
  }
  if (prIndex < 0) return undefined;
  for (let index = prIndex + 1; index < args.length; index += 1) {
    const token = args[index]!;
    if (token === "-R" || token === "--repo") {
      index += 1;
      continue;
    }
    if (token.startsWith("--repo=") || token.startsWith("-R=") || token.startsWith("-R") && token.length > 2) continue;
    if (!token.startsWith("-")) return token === "merge" || braceContains(token, "merge") ? "merge" : token;
  }
  return undefined;
}

const GH_API_OPTIONS_WITH_VALUE = new Set([
  "--input", "--raw-field", "--field", "-f", "-F", "-H", "--header",
  "--hostname", "--cache", "--jq", "-q", "--template", "-t", "--preview", "-p",
]);

function ghApiFacts(args: readonly string[]): {
  endpoint?: string;
  method?: string;
  values: readonly string[];
} {
  const apiIndex = args.indexOf("api");
  if (apiIndex < 0) return { values: [] };
  const values = args.slice(apiIndex + 1);
  let endpoint: string | undefined;
  let method: string | undefined;
  for (let index = 0; index < values.length; index += 1) {
    const token = values[index]!;
    if (token.startsWith("{") && token.endsWith("}")) {
      const alternatives = token.slice(1, -1).split(",");
      const braceEndpoint = alternatives.find((part) => (!part.startsWith("-") && part.includes("/")) || part.includes("graphql"));
      if (!endpoint && braceEndpoint) endpoint = braceEndpoint.replace(/^['"]|['"]$/g, "");
      if (alternatives.some((part) => /^-?[XfF]/.test(part) || part.includes("--method"))) method = "POST";
      if (braceEndpoint || method) continue;
    }
    const compactMethod = token.match(/^-[^-]*X(?:=)?(.+)$/)?.[1] ?? token.match(/\{-X(?:=)?([^,}]+),?\}/)?.[1];
    if (/^(?:-|\{-)/.test(token) && token.includes("{") && /[XfF]/.test(token)) {
      method = "POST";
      continue;
    }
    if (token === "--method" || token === "-X") method = values[++index];
    else if (token.startsWith("--method=")) method = token.slice("--method=".length);
    else if (compactMethod) method = compactMethod;
    else if (/^-[^-]*[fF]./.test(token) || token.includes("{-") && /[fF]/.test(token)) method = "POST";
    else if (GH_API_OPTIONS_WITH_VALUE.has(token)) index += 1;
    else if (/^(?:--input|--raw-field|--field|-f|-F|-H|--header|--hostname|--cache|--jq|--template|--preview)=/.test(token) || token.startsWith("-H") && token.length > 2) {
      continue;
    } else if (!token.startsWith("-") && endpoint === undefined) endpoint = token;
  }
  return { endpoint, method, values };
}

function graphqlHasForbiddenField(source: string): boolean {
  const tokens = graphqlTokens(source);
  if (!tokens) return false;
  return tokens.some((token, index) =>
    token.kind === "name" &&
    (token.text === "mergePullRequest" || token.text === "enablePullRequestAutoMerge") &&
    tokens[index - 1]?.text !== "$" &&
    tokens[index - 1]?.text !== "..." &&
    tokens[index - 1]?.text !== "query" &&
    tokens[index - 1]?.text !== "mutation" &&
    tokens[index - 1]?.text !== "fragment" &&
    tokens[index + 1]?.text !== ":");
}

function graphqlPayloadMayMerge(values: readonly string[]): boolean {
  if (values.some((value) => value.startsWith("{") && value.endsWith("}") && /\b(?:mergePullRequest|enablePullRequestAutoMerge)\b/.test(value))) return true;
  for (let index = 0; index < values.length; index += 1) {
    const token = values[index]!;
    if (token === "--input" || token.startsWith("--input=")) return true;
    let field: string | undefined;
    if (token === "-f" || token === "--raw-field" || token === "-F" || token === "--field") field = values[++index];
    else if (token.startsWith("-f") || token.startsWith("-F")) field = token.slice(2).replace(/^=/, "");
    else if (token.startsWith("--raw-field=") || token.startsWith("--field=")) field = token.slice(token.indexOf("=") + 1);
    if (!field) continue;
    if ((token === "-F" || token === "--field" || token.startsWith("-F") || token.startsWith("--field=")) && field.startsWith("query=@")) return true;
    const separator = field.indexOf("=");
    if (separator >= 1 && field.slice(0, separator) === "query") {
      const value = field.slice(separator + 1);
      if (!value.startsWith("@") && graphqlHasForbiddenField(value)) return true;
    }
  }
  return false;
}

function forbiddenGhMutation(tokens: readonly string[]): boolean {
  if (!commandProgram(tokens[0] ?? "", "gh")) return false;
  const args = tokens.slice(1);
  if (ghPrSubcommand(args) === "merge") return true;
  const { endpoint, method, values } = ghApiFacts(args);
  if (!endpoint) return false;
  let decodedEndpoint = endpoint;
  try {
    decodedEndpoint = decodeURIComponent(endpoint);
  } catch {
    return true;
  }
  const lowerEndpoint = decodedEndpoint.toLowerCase();
  if (method !== undefined && method.toLowerCase() !== "get" && lowerEndpoint.includes("/pulls/") && /\/merge(?:[/?#]|$)/.test(lowerEndpoint)) return true;
  return (lowerEndpoint === "graphql" || /(?:^|\/)graphql(?:[/?#]|$)/.test(lowerEndpoint)) && graphqlPayloadMayMerge(values);
}

const GIT_STATE_READ_COMMANDS = new Set(["status", "diff", "log", "show", "rev-parse", "branch"]);

function mayChangePushState(tokens: readonly string[]): boolean {
  if (tokens[0] === "pwd") return false;
  if (!commandProgram(tokens[0] ?? "", "git")) return true;
  for (let index = 1; index < tokens.length; index += 1) {
    const token = tokens[index]!;
    if (["-C", "-c", "--git-dir", "--work-tree", "--config-env"].includes(token)) {
      index += 1;
      continue;
    }
    if (token.startsWith("-")) continue;
    return !GIT_STATE_READ_COMMANDS.has(token) ||
      (token === "branch" && tokens.slice(index + 1).some((arg) => arg !== "--show-current"));
  }
  return true;
}

function laneForbiddenMutationReason(
  command: string,
  cwd: string,
  context: LaneAuthorizationContext,
): string | undefined {
  const executions = executedShellCommands(command, cwd);
  const hasPublicationCommand = executions.some((execution) =>
    execution.kind === "command"
      ? commandProgram(execution.tokens[0] ?? "", "gh") || commandProgram(execution.tokens[0] ?? "", "git")
      : execution.publicationRelevant);
  if (!hasPublicationCommand || !isLaneDenialSession(cwd, context)) return undefined;

  const repo = linkedRepoInfo(cwd, true);
  const inheritedUnsafeGitEnvironment = inheritedGitEnvironment(context.env ?? process.env) || inheritedGitEnvironment(process.env);
  let priorMayChangeState = false;
  for (const execution of executions) {
    if (execution.kind === "opaque") {
      if (execution.publicationRelevant) return OPAQUE_SHELL_DENIAL_REASON;
      priorMayChangeState = true;
      continue;
    }
    if (
      ((inheritedUnsafeGitEnvironment || execution.unsafeGitEnvironment) && gitPushInvocation(execution.tokens, execution.cwd, repo) !== undefined) ||
      forbiddenGhMutation(execution.tokens) ||
      pushesAwayFromLaneBranch(execution.tokens, execution.cwd, context, repo, priorMayChangeState)
    ) return LANE_MERGE_DENIAL_REASON;
    priorMayChangeState ||= mayChangePushState(execution.tokens);
  }
  return undefined;
}

export function blockLaneForbiddenBash(
  command: string,
  cwd: string,
  context: LaneAuthorizationContext = {},
): { block: true; reason: string } | undefined {
  const reason = laneForbiddenMutationReason(command, cwd, context);
  return reason ? { block: true, reason } : undefined;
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

function githubRepository(url: string): string | undefined {
  const match = url.match(/^(?:https:\/\/github\.com\/|git@github\.com:)([^/]+\/[^/]+?)(?:\.git)?$/);
  return match?.[1]?.toLowerCase();
}

function optionValue(words: readonly string[], ...options: string[]): string | undefined | null {
  let value: string | undefined;
  for (let index = 0; index < words.length; index += 1) {
    const option = words[index]!;
    const exact = options.includes(option);
    const attached = options.find((candidate) => option.startsWith(`${candidate}=`));
    if (!exact && !attached) continue;
    const next = exact ? words[index + 1] : option.slice(attached!.length + 1);
    if (!next || value !== undefined) return null;
    value = next;
    if (exact) index += 1;
  }
  return value;
}

function safeBodyFile(cwd: string, repo: RepoInfo, value: string): boolean {
  if (value === "-") return true;
  const canonical = canonicalPath(resolve(cwd, value));
  return Boolean(canonical && insideOrEqual(repo.root, canonical));
}

function authorizeGhWorkflow(
  words: string[],
  cwd: string,
  repo: RepoInfo,
  boundOriginUrl: string | undefined,
): AuthorizerVerdict {
  if (!GH_PROGRAMS.has(words[0]!) || words[1] !== "pr" || !originIsBound(repo, boundOriginUrl)) {
    return { kind: "defer" };
  }
  const originRepository = githubRepository(boundOriginUrl!);
  if (!originRepository) return { kind: "defer" };
  const action = words[2];
  const args = words.slice(3);
  if (action === "create") {
    const head = optionValue(args, "--head", "-H");
    const repoOption = optionValue(args, "--repo", "-R");
    const base = optionValue(args, "--base", "-B");
    const bodyFile = optionValue(args, "--body-file", "-F");
    if (
      head === null || repoOption === null || base === null || bodyFile === null ||
      head !== repo.branch || repoOption?.toLowerCase().replace(/\.git$/, "") !== originRepository ||
      (bodyFile !== undefined && !safeBodyFile(cwd, repo, bodyFile))
    ) return { kind: "defer" };
    if (base !== undefined && base !== (repo.defaultBranch ?? base)) return { kind: "defer" };
    const valueOptions = new Set([
      "--assignee", "-a", "--base", "-B", "--body", "-b", "--body-file", "-F",
      "--head", "-H", "--label", "-l", "--milestone", "-m", "--project", "-p",
      "--repo", "-R", "--reviewer", "-r", "--title", "-t",
    ]);
    const flags = new Set(["--draft", "-d", "--fill", "-f", "--fill-first", "--fill-verbose", "--no-maintainer-edit"]);
    for (let index = 0; index < args.length; index += 1) {
      const option = args[index]!;
      if (flags.has(option)) continue;
      const assignment = [...valueOptions].find((candidate) => option.startsWith(`${candidate}=`));
      if (assignment) continue;
      if (!valueOptions.has(option)) return { kind: "defer" };
      if (!args[index + 1]) return { kind: "defer" };
      index += 1;
    }
    return { kind: "allow" };
  }
  if (action === "edit") {
    const repoOption = optionValue(args, "--repo", "-R");
    const bodyFile = optionValue(args, "--body-file", "-F");
    if (
      repoOption === null || bodyFile === null ||
      repoOption?.toLowerCase().replace(/\.git$/, "") !== originRepository ||
      (bodyFile !== undefined && !safeBodyFile(cwd, repo, bodyFile))
    ) return { kind: "defer" };
    const valueOptions = new Set([
      "--add-assignee", "--add-label", "--add-project", "--add-reviewer", "--body", "-b",
      "--body-file", "-F", "--base", "-B", "--milestone", "-m", "--remove-assignee",
      "--remove-label", "--remove-project", "--remove-reviewer",
      "--repo", "-R", "--title", "-t",
    ]);
    const flags = new Set(["--remove-milestone"]);
    for (let index = 0; index < args.length; index += 1) {
      const option = args[index]!;
      if (flags.has(option)) continue;
      const assignment = [...valueOptions].find((candidate) => option.startsWith(`${candidate}=`));
      if (assignment) continue;
      if (!valueOptions.has(option) || !args[index + 1]) return { kind: "defer" };
      index += 1;
    }
    return { kind: "allow" };
  }
  return { kind: "defer" };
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
      if (entry.name.toLowerCase() === ".git") return true;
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
    if (operand.split(/[\\/]/).includes("..") || (operand.startsWith("~") && !operand.startsWith("~/"))) {
      return { kind: "defer" };
    }
    try {
      const target = operand === "~" ? homedir() : operand.startsWith("~/")
        ? join(homedir(), operand.slice(2))
        : resolve(cwd, operand);
      const worktreePath = relative(repo.root, target);
      if (
        worktreePath !== "" &&
        inside(repo.root, target) &&
        worktreePath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git")
      ) return { kind: "defer" };
      const stat = lstatSync(target);
      if (stat.isSymbolicLink()) return { kind: "defer" };
      if (stat.isDirectory() && !recursive) return { kind: "defer" };
      if (stat.isDirectory() && recursive && containsGitMetadata(target) !== false) return { kind: "defer" };
      const canonical = realpathSync(target);
      const lexicalInsideWorktree = inside(repo.root, target);
      const canonicalWorktreePath = relative(repo.root, canonical);
      if (
        lexicalInsideWorktree &&
        canonicalWorktreePath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git")
      ) return { kind: "defer" };
      const inWorktree = lexicalInsideWorktree && inside(repo.root, canonical);
      const configuredScratchRoot = resolve(homedir(), "lanes-test");
      const canonicalScratchRoot = canonicalPath(configuredScratchRoot);
      const laneScratchRoot = canonicalScratchRoot === configuredScratchRoot ? canonicalScratchRoot : undefined;
      const scratchRelative = laneScratchRoot ? relative(laneScratchRoot, target) : "";
      const scratchName = scratchRelative.split(/[\\/]/, 1)[0];
      const conventionalScratch = Boolean(
        laneScratchRoot &&
        scratchName &&
        scratchName === context.sessionName &&
        inside(laneScratchRoot, target)
      );
      const conventionalRoot = conventionalScratch ? resolve(laneScratchRoot!, scratchName!) : undefined;
      const conventionalCanonical = conventionalRoot ? realpathSync(conventionalRoot) : undefined;
      const conventionalStats = conventionalRoot ? statSync(conventionalRoot) : undefined;
      const conventionalPath = conventionalRoot ? relative(conventionalRoot, target) : "";
      const conventionalCanonicalPath = conventionalRoot ? relative(conventionalRoot, canonical) : "";
      const inConventionalScratch = Boolean(
        conventionalRoot &&
        conventionalCanonical === conventionalRoot &&
        conventionalStats?.isDirectory() &&
        (typeof process.getuid !== "function" || conventionalStats.uid === process.getuid()) &&
        !conventionalPath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git") &&
        !conventionalCanonicalPath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git") &&
        inside(conventionalRoot, target) &&
        inside(conventionalRoot, canonical)
      );
      const inScratch = inConventionalScratch || [...(registered?.entries() ?? [])].some(([root, grant]) => {
        const lexicalScratchPath = relative(root, target);
        const canonicalScratchPath = relative(root, canonical);
        if (
          !inside(root, target) ||
          !inside(root, canonical) ||
          lexicalScratchPath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git") ||
          canonicalScratchPath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git")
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

function singleShellWords(command: string): string[] | undefined {
  const segments = shellTokens(command);
  return segments.length === 1 ? segments[0] : undefined;
}

function authorizeReadOnlyGh(words: string[]): AuthorizerVerdict {
  if (!GH_PROGRAMS.has(words[0]!)) return { kind: "defer" };
  if (words[1] === "api") {
    if (words[2] === "graphql") return authorizeGraphql(words);
    const mutating = words.slice(2).some((word) =>
      ["-X", "--method", "-f", "-F", "--raw-field", "--field", "--input"].includes(word) ||
      /^-[^-]*[XfF]/.test(word) || word.includes("{-") || word.startsWith("--method=") ||
      word.startsWith("--input=") || word.startsWith("--raw-field=") || word.startsWith("--field=") ||
      /^-[fF]./.test(word)
    );
    return mutating ? { kind: "defer" } : { kind: "allow" };
  }
  const action = `${words[1]} ${words[2]}`;
  return [
    "pr checks", "pr diff", "pr list", "pr status", "pr view",
    "repo list", "repo view",
    "run list", "run view",
    "workflow list", "workflow view",
  ].includes(action) ? { kind: "allow" } : { kind: "defer" };
}

function authorizeReadOnlyWrapper(words: string[], cwd: string, repo: RepoInfo): AuthorizerVerdict {
  if (words.length !== 3 || !trustedShellProgram(words[0]!, cwd) || words[1] !== "-c") {
    return { kind: "defer" };
  }
  const parsedWords = simpleWords(words[2]!);
  const parsed = parsedWords ? stripLiteralEnvironment(parsedWords) : undefined;
  if (!parsed) return { kind: "defer" };
  if (GH_PROGRAMS.has(parsed[0]!)) {
    if (parsed[1] === "api" && parsed[2] === "graphql") {
      const conservative = shellWords(words[2]!);
      const conservativeWords = conservative ? stripLiteralEnvironment(conservative) : undefined;
      return conservativeWords ? authorizeGraphql(conservativeWords) : { kind: "defer" };
    }
    return authorizeReadOnlyGh(parsed);
  }
  return safeReadOnlyChainUnit(words[2]!, cwd, repo) ? { kind: "allow" } : { kind: "defer" };
}

function authorizeInstalledSkillScript(
  words: string[],
  rawCommand: string,
  cwd: string,
  repo: RepoInfo,
): AuthorizerVerdict {
  if (
    words.length < 2 ||
    !trustedShellProgram(words[0]!, cwd) ||
    words[1]!.startsWith("~") ||
    /["'\\]~\//.test(rawCommand)
  ) return { kind: "defer" };
  const scriptPath = words[1]!.startsWith("~/") ? join(homedir(), words[1]!.slice(2)) : resolve(cwd, words[1]!);
  let canonical: string;
  try {
    canonical = realpathSync(scriptPath);
  } catch {
    return { kind: "defer" };
  }
  const packageRoot = resolve(
    process.env.PI_CODING_AGENT_DIR || join(homedir(), ".pi", "agent"),
    "git",
    "github.com",
    "gambtho",
    "gambtho-skills",
  );
  if (!insideOrEqual(packageRoot, canonical) ||
      canonical !== join(packageRoot, "skills", "pr-closeout", "scripts", "pr_snapshot.sh")) {
    return { kind: "defer" };
  }
  const args = words.slice(2);
  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index]!;
    if (["--summary", "--compact", "-h", "--help"].includes(arg)) continue;
    if (arg !== "--repo" || !args[index + 1]) return { kind: "defer" };
    const selected = args[++index]!;
    let selectedCwd: string;
    try {
      selectedCwd = selected === "." ? cwd : realpathSync(resolve(cwd, selected));
    } catch {
      return { kind: "defer" };
    }
    if (selectedCwd !== cwd || selectedCwd !== repo.root) return { kind: "defer" };
  }
  return { kind: "allow" };
}

function baseRemoteRefIsUnshadowed(repo: RepoInfo): boolean {
  if (!repo.defaultBranch) return false;
  const ref = `origin/${repo.defaultBranch}`;
  return git(repo.root, "rev-parse", "--verify", `refs/remotes/${ref}^{commit}`) !== undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/heads/${ref}^{commit}`) === undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/tags/${ref}^{commit}`) === undefined;
}

function authorizeSingleCommand(
  command: string,
  cwd: string,
  context: LaneAuthorizationContext,
  repo: RepoInfo,
): AuthorizerVerdict {
  const quoted = shellWords(command);
  const quotedWords = quoted ? stripLiteralEnvironment(quoted) : undefined;
  if (quotedWords && GH_PROGRAMS.has(quotedWords[0]!) && quotedWords[1] === "api" && quotedWords[2] === "graphql") {
    return authorizeGraphql(quotedWords);
  }
  const shell = hasUnquotedShellExpansion(command) ? undefined : singleShellWords(command);
  if (shell) {
    const simpleShell = simpleWords(command);
    const stripped = simpleShell ? stripLiteralEnvironment(simpleShell) : shell;
    if (stripped && GH_PROGRAMS.has(stripped[0]!)) {
      return authorizeGhWorkflow(stripped, cwd, repo, context.boundOriginUrl);
    }
    if (stripped) {
      const wrapper = authorizeReadOnlyWrapper(stripped, cwd, repo);
      if (wrapper.kind === "allow") return wrapper;
      const script = authorizeInstalledSkillScript(stripped, command, cwd, repo);
      if (script.kind === "allow") return script;
    }
  }
  const parsed = simpleWords(command) ?? (() => {
    const withHome = simpleWords(command, true);
    if (!withHome) return undefined;
    if (RM_PROGRAMS.has(withHome[0]!)) return withHome;
    if (!GIT_PROGRAMS.has(withHome[0]!)) return undefined;
    const remove = withHome.indexOf("rm");
    return remove >= 1 && withHome.slice(0, remove).every((word) => !word.startsWith("~"))
      ? withHome
      : undefined;
  })();
  if (!parsed) return { kind: "defer" };
  const words = stripLiteralEnvironment(parsed);
  if (!words || words.length < 2) return { kind: "defer" };

  if (GIT_PROGRAMS.has(words[0]!)) {
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation || invocation.words[1]?.startsWith("-")) return { kind: "defer" };
    if (invocation.words[1] === "push") return authorizePush(invocation.words, repo, context.boundOriginUrl);
    if (invocation.words[1] === "merge") {
      const args = invocation.words.slice(2);
      return originIsBound(repo, context.boundOriginUrl) && baseRemoteRefIsUnshadowed(repo) &&
        repo.defaultBranch && args.length === 2 && args[0] === "--ff-only" &&
        args[1] === `origin/${repo.defaultBranch}`
        ? { kind: "allow" }
        : { kind: "defer" };
    }
    if (invocation.words[1] === "switch") {
      if (invocation.words.length === 3) {
        const target = invocation.words[2];
        if (
          !repo.defaultBranch ||
          !target ||
          target.startsWith("-") ||
          target.includes("~") ||
          DEFAULT_BRANCHES.has(target) ||
          target === repo.defaultBranch
        ) return { kind: "defer" };
        const branchExists = git(repo.root, "rev-parse", "--verify", `refs/heads/${target}`) !== undefined;
        return branchExists ? { kind: "allow" } : { kind: "defer" };
      }
      const args = invocation.words.slice(2);
      return originIsBound(repo, context.boundOriginUrl) && baseRemoteRefIsUnshadowed(repo) &&
        repo.defaultBranch && args.length === 3 && args[0] === "-C" &&
        args[1] !== repo.defaultBranch && !DEFAULT_BRANCHES.has(args[1]!) &&
        !args[1]!.startsWith("-") && args[2] === `origin/${repo.defaultBranch}` &&
        git(repo.root, "rev-parse", "--verify", `refs/heads/${args[1]}`) === undefined
        ? { kind: "allow" }
        : { kind: "defer" };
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
  const forbiddenReason = laneForbiddenMutationReason(command, cwd, context);
  if (forbiddenReason) return { kind: "deny", reason: forbiddenReason };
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
  const forbiddenReason = laneForbiddenMutationReason(
    context.fullCommand ?? units.join(" && "),
    cwd,
    context,
  );
  if (forbiddenReason) return { kind: "deny", reason: forbiddenReason };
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
    laneBranch: string | undefined;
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
    const linked = linkedRepoInfo(ctx.cwd);
    const sessionName = ctx.sessionManager.getSessionName?.();
    const env: LaneEnvironment = {
      HERDR_ENV: process.env.HERDR_ENV,
      HERDR_PANE_ID: process.env.HERDR_PANE_ID,
      HERDR_WORKSPACE_ID: process.env.HERDR_WORKSPACE_ID,
      ...Object.fromEntries(Object.entries(process.env).filter(([name]) => name.startsWith("GIT_"))),
    };
    const laneBranch = existing?.laneBranch ?? (
      isNamedLaneSession(sessionName, env) && linked?.branch === `lane/${sessionName}`
        ? linked.branch
        : undefined
    );
    sessions.set(sessionId, {
      cwd: ctx.cwd,
      sessionName,
      boundOriginUrl,
      laneBranch,
      env,
    });
  };
  pi.on("session_start", rememberSession);
  pi.on("before_agent_start", rememberSession);

  pi.on("tool_call", (event, ctx) => {
    if (event.toolName !== "bash") return;
    const input = event.input as { command?: unknown } | undefined;
    if (typeof input?.command !== "string") return;
    const sessionId = ctx.sessionManager.getSessionId();
    const session = sessions.get(sessionId);
    return blockLaneForbiddenBash(input.command, ctx.cwd, {
      sessionId,
      sessionName: session?.sessionName ?? ctx.sessionManager.getSessionName?.(),
      env: session?.env,
      laneBranch: session?.laneBranch,
    });
  });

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
                laneBranch: current.laneBranch,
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
                  laneBranch: current.laneBranch,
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
