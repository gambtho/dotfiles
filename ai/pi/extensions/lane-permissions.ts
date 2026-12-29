import { spawnSync } from "node:child_process";
import {
  accessSync,
  closeSync,
  constants,
  fstatSync,
  lstatSync,
  openSync,
  readSync,
  readdirSync,
  realpathSync,
  statSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { delimiter, isAbsolute, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { isLaneSession, laneSessionBackendKey } from "./lane-native-editor-core.ts";
const AUTHORIZER_NAME = "lane-owned-operations";
const SIMPLE_TOKEN = /^[A-Za-z0-9_./:+,=@~^-]+$/;
const LANE_SESSION_NAME = /^[a-z0-9][a-z0-9-]*-\d+$/;
const LANE_CREATION_SUFFIX = /^[0-9a-f]{32}$/;
const DEFAULT_BRANCHES = new Set(["main", "master", "trunk"]);
const LANE_MERGE_DENIAL_REASON = "lanes never merge; Tom merges";
const LANE_PUSH_DENIAL_REASON =
  "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead";
const CHAINED_PUSH_DENIAL_REASON =
  "run `git push` as its own command; an earlier command in this line could change what is pushed";
const OPAQUE_SHELL_DENIAL_REASON = "opaque shell syntax could hide a merge or push";
const OPAQUE_SHELL_TOKEN = "\0opaque-shell";
const OPAQUE_HEREDOC_TOKEN = "\0opaque-heredoc";
const OUTPUT_REDIRECT_TOKEN = "\0output-redirect";
const SCRATCH_ROOTS_KEY = Symbol.for("@gotgenes/dotfiles:lane-permission-scratch-roots");
const GIT_PROGRAMS = new Set(["git", "/usr/bin/git", "/bin/git"]);
const GH_PROGRAMS = new Set(["gh", "/usr/bin/gh", "/bin/gh"]);
const RM_PROGRAMS = new Set(["rm", "/usr/bin/rm", "/bin/rm"]);
const ENV_PROGRAMS = new Set(["env", "/usr/bin/env", "/bin/env"]);
const SHELL_WRAPPER_PROGRAMS = ["command", "builtin", "exec", "nohup"];
const SHELL_CONTROL_WORDS = new Set([
  "!",
  "{",
  "}",
  "if",
  "then",
  "else",
  "elif",
  "do",
  "while",
  "until",
  "for",
  "case",
  "fi",
  "done",
  "esac",
]);
const NESTED_SHELL_PROGRAMS = ["sh", "bash", "zsh", "dash", "ksh"];
function scratchRoots() {
  const store = globalThis;
  const existing = store[SCRATCH_ROOTS_KEY];
  if (existing) return existing;
  const created = new Map();
  store[SCRATCH_ROOTS_KEY] = created;
  return created;
}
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
function canonicalPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return undefined;
  }
}
function inside(root, target) {
  const path = relative(root, target);
  return (
    path !== "" &&
    path !== ".." &&
    !path.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) &&
    !isAbsolute(path)
  );
}
function insideOrEqual(root, target) {
  return relative(root, target) === "" || inside(root, target);
}
function inheritedGitEnvironment(env) {
  return Object.entries(env).some(([name]) => name.startsWith("GIT_") && name !== "GIT_PAGER");
}
function gitProcess(cwd, ...args) {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  return spawnSync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...env, GIT_PAGER: "cat" },
    timeout: 5e3,
  });
}
function git(cwd, ...args) {
  const result = gitProcess(cwd, ...args);
  return result.error || result.status !== 0 ? undefined : result.stdout.trim();
}
function gitRead(cwd, ...args) {
  const result = gitProcess(cwd, ...args);
  if (result.error || result.status === null || result.status > 1) return { state: "failed" };
  if (result.status === 1)
    return {
      state: "unset",
    };
  const text = result.stdout.endsWith("\n") ? result.stdout.slice(0, -1) : result.stdout;
  const normalized = process.platform === "win32" ? text.replaceAll("\r\n", "\n") : text;
  if (
    normalized.includes("\r") ||
    (normalized.includes("\n") && args[0] !== "config" && args[1] === undefined)
  )
    return { state: "failed" };
  return {
    state: "value",
    lines: normalized === "" ? [] : normalized.split("\n"),
  };
}
function gitLines(cwd, ...args) {
  const read = gitRead(cwd, ...args);
  return read.state === "value" ? read.lines : read.state === "unset" ? [] : undefined;
}
function configRead(cwd, key, bool = false) {
  return gitRead(cwd, "config", ...(bool ? ["--bool"] : []), "--get", key);
}
function configAll(cwd, key) {
  return gitRead(cwd, "config", "--get-all", key);
}
function gitReadFirst(read) {
  return read.state === "value" ? read.lines[0] : undefined;
}
function linkedRepoInfo(cwd, allowDetached = false) {
  try {
    const topLevel = git(cwd, "rev-parse", "--show-toplevel");
    const gitDir = git(cwd, "rev-parse", "--absolute-git-dir");
    const commonDir = git(cwd, "rev-parse", "--git-common-dir");
    const branch = git(cwd, "branch", "--show-current");
    if (!topLevel || !gitDir || !commonDir || (!branch && !allowDetached)) return undefined;
    const root = realpathSync(topLevel),
      actualGitDir = realpathSync(gitDir),
      actualCommonDir = realpathSync(resolve(topLevel, commonDir));
    if (actualGitDir === actualCommonDir) return undefined;
    const defaultBranch = git(
      root,
      "symbolic-ref",
      "--quiet",
      "--short",
      "refs/remotes/origin/HEAD",
    )?.replace(/^origin\//, "");
    const followTagsRead = configRead(root, "push.followTags", true);
    const recurseRead = configRead(root, "push.recurseSubmodules");
    const recurseFallbackRead = configRead(root, "submodule.recurse", true);
    const mirrorRead = configRead(root, "remote.origin.mirror", true);
    const fsMonitorRead = configRead(root, "core.fsmonitor");
    const pushConfigReadable = [followTagsRead, recurseRead, recurseFallbackRead, mirrorRead].every(
      (read) => read.state !== "failed",
    );
    const recurseValue = recurseRead.state === "value" ? recurseRead.lines[0] : undefined;
    return {
      root: root,
      branch: branch ?? "",
      defaultBranch: defaultBranch,
      followTags: followTagsRead.state === "value" && followTagsRead.lines[0] === "true",
      recurseSubmodules:
        recurseValue === "true" ||
        recurseValue === "on-demand" ||
        recurseValue === "check" ||
        recurseValue === "only" ||
        (recurseFallbackRead.state === "value" && recurseFallbackRead.lines[0] === "true"),
      externalStatusHelper:
        fsMonitorRead.state === "failed" ||
        (fsMonitorRead.state === "value" &&
          fsMonitorRead.lines[0] !== "false" &&
          fsMonitorRead.lines[0] !== "0"),
      mirrorOrigin: mirrorRead.state === "value" && mirrorRead.lines[0] === "true",
      pushConfigReadable: pushConfigReadable,
    };
  } catch {
    return undefined;
  }
}
function shellWords(command) {
  const words = [];
  let index = 0;
  while (index < command.length) {
    while (command[index] === " " || command[index] === "\t") index += 1;
    if (index >= command.length) break;
    let word = "",
      started = false;
    while (index < command.length && command[index] !== " " && command[index] !== "\t") {
      const char = command[index];
      if (char === "\n" || char === "\r" || ";&|<>`()".includes(char)) return undefined;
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
          const next = command[index];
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
      if (char === "\\" || char === "$" || char === "#" || "*?[]{}~!".includes(char))
        return undefined;
      word += char;
      started = true;
      index += 1;
    }
    if (!started) return undefined;
    words.push(word);
  }
  return words.length > 0 ? words : undefined;
}
function graphqlTokens(source) {
  const tokens = [];
  for (let i = 0; i < source.length; ) {
    const ch = source[i];
    if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r" || ch === "," || ch === "\ufeff") {
      i += 1;
      continue;
    }
    if (ch === "#") {
      while (i < source.length && source[i] !== "\n" && source[i] !== "\r") i += 1;
      continue;
    }
    if (ch.charCodeAt(0) < 32 && ch !== "\t" && ch !== "\n" && ch !== "\r") return undefined;
    if (source.slice(i, i + 3) === '"""') {
      let end = i + 3;
      while (end < source.length) {
        if (source.slice(end, end + 4) === '\\"""') {
          end += 4;
          continue;
        }
        if (source.slice(end, end + 3) === '"""') break;
        end += 1;
      }
      if (source.slice(end, end + 3) !== '"""') return undefined;
      tokens.push({ kind: "value", text: source.slice(i + 3, end) });
      i = end + 3;
      continue;
    }
    if (ch === '"') {
      let text = "";
      i += 1;
      while (i < source.length) {
        const current = source[i++];
        if (current === '"') break;
        if (current === "\n" || current === "\r" || current.charCodeAt(0) < 32) return undefined;
        const code = current.charCodeAt(0);
        if (code >= 55296 && code <= 56319) {
          const low = source.charCodeAt(i);
          if (low < 56320 || low > 57343) return undefined;
          text += current + source[i++];
          continue;
        }
        if (code >= 56320 && code <= 57343) return undefined;
        if (current !== "\\") {
          text += current;
          continue;
        }
        const esc = source[i++];
        if (!esc) return undefined;
        if (esc === "u") {
          if (source[i] === "{") {
            const close = source.indexOf("}", i + 1);
            const hex = close < 0 ? "" : source.slice(i + 1, close);
            if (!/^[0-9A-Fa-f]{1,6}$/.test(hex)) return undefined;
            const unit = Number.parseInt(hex, 16);
            if (unit > 0x10ffff || (unit >= 0xd800 && unit <= 0xdfff)) return undefined;
            i = close + 1;
            text += String.fromCodePoint(unit);
            continue;
          }
          const hex = source.slice(i, i + 4);
          if (!/^[0-9A-Fa-f]{4}$/.test(hex)) return undefined;
          const unit = Number.parseInt(hex, 16);
          i += 4;
          if (unit >= 55296 && unit <= 56319) {
            const lowEsc = source.slice(i, i + 6).match(/^\\u([0-9A-Fa-f]{4})$/)?.[1];
            const low = lowEsc ? Number.parseInt(lowEsc, 16) : -1;
            if (low < 56320 || low > 57343) return undefined;
            i += 6;
            text += String.fromCharCode(unit, low);
            continue;
          }
          if (unit >= 56320 && unit <= 57343) return undefined;
          text += String.fromCodePoint(unit);
          continue;
        }
        if (!['"', "\\", "/", "b", "f", "n", "r", "t"].includes(esc)) return undefined;
        text += esc;
      }
      if (source[i - 1] !== '"') return undefined;
      tokens.push({ kind: "value", text: text });
      continue;
    }
    const name = source.slice(i).match(/^[_A-Za-z][_0-9A-Za-z]*/)?.[0];
    if (name) {
      tokens.push({
        kind: "name",
        text: name,
      });
      i += name.length;
      continue;
    }
    const number = source
      .slice(i)
      .match(/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/)?.[0];
    if (number) {
      i += number.length;
      if (/[_0-9A-Za-z.]/.test(source[i] ?? "")) return undefined;
      tokens.push({ kind: "value", text: number });
      continue;
    }
    if (source.slice(i, i + 3) === "...") {
      tokens.push({ kind: "punct", text: "..." });
      i += 3;
      continue;
    }
    if ("!$&():=@[]{|}".includes(ch)) {
      tokens.push({ kind: "punct", text: ch });
      i += 1;
      continue;
    }
    return undefined;
  }
  return tokens;
}
function graphqlDocumentIsReadOnly(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens.length === 0) return false;
  let i = 0;
  let opCount = 0;
  let hasAnonymous = false;
  let nesting = 0;
  const nested = (parser) => {
    if (++nesting > 128) return false;
    try {
      return parser();
    } finally {
      nesting -= 1;
    }
  };
  const peek = (text) => tokens[i]?.kind !== "value" && tokens[i]?.text === text;
  const take = (text) => {
    const token = tokens[i];
    if (!token || (text !== undefined && (token.kind === "value" || token.text !== text)))
      return undefined;
    i += 1;
    return token;
  };
  const takeName = () => {
    const token = tokens[i];
    if (token?.kind !== "name") return undefined;
    i += 1;
    return token.text;
  };
  const typeReference = () => {
    if (take("["))
      return nested(() => {
        if (!typeReference() || !take("]")) return false;
        take("!");
        return true;
      });
    if (!takeName()) return false;
    take("!");
    return true;
  };
  const value = (constant) => {
    if (tokens[i]?.kind === "value") {
      i += 1;
      return true;
    }
    if (take("$")) return !constant && Boolean(takeName());
    if (take("["))
      return nested(() => {
        while (!take("]")) if (!value(constant)) return false;
        return true;
      });
    if (take("{"))
      return nested(() => {
        while (!take("}")) if (!takeName() || !take(":") || !value(constant)) return false;
        return true;
      });
    return Boolean(takeName());
  };
  const argumentsList = (constant) => {
    if (!take("(")) return true;
    let count = 0;
    while (!take(")")) {
      if (!takeName() || !take(":") || !value(constant)) return false;
      count += 1;
    }
    return count > 0;
  };
  const directives = (constant) => {
    while (take("@")) if (!takeName() || !argumentsList(constant)) return false;
    return true;
  };
  const variableDefinitions = () => {
    if (!take("(")) return true;
    let count = 0;
    while (!take(")")) {
      if (!take("$") || !takeName() || !take(":") || !typeReference()) return false;
      if (take("=") && !value(true)) return false;
      if (!directives(true)) return false;
      count += 1;
    }
    return count > 0;
  };
  const selection = () => {
    if (take("...")) {
      if (take("on")) return Boolean(takeName()) && directives(false) && selectionSet();
      if (peek("@")) return directives(false) && selectionSet();
      const spread = takeName();
      return Boolean(spread && spread !== "on" && directives(false));
    }
    if (!takeName()) return false;
    if (take(":")) if (!takeName()) return false;
    return argumentsList(false) && directives(false) && (!peek("{") || selectionSet());
  };
  const selectionSet = () => {
    if (!take("{")) return false;
    return nested(() => {
      let count = 0;
      while (!take("}")) {
        if (i >= tokens.length || !selection()) return false;
        count += 1;
      }
      return count > 0;
    });
  };
  while (i < tokens.length) {
    if (peek("{")) {
      if (opCount > 0 || hasAnonymous) return false;
      hasAnonymous = true;
      opCount += 1;
      if (!selectionSet()) return false;
      continue;
    }
    const head = takeName();
    if (!head) return false;
    if (head === "mutation" || head === "subscription") return false;
    if (head === "query") {
      if (hasAnonymous) return false;
      opCount += 1;
      if (tokens[i]?.kind === "name") i += 1;
      if (!variableDefinitions() || !directives(false) || !selectionSet()) return false;
      continue;
    }
    if (head === "fragment") {
      const name = takeName();
      if (
        !name ||
        name === "on" ||
        !take("on") ||
        !takeName() ||
        !directives(false) ||
        !selectionSet()
      )
        return false;
      continue;
    }
    return false;
  }
  return opCount > 0;
}
function simpleWords(command, allowHome = false) {
  const trimmed = command.trim();
  if (
    !trimmed ||
    /[\r\n\v\f\u0085\u00a0\u1680\u180e\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff;&|<>`$\\'"(){}\[\]*?!]/.test(
      trimmed,
    )
  )
    return undefined;
  const words = trimmed.split(/[ \t]+/);
  if (!allowHome && words.some((word) => word.startsWith("~"))) return undefined;
  return words.every((word) => SIMPLE_TOKEN.test(word)) ? words : undefined;
}
function ownLaneBranch(sessionName, branch) {
  if (!sessionName || !LANE_SESSION_NAME.test(sessionName) || !branch) return undefined;
  const legacy = `lane/${sessionName}`;
  if (branch === legacy) return branch;
  return branch.startsWith(`${legacy}-`) &&
    LANE_CREATION_SUFFIX.test(branch.slice(legacy.length + 1))
    ? branch
    : undefined;
}
function isLaneDenialSession(cwd, context) {
  if (typeof cwd !== "string" || cwd.length === 0) return false;
  const env = context.env ?? process.env;
  if (!laneSessionBackendKey(env)) return false;
  if (context.laneBranch) return true;
  if (!isLaneSession(context.sessionName, env)) return false;
  try {
    const repo = linkedRepoInfo(cwd, true);
    return Boolean(
      repo &&
        insideOrEqual(repo.root, realpathSync(cwd)) &&
        ownLaneBranch(context.sessionName, repo.branch),
    );
  } catch {
    return false;
  }
}
function ansiShellEscape(source, start) {
  const ch = source[start];
  if (ch === "\n") return { text: "", next: start + 1 };
  if (ch === "c") {
    const control = source[start + 1];
    if (control === undefined || control === "'") return { text: "\\c", next: start + 1 };
    const code = control === "?" ? 127 : control.toUpperCase().charCodeAt(0) & 31;
    return { text: String.fromCharCode(code), next: control === "\\" ? start + 1 : start + 2 };
  }
  if (ch === "u" || ch === "U") {
    const width = ch === "u" ? 4 : 8;
    const hex = source.slice(start + 1).match(new RegExp(`^[0-9A-Fa-f]{1,${width}}`))?.[0];
    if (hex) {
      const point = Number.parseInt(hex, 16);
      if (point <= 1114111 && !(point >= 55296 && point <= 57343))
        return {
          text: String.fromCodePoint(point),
          next: start + 1 + hex.length,
        };
    }
    return { text: "", next: start + 1 };
  }
  if (ch === "x") {
    const hex = source.slice(start + 1).match(/^[0-9A-Fa-f]{1,2}/)?.[0];
    return hex
      ? {
          text: String.fromCharCode(Number.parseInt(hex, 16)),
          next: start + 1 + hex.length,
        }
      : { text: "x", next: start + 1 };
  }
  const octal = source.slice(start).match(/^[0-7]{1,3}/)?.[0];
  if (octal)
    return {
      text: String.fromCharCode(Number.parseInt(octal, 8)),
      next: start + octal.length,
    };
  const escapes = {
    a: "",
    b: "\b",
    e: "",
    E: "",
    f: "\f",
    n: "\n",
    r: "\r",
    t: "\t",
    v: "\v",
    "\\": "\\",
    "'": "'",
    '"': '"',
  };
  return { text: escapes[ch ?? ""] ?? ch ?? "", next: start + 1 };
}
function commandSubstitutionEnd(command, start) {
  let depth = 1;
  let quote;
  let commandStart = true;
  const caseDepths = [];
  for (let i = start; i < command.length; i += 1) {
    const ch = command[i];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      continue;
    }
    const word = /[A-Za-z_]/.test(ch)
      ? command.slice(i).match(/^[A-Za-z_][A-Za-z0-9_]*/)?.[0]
      : undefined;
    if (word) {
      if (commandStart && word === "case") caseDepths.push(depth);
      if (commandStart && word === "esac" && caseDepths.at(-1) === depth) caseDepths.pop();
      commandStart = false;
      i += word.length - 1;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch === "'" ? "single" : "double";
      commandStart = false;
      continue;
    }
    if (ch === "\\") {
      i += 1;
      commandStart = false;
      continue;
    }
    if (ch === "$" && command[i + 1] === "(") {
      depth += 1;
      i += 1;
      commandStart = false;
      continue;
    }
    if (ch === "(") {
      depth += 1;
      commandStart = true;
      continue;
    }
    if (ch === ")") {
      if (caseDepths.at(-1) === depth) {
        commandStart = true;
        continue;
      }
      if (--depth === 0) return i;
      commandStart = true;
      continue;
    }
    if (";&|\n".includes(ch)) commandStart = true;
    else if (!/\s/.test(ch)) commandStart = false;
  }
  return undefined;
}
function backtickEnd(command, start) {
  for (let i = start; i < command.length; i += 1) {
    if (command[i] === "`") return i;
    if (command[i] === "\\") i += 1;
  }
  return undefined;
}
function unquotedHeredocOffset(line) {
  let single = false;
  let double = false;
  let wordStarted = false;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (ch === "\\" && !single) {
      wordStarted = true;
      i += 1;
      continue;
    }
    if (ch === "'" && !double) {
      single = !single;
      continue;
    }
    if (ch === '"' && !single) {
      double = !double;
      continue;
    }
    if (!single && !double && ch === "#" && !wordStarted) return undefined;
    if (!single && !double && ";&|()".includes(ch)) wordStarted = false;
    if (!single && !double && ch === "<" && line[i + 1] === "<") return i;
    wordStarted = !" \t;&|()".includes(ch);
  }
  return undefined;
}
function withoutHeredocBodies(command) {
  const lines = command.match(/.*(?:\r\n|\n|\r|$)/g)?.filter((line) => line.length > 0) ?? [];
  const output = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const heredocs = [];
    let cursor = 0;
    while (cursor < line.length) {
      const relativeOffset = unquotedHeredocOffset(line.slice(cursor));
      if (relativeOffset === undefined) break;
      const offset = cursor + relativeOffset;
      const match = line
        .slice(offset)
        .match(/^<<(-?)\s*((?:\\.|'[^']*'|"[^"]*"|[^\s;&|<>()'"]+)+)/);
      if (!match) break;
      const parsedDelimiter = shellTokens(`parse ${match[2]}`)[0]?.[1];
      if (parsedDelimiter === undefined) break;
      heredocs.push({
        stripTabs: match[1] === "-",
        delimiter: parsedDelimiter,
        expands: !/[\\'"]/.test(match[2]),
      });
      cursor = offset + match[0].length;
    }
    for (const heredoc of heredocs) {
      const body = [];
      while (++i < lines.length) {
        const bodyLine = lines[i];
        const candidate = bodyLine.replace(/\r?\n$|\r$/, "");
        if ((heredoc.stripTabs ? candidate.replace(/^\t+/, "") : candidate) === heredoc.delimiter)
          break;
        body.push(bodyLine);
      }
      if (!heredoc.expands) continue;
      const source = body.join("");
      for (let j = 0; j < source.length; j += 1) {
        if (source[j] === "$" && source[j + 1] === "(") {
          const end = commandSubstitutionEnd(source, j + 2);
          if (end === undefined) output.push(`${OPAQUE_HEREDOC_TOKEN}\n`);
          else {
            output.push(`${source.slice(j + 2, end)}\n`);
            j = end;
          }
        } else if (source[j] === "`") {
          const end = backtickEnd(source, j + 1);
          if (end !== undefined) {
            output.push(`${source.slice(j + 1, end)}\n`);
            j = end;
          }
        }
      }
    }
    output.push(line);
  }
  return output.join("");
}
function shellTokens(command) {
  command = withoutHeredocBodies(command);
  const segments = [];
  let tokens = [];
  let word = "";
  let started = false;
  let quote;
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
  const appendNested = (start, end) => {
    segments.push(...shellTokens(command.slice(start, end)));
    started = true;
  };
  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      else {
        started = true;
        word += ch;
      }
      continue;
    }
    if (quote === "ansi-single") {
      if (ch === "'") {
        quote = undefined;
        ansiTruncated = false;
      } else if (!ansiTruncated && ch === "\\") {
        const decoded = ansiShellEscape(command, i + 1);
        started = true;
        ansiTruncated = decoded.text.includes("\0");
        if (!ansiTruncated) word += decoded.text;
        i = decoded.next - 1;
      } else if (ch === "\\") {
        i += 1;
      } else if (!ansiTruncated) {
        started = true;
        word += ch;
      }
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      else if (ch === "$" && next === "(") {
        const end = commandSubstitutionEnd(command, i + 2);
        if (end === undefined) segments.push([OPAQUE_SHELL_TOKEN]);
        else {
          appendNested(i + 2, end);
          i = end;
        }
      } else if (ch === "`") {
        const end = backtickEnd(command, i + 1);
        if (end !== undefined) {
          appendNested(i + 1, end);
          i = end;
        }
      } else if (
        ch === "\\" &&
        (next === "\n" || next === '"' || next === "\\" || next === "$" || next === "`")
      ) {
        if (next === "\n") i += 1;
        else {
          started = true;
          word += next;
          i += 1;
        }
      } else {
        started = true;
        word += ch;
      }
      continue;
    }
    if (ch === "'" || (ch === "$" && next === "'")) {
      started = true;
      quote = ch === "$" ? "ansi-single" : "single";
      if (ch === "$") i += 1;
      continue;
    }
    if (ch === '"' || (ch === "$" && next === '"')) {
      started = true;
      quote = "double";
      if (ch === "$") i += 1;
      continue;
    }
    if (ch === "`") {
      const end = backtickEnd(command, i + 1);
      if (end !== undefined) {
        appendNested(i + 1, end);
        i = end;
      }
      continue;
    }
    if (ch === "\\") {
      if (next === "\n" || next === "\r") {
        i += 1;
        if (next === "\r" && command[i + 1] === "\n") i += 1;
      } else if (next !== undefined) {
        started = true;
        word += next;
        i += 1;
      }
      continue;
    }
    if (ch === "#" && !started) {
      while (i < command.length && command[i] !== "\n" && command[i] !== "\r") i += 1;
      flushSegment();
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
      flushWord();
      if (ch === "\n" || ch === "\r") flushSegment();
      continue;
    }
    if (ch === "<" || ch === ">" || (ch === "&" && next === ">")) {
      const outputRedirect = ch === ">" || next === ">";
      if (/^\d+$/.test(word)) {
        word = "";
        started = false;
      } else flushWord();
      i += 1;
      while (i < command.length && "<>&|".includes(command[i])) i += 1;
      while (i < command.length && (command[i] === " " || command[i] === "\t")) i += 1;
      const start = i;
      let redirectQuote;
      if (
        (command[start] === "$" && command[start + 1] === "(") ||
        ((command[start] === "<" || command[start] === ">") && command[start + 1] === "(")
      ) {
        const end = commandSubstitutionEnd(command, start + 2);
        if (end !== undefined) {
          segments.push(...shellTokens(command.slice(start + 2, end)));
          i = end;
          continue;
        }
      }
      while (i < command.length) {
        const rc = command[i];
        if (redirectQuote === "single") {
          if (rc === "'") redirectQuote = undefined;
        } else if (redirectQuote === "double") {
          if (rc === '"') redirectQuote = undefined;
        } else if (rc === "'" || rc === '"') redirectQuote = rc === "'" ? "single" : "double";
        else if (rc === "\\") i += 1;
        else if (/\s/.test(rc) || ";|&()<>".includes(rc)) break;
        i += 1;
      }
      const operand = command.slice(start, i);
      if (outputRedirect && !(next === "&" && /^(?:\d+|-)$/.test(operand)))
        tokens.push(OUTPUT_REDIRECT_TOKEN);
      if (operand && hasUnquotedShellExpansion(operand, true))
        segments.push(...shellTokens(operand));
      i -= 1;
      continue;
    }
    if (";&|()".includes(ch)) {
      flushSegment();
      continue;
    }
    started = true;
    word += ch;
  }
  flushSegment();
  return segments;
}
function commandProgram(token, basename) {
  if (token.replace(/\\/g, "/").split("/").at(-1) === basename) return true;
  const candidates = token.includes("/")
    ? [resolve(token)]
    : (process.env.PATH ?? "").split(delimiter).map((entry) => join(entry, token));
  for (const candidate of candidates) {
    try {
      if (realpathSync(candidate).replace(/\\/g, "/").split("/").at(-1) === basename) return true;
    } catch {}
  }
  return false;
}
function trustedShellProgram(token, cwd) {
  const trusted = new Set(
    ["/bin/sh", "/usr/bin/sh", "/bin/bash", "/usr/bin/bash"]
      .map((path) => canonicalPath(path))
      .filter((path) => Boolean(path)),
  );
  const candidates = token.includes("/")
    ? [resolve(cwd, token)]
    : (process.env.PATH ?? "").split(delimiter).map((entry) => resolve(cwd, entry, token));
  for (const candidate of candidates) {
    const canonical = canonicalPath(candidate);
    if (canonical) return trusted.has(canonical);
  }
  return false;
}
function hasUnquotedShellExpansion(command, substitutionOnly = false, variableExpansion = false) {
  let quote;
  const unsafeParameterExpansion = (start) => {
    const end = command.indexOf("}", start + 2);
    if (end < 0) return true;
    const expression = command.slice(start + 2, end);
    return !/^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
      expression,
    );
  };
  for (let i = 0; i < command.length; i += 1) {
    const ch = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "ansi-single") {
      if (ch === "\\") i += 1;
      else if (ch === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (ch === '"') quote = undefined;
      else if (
        ch === "`" ||
        (ch === "$" &&
          (!substitutionOnly ||
            next === "(" ||
            next === "[" ||
            (next === "{" && (variableExpansion || unsafeParameterExpansion(i))) ||
            (variableExpansion && /^[A-Za-z0-9_@#?$!-]$/.test(next))))
      )
        return true;
      else if (
        ch === "\\" &&
        (next === '"' || next === "\\" || next === "$" || next === "`" || next === "\n")
      )
        i += 1;
      continue;
    }
    if (ch === "'") quote = "single";
    else if (ch === '"') quote = "double";
    else if (ch === "$" && next === "'") {
      quote = "ansi-single";
      i += 1;
    } else if (ch === "\\") i += 1;
    else if (
      ch === "`" ||
      (ch === "$" &&
        (!substitutionOnly ||
          next === "(" ||
          next === "[" ||
          (next === "{" && (variableExpansion || unsafeParameterExpansion(i))) ||
          (variableExpansion && /^[A-Za-z0-9_@#?$!-]$/.test(next)))) ||
      (!substitutionOnly && "*?[]{}~".includes(ch))
    )
      return true;
  }
  return quote !== undefined;
}
function shellAssignment(token) {
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(token);
}
function commandMatches(token, names) {
  return names.some(
    (name) => token === name || token === `/usr/bin/${name}` || token === `/bin/${name}`,
  );
}
function trustedReadOnlyProgram(token, base, cwd) {
  if (["[", "test", "true", "echo"].includes(base) && token === base) return true;
  // Arch's perl package installs shasum outside /usr/bin.
  const directories = [
    "/usr/bin",
    "/bin",
    "/usr/local/bin",
    "/opt/homebrew/bin",
    ...(base === "shasum" ? ["/usr/bin/core_perl"] : []),
  ];
  const trusted = directories.map((dir) => canonicalPath(join(dir, base))).filter(Boolean);
  const candidates = token.includes("/")
    ? [resolve(cwd, token)]
    : (process.env.PATH ?? "").split(delimiter).map((entry) => resolve(cwd, entry, token));
  for (const candidate of candidates) {
    const canonical = canonicalPath(candidate);
    if (canonical) return trusted.includes(canonical);
  }
  return false;
}
function leadingCommand(tokens, cwd) {
  let index = 0;
  let effectiveCwd = cwd;
  let unsafeGitEnvironment = false;
  let unsafeCommandEnvironment = false;
  let unsafeEnvOption = false;
  for (let wrappers = 0; wrappers < 8; wrappers += 1) {
    while (index < tokens.length && shellAssignment(tokens[index])) {
      const name = tokens[index].slice(0, tokens[index].indexOf("="));
      unsafeGitEnvironment ||= name.startsWith("GIT_") && name !== "GIT_PAGER";
      unsafeCommandEnvironment ||=
        !/^(?:CI(?:_.+)?|TERM|NO_COLOR|FORCE_COLOR|TZ|LANG|LC_.*|PAGER|GIT_PAGER)$/.test(name);
      index += 1;
    }
    const program = tokens[index] ?? "";
    if (ENV_PROGRAMS.has(program)) {
      index += 1;
      while (index < tokens.length) {
        const token = tokens[index];
        if (shellAssignment(token)) {
          const name = token.slice(0, token.indexOf("="));
          unsafeGitEnvironment ||= name.startsWith("GIT_") && name !== "GIT_PAGER";
          unsafeCommandEnvironment ||=
            !/^(?:CI(?:_.+)?|TERM|NO_COLOR|FORCE_COLOR|TZ|LANG|LC_.*|PAGER|GIT_PAGER)$/.test(name);
          index += 1;
        } else if (
          token === "-" ||
          token === "--ignore-environment" ||
          token === "-i" ||
          token.startsWith("--unset=") ||
          /^-u.+/.test(token)
        ) {
          unsafeCommandEnvironment = true;
          index += 1;
        } else if (token === "-u" || token === "--unset") {
          unsafeCommandEnvironment = true;
          index += 2;
        } else if (token === "-C" || token === "--chdir") {
          unsafeCommandEnvironment = true;
          if (tokens[index + 1]) effectiveCwd = resolve(effectiveCwd, tokens[index + 1]);
          index += 2;
        } else if (token.startsWith("--chdir=")) {
          effectiveCwd = resolve(effectiveCwd, token.slice("--chdir=".length));
          index += 1;
        } else {
          if (token === "--") index += 1;
          else if (token.startsWith("-")) unsafeEnvOption = true;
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
  return {
    index: index,
    cwd: effectiveCwd,
    unsafeGitEnvironment: unsafeGitEnvironment,
    unsafeCommandEnvironment: unsafeCommandEnvironment,
    unsafeTraversal:
      ENV_PROGRAMS.has(remaining) ||
      commandMatches(remaining, SHELL_WRAPPER_PROGRAMS) ||
      SHELL_CONTROL_WORDS.has(remaining) ||
      unsafeEnvOption,
  };
}
function shellGlobMatches(pattern, target) {
  if (pattern.length === 0) return target.length === 0;
  if (pattern[0] === "*")
    return (
      shellGlobMatches(pattern.slice(1), target) ||
      (target.length > 0 && shellGlobMatches(pattern, target.slice(1)))
    );
  if (pattern[0] === "?" || pattern[0] === target[0])
    return target.length > 0 && shellGlobMatches(pattern.slice(1), target.slice(1));
  return false;
}
function publicationToken(tokens) {
  return tokens.some((token) => {
    if (commandProgram(token, "gh") || commandProgram(token, "git")) return true;
    if (!/[?*[{]/.test(token)) return false;
    if (token.includes("[") || token.includes("{")) return true;
    const basename = token.replace(/\\/g, "/").split("/").at(-1);
    return shellGlobMatches(basename, "gh") || shellGlobMatches(basename, "git");
  });
}
function publicationText(command, depth = 0) {
  if ((command.match(/\$\(/g)?.length ?? 0) > 1) return true;
  if (/(?:^|[^A-Za-z0-9_])(?:gh|git)(?:$|[^A-Za-z0-9_])/.test(command)) return true;
  return shellTokens(command).some(
    (tokens) =>
      publicationToken(tokens) ||
      tokens.some(
        (token) => /[\s'"$`]/.test(token) && (depth >= 16 || publicationText(token, depth + 1)),
      ),
  );
}
function executedShellCommands(command, cwd, depth = 0, inheritedUnsafeGitEnvironment = false) {
  if (depth > 4)
    return [
      {
        kind: "opaque",
        publicationRelevant: true,
        cwd: cwd,
        unsafeGitEnvironment: inheritedUnsafeGitEnvironment,
      },
    ];
  const commands = [];
  for (const segment of shellTokens(command)) {
    if (segment.includes(OPAQUE_SHELL_TOKEN) || segment.includes(OPAQUE_HEREDOC_TOKEN)) {
      commands.push({
        kind: "opaque",
        publicationRelevant: segment.includes(OPAQUE_HEREDOC_TOKEN) || publicationText(command),
        cwd: cwd,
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
        unsafeGitEnvironment: unsafeGitEnvironment,
      });
      continue;
    }
    const outputRedirection = segment.includes(OUTPUT_REDIRECT_TOKEN);
    const tokens = segment.slice(leading.index).filter((token) => token !== OUTPUT_REDIRECT_TOKEN);
    if (commandMatches(tokens[0] ?? "", NESTED_SHELL_PROGRAMS)) {
      const cOption = tokens.findIndex(
        (token) =>
          token === "-c" ||
          (token.startsWith("-") && !token.startsWith("--") && token.slice(1).includes("c")),
      );
      const nested = cOption >= 0 ? tokens[cOption + 1] : undefined;
      if (nested) {
        if (
          outputRedirection ||
          leading.unsafeCommandEnvironment ||
          cOption > 1 ||
          /^-[^-]*[il]/.test(tokens[cOption] ?? "")
        )
          commands.push({
            kind: "command",
            tokens: [],
            cwd: leading.cwd,
            unsafeGitEnvironment: unsafeGitEnvironment,
            outputRedirection: true,
          });
        commands.push(
          ...executedShellCommands(nested, leading.cwd, depth + 1, unsafeGitEnvironment),
        );
        continue;
      }
    }
    commands.push({
      kind: "command",
      tokens: tokens,
      cwd: leading.cwd,
      unsafeGitEnvironment: unsafeGitEnvironment,
      unsafeCommandEnvironment: leading.unsafeCommandEnvironment,
      outputRedirection: outputRedirection,
    });
  }
  return commands;
}
function gitPushInvocation(tokens, cwd, fallbackRepo) {
  if (!commandProgram(tokens[0] ?? "", "git")) return undefined;
  let index = 1;
  let selectedCwd = cwd;
  let repo;
  try {
    repo =
      fallbackRepo && insideOrEqual(fallbackRepo.root, realpathSync(cwd))
        ? fallbackRepo
        : linkedRepoInfo(cwd);
  } catch {
    repo = undefined;
  }
  let unsafeImplicit = false;
  let unsafeRepository = false;
  while (index < tokens.length) {
    const token = tokens[index];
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
      const cfg = tokens[index + 1] ?? "";
      unsafeImplicit ||=
        /^(?:push\.|remote\..*\.(?:push|mirror)(?:$|=)|branch\..*\.merge(?:$|=))/.test(cfg);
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
    ? {
        args: tokens.slice(index + 1),
        repo: repo,
        unsafeImplicit: unsafeImplicit,
        unsafeRepository: unsafeRepository,
      }
    : undefined;
}
function hasPattern(value) {
  return value.includes("*") || value.includes("?") || value.includes("[");
}
function validPushBranch(value, repo) {
  return repo &&
    repo.defaultBranch &&
    typeof value === "string" &&
    value &&
    !DEFAULT_BRANCHES.has(value) &&
    value !== "HEAD" &&
    value !== repo.defaultBranch &&
    !/^(?:refs|heads|tags|remotes)\//.test(value) &&
    !/[\s\x00-\x1f\x7f*?\[\]{}!~^:+\\]/.test(value) &&
    !value.startsWith("-") &&
    !value.startsWith("/") &&
    !value.endsWith("/") &&
    !value.includes("..") &&
    !value.includes("//") &&
    !value.endsWith(".") &&
    !value.includes("@{") &&
    value !== "@" &&
    value.split("/").every((part) => !part.startsWith(".") && !part.endsWith(".lock"))
    ? value
    : undefined;
}
function laneDestination(destination, laneBranch, pushBranch) {
  return [laneBranch, pushBranch]
    .filter(Boolean)
    .some((branch) => destination === branch || destination === `refs/heads/${branch}`);
}
function sourceResolvesToBranch(repo, source) {
  return Boolean(
    repo &&
      source &&
      git(repo.root, "rev-parse", "--symbolic-full-name", "--verify", source)?.startsWith(
        "refs/heads/",
      ),
  );
}
function barePushBranchIsSafe(repo, branch) {
  return (
    sourceResolvesToBranch(repo, branch) &&
    git(repo.root, "rev-parse", "--symbolic-full-name", "--verify", branch) ===
      `refs/heads/${branch}`
  );
}
function remotePushPolicy(repo, remote, laneBranch, sourceRefspec, pushBranch) {
  const configuredRefspecs = configAll(repo.root, `remote.${remote}.push`);
  if (configuredRefspecs.state === "failed")
    return {
      configured: false,
      escapes: true,
      failed: true,
    };
  if (configuredRefspecs.state !== "value" || configuredRefspecs.lines.length === 0)
    return { configured: false, escapes: false, failed: false };
  const requested = sourceRefspec?.replace(/^refs\/heads\//, "");
  const escapes = configuredRefspecs.lines.some((configured) => {
    const forced = configured.startsWith("+");
    const normalized = configured.replace(/^\+/, "");
    const source = normalized.includes(":")
      ? normalized.slice(0, normalized.indexOf(":"))
      : normalized;
    const sourceName = source.replace(/^refs\/heads\//, "");
    const destination = normalized.includes(":")
      ? normalized.slice(normalized.indexOf(":") + 1)
      : normalized;
    if (requested && !(sourceName === requested || hasPattern(source))) return false;
    return (
      forced ||
      source === "" ||
      (!normalized.includes(":") && !barePushBranchIsSafe(repo, sourceName)) ||
      (normalized.includes(":") &&
        !destination.startsWith("refs/heads/") &&
        !sourceResolvesToBranch(repo, source)) ||
      hasPattern(destination) ||
      !laneDestination(destination, laneBranch, pushBranch)
    );
  });
  return { configured: true, escapes: escapes, failed: false };
}
function pushesAwayFromLaneBranch(tokens, cwd, context, fallbackRepo, priorMayChangeState) {
  const invocation = gitPushInvocation(tokens, cwd, fallbackRepo);
  if (!invocation) return false;
  const {
    args: args,
    repo: repo,
    unsafeImplicit: unsafeImplicit,
    unsafeRepository: unsafeRepository,
  } = invocation;
  if (unsafeRepository || (fallbackRepo && repo && repo.root !== fallbackRepo.root)) return true;
  const operands = [];
  let selectedRepository;
  let bulkPush = false;
  let unsafePush = false;
  let publishTags = repo?.followTags ?? false;
  let recurseSubmodules = repo?.recurseSubmodules ?? false;
  for (let i = 0; i < args.length; i += 1) {
    const token = args[i];
    if (token === "--") {
      operands.push(...args.slice(i + 1));
      break;
    }
    if (token === "--dry-run" || token === "-n") continue;
    else if (token.length > 4 && "--no-dry-run".startsWith(token)) unsafePush = true;
    else if (
      token === "--delete" ||
      token.startsWith("--force") ||
      (token.length > 3 && "--delete".startsWith(token)) ||
      [
        "--force",
        "--all",
        "--branches",
        "--mirror",
        "--tags",
        "--follow-tags",
        "--recurse-submodules",
      ].some((option) => token.length > 3 && option.startsWith(token)) ||
      /^-[^-]*[df]/.test(token)
    )
      unsafePush = true;
    else if (["--all", "--branches", "--mirror", "--tags"].includes(token)) bulkPush = true;
    else if (token === "--follow-tags") publishTags = true;
    else if (token === "--no-follow-tags") publishTags = false;
    else if (token === "--no-recurse-submodules") recurseSubmodules = false;
    else if (token === "--recurse-submodules") recurseSubmodules = true;
    else if (token.startsWith("--recurse-submodules="))
      recurseSubmodules = token.slice("--recurse-submodules=".length) !== "no";
    else if (
      token.startsWith("--") &&
      token.length > 3 &&
      "--repo".startsWith(token.split("=")[0])
    ) {
      const equal = token.indexOf("=");
      selectedRepository = equal >= 0 ? token.slice(equal + 1) : args[i + 1];
      if (equal < 0) i += 1;
    } else if (
      ["--receive-pack", "--exec", "--push-option"].some(
        (option) => token.length > 3 && option.startsWith(token.split("=")[0]),
      )
    ) {
      unsafePush = true;
      if (!token.includes("=")) i += 1;
    } else if (token === "-o") i += 1;
    else if (!token.startsWith("-")) operands.push(token);
  }
  const legacyLaneBranch =
    context.sessionName && LANE_SESSION_NAME.test(context.sessionName)
      ? `lane/${context.sessionName}`
      : undefined;
  const laneBranch =
    context.laneBranch ??
    (repo ? ownLaneBranch(context.sessionName, repo.branch) : legacyLaneBranch);
  if (unsafePush || bulkPush || publishTags || recurseSubmodules) return true;
  const pushBranch = validPushBranch(context.pushBranch, repo);
  if (laneBranch && repo?.defaultBranch === laneBranch) return true;
  if (priorMayChangeState || unsafeImplicit) return true;
  const explicitRemote = selectedRepository ?? operands[0];
  if (explicitRemote && explicitRemote !== "origin") return true;
  const refspecs = operands.slice(selectedRepository ? 0 : 1);
  if (refspecs.length === 0) {
    if (!laneBranch || !repo || repo.branch !== laneBranch) return true;
    const branchPushRemote = configRead(repo.root, `branch.${laneBranch}.pushRemote`);
    const defaultPushRemote = configRead(repo.root, "remote.pushDefault");
    const branchRemote = configRead(repo.root, `branch.${laneBranch}.remote`);
    if ([branchPushRemote, defaultPushRemote, branchRemote].some((read) => read.state === "failed"))
      return true;
    const effectiveRemote =
      explicitRemote ??
      gitReadFirst(branchPushRemote) ??
      gitReadFirst(defaultPushRemote) ??
      gitReadFirst(branchRemote) ??
      "origin";
    if (effectiveRemote !== "origin") return true;
    if (/^[A-Za-z0-9_.-]+$/.test(effectiveRemote)) {
      const mirror = configRead(repo.root, `remote.${effectiveRemote}.mirror`, true);
      if (mirror.state === "failed" || gitReadFirst(mirror) === "true") return true;
      const remotePolicy = remotePushPolicy(
        repo,
        effectiveRemote,
        laneBranch,
        undefined,
        pushBranch,
      );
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
    if (token.startsWith("+") || token.startsWith(":")) return true;
    const refspec = token === "HEAD" ? repo?.branch : token;
    if (refspec === undefined) return true;
    if (refspec.includes(":")) {
      const [source, destination] = [
        refspec.slice(0, refspec.indexOf(":")),
        refspec.slice(refspec.indexOf(":") + 1),
      ];
      if (repo && !destination.startsWith("refs/heads/") && !sourceResolvesToBranch(repo, source))
        return true;
    }
    if (!refspec.includes(":")) {
      if (
        repo &&
        (refspec === pushBranch || refspec === laneBranch) &&
        !barePushBranchIsSafe(repo, refspec)
      )
        return true;
      if (repo && laneBranch && explicitRemote && /^[A-Za-z0-9_.-]+$/.test(explicitRemote)) {
        const remotePolicy = remotePushPolicy(
          repo,
          explicitRemote,
          laneBranch,
          refspec,
          pushBranch,
        );
        if (remotePolicy.failed || remotePolicy.escapes) return true;
      }
      if (
        repo &&
        laneBranch &&
        gitReadFirst(configRead(repo.root, "push.default")) === "upstream"
      ) {
        const source = refspec.replace(/^refs\/heads\//, "");
        const merge = configRead(repo.root, `branch.${source}.merge`);
        if (merge.state !== "value" || !laneDestination(merge.lines[0], laneBranch, pushBranch))
          return true;
      }
    }
    if (refspec === ":" || hasPattern(refspec)) return true;
    const destination = refspec.includes(":") ? refspec.slice(refspec.indexOf(":") + 1) : refspec;
    if (!laneBranch || !laneDestination(destination, laneBranch, pushBranch)) return true;
  }
  return false;
}
function braceContains(token, word) {
  return (
    token.startsWith("{") &&
    token.endsWith("}") &&
    token
      .slice(1, -1)
      .split(",")
      .some((part) => part.replace(/^['"]|['"]$/g, "") === word)
  );
}
function ghPrSubcommand(args) {
  let prIndex = -1;
  for (let i = 0; i < args.length; i += 1) {
    const token = args[i];
    if (token === "-R" || token === "--repo" || token === "--hostname") {
      i += 1;
      continue;
    }
    if (
      token.startsWith("--repo=") ||
      token.startsWith("--hostname=") ||
      token.startsWith("-R=") ||
      (token.startsWith("-R") && token.length > 2)
    )
      continue;
    if (token.startsWith("-")) continue;
    if (token !== "pr" && !braceContains(token, "pr")) return undefined;
    prIndex = i;
    break;
  }
  if (prIndex < 0) return undefined;
  for (let i = prIndex + 1; i < args.length; i += 1) {
    const token = args[i];
    if (token === "-R" || token === "--repo") {
      i += 1;
      continue;
    }
    if (
      token.startsWith("--repo=") ||
      token.startsWith("-R=") ||
      (token.startsWith("-R") && token.length > 2)
    )
      continue;
    if (!token.startsWith("-"))
      return token === "merge" || braceContains(token, "merge") ? "merge" : token;
  }
  return undefined;
}
const GH_API_OPTIONS_WITH_VALUE = new Set([
  "--input",
  "--raw-field",
  "--field",
  "-f",
  "-F",
  "-H",
  "--header",
  "--hostname",
  "--cache",
  "--jq",
  "-q",
  "--template",
  "-t",
  "--preview",
  "-p",
]);
function ghApiFacts(args) {
  const apiIndex = args.indexOf("api");
  if (apiIndex < 0) return { values: [] };
  const values = args.slice(apiIndex + 1);
  let endpoint;
  let method;
  for (let i = 0; i < values.length; i += 1) {
    const token = values[i];
    if (token.startsWith("{") && token.endsWith("}")) {
      const alternatives = token.slice(1, -1).split(",");
      const braceEndpoint = alternatives.find(
        (part) => (!part.startsWith("-") && part.includes("/")) || part.includes("graphql"),
      );
      if (!endpoint && braceEndpoint) endpoint = braceEndpoint.replace(/^['"]|['"]$/g, "");
      if (alternatives.some((part) => /^-?[XfF]/.test(part) || part.includes("--method")))
        method = "POST";
      if (braceEndpoint || method) continue;
    }
    const compactMethod =
      token.match(/^-[^-]*X(?:=)?(.+)$/)?.[1] ?? token.match(/\{-X(?:=)?([^,}]+),?\}/)?.[1];
    if (/^(?:-|\{-)/.test(token) && token.includes("{") && /[XfF]/.test(token)) {
      method = "POST";
      continue;
    }
    if (token === "--method" || token === "-X") method = values[++i];
    else if (token.startsWith("--method=")) method = token.slice("--method=".length);
    else if (compactMethod) method = compactMethod;
    else if (/^-[^-]*[fF]./.test(token) || (token.includes("{-") && /[fF]/.test(token)))
      method = "POST";
    else if (GH_API_OPTIONS_WITH_VALUE.has(token)) i += 1;
    else if (
      /^(?:--input|--raw-field|--field|-f|-F|-H|--header|--hostname|--cache|--jq|--template|--preview)=/.test(
        token,
      ) ||
      (token.startsWith("-H") && token.length > 2)
    ) {
      continue;
    } else if (!token.startsWith("-") && endpoint === undefined) endpoint = token;
  }
  return { endpoint: endpoint, method: method, values: values };
}
function graphqlHasForbiddenField(source) {
  const tokens = graphqlTokens(source);
  if (!tokens) return /\b(?:mergePullRequest|enablePullRequestAutoMerge)\b/.test(source);
  return tokens.some(
    (token, i) =>
      token.kind === "name" &&
      (token.text === "mergePullRequest" || token.text === "enablePullRequestAutoMerge") &&
      tokens[i - 1]?.text !== "$" &&
      tokens[i - 1]?.text !== "..." &&
      tokens[i - 1]?.text !== "query" &&
      tokens[i - 1]?.text !== "mutation" &&
      tokens[i - 1]?.text !== "fragment" &&
      tokens[i + 1]?.text !== ":",
  );
}
function graphqlPayloadMayMerge(values) {
  if (
    values.some(
      (value) =>
        value.startsWith("{") &&
        value.endsWith("}") &&
        /\b(?:mergePullRequest|enablePullRequestAutoMerge)\b/.test(value),
    )
  )
    return true;
  for (let i = 0; i < values.length; i += 1) {
    const token = values[i];
    if (token === "--input" || token.startsWith("--input=")) return true;
    let field;
    if (token === "-f" || token === "--raw-field" || token === "-F" || token === "--field")
      field = values[++i];
    else if (token.startsWith("-f") || token.startsWith("-F"))
      field = token.slice(2).replace(/^=/, "");
    else if (token.startsWith("--raw-field=") || token.startsWith("--field="))
      field = token.slice(token.indexOf("=") + 1);
    if (!field) continue;
    if (
      (token === "-F" ||
        token === "--field" ||
        token.startsWith("-F") ||
        token.startsWith("--field=")) &&
      field.startsWith("query=@")
    )
      return true;
    const separator = field.indexOf("=");
    if (separator >= 1 && field.slice(0, separator) === "query") {
      const value = field.slice(separator + 1);
      if (!value.startsWith("@") && graphqlHasForbiddenField(value)) return true;
    }
  }
  return false;
}
function forbiddenGhMutation(tokens) {
  if (!commandProgram(tokens[0] ?? "", "gh")) return false;
  const args = tokens.slice(1);
  if (ghPrSubcommand(args) === "merge") return true;
  const { endpoint: endpoint, method: method, values: values } = ghApiFacts(args);
  if (!endpoint) return false;
  let decodedEndpoint = endpoint;
  try {
    decodedEndpoint = decodeURIComponent(endpoint);
  } catch {
    return true;
  }
  const lowerEndpoint = decodedEndpoint.toLowerCase();
  if (
    method !== undefined &&
    method.toLowerCase() !== "get" &&
    lowerEndpoint.includes("/pulls/") &&
    /\/merge(?:[/?#]|$)/.test(lowerEndpoint)
  )
    return true;
  return (
    (lowerEndpoint === "graphql" || /(?:^|\/)graphql(?:[/?#]|$)/.test(lowerEndpoint)) &&
    graphqlPayloadMayMerge(values)
  );
}
const GIT_STATE_READ_COMMANDS = new Set([
  "add",
  "commit",
  "status",
  "diff",
  "grep",
  "log",
  "show",
  "rev-parse",
  "worktree",
]);
const SAFE_PRE_PUSH_COMMANDS = new Set([
  "sha256sum",
  "shasum",
  "test",
  "[",
  "printf",
  "echo",
  "true",
]);
function gitGrepMayExecuteExternal(words) {
  if (
    !GIT_PROGRAMS.has(words[0] ?? "") ||
    (words[1] !== "grep" && !(words[1] === "-C" && words[3] === "grep"))
  )
    return false;
  const args = words.slice(words[1] === "-C" ? 4 : 2);
  for (const arg of args) {
    if (arg === "--") return false;
    if (
      arg === "--textconv" ||
      arg.startsWith("--open") ||
      (arg.startsWith("-") && !arg.startsWith("--") && arg.slice(1).includes("O"))
    )
      return true;
  }
  return false;
}
function mayChangePushState(tokens, cwd, repo) {
  if (gitGrepMayExecuteExternal(tokens)) return true;
  if (SAFE_PRE_PUSH_COMMANDS.has(tokens[0])) {
    const args = tokens.slice(1);
    if (
      args.some(
        (arg, index) =>
          /[$`*?{}~]|\[|\]/.test(literalSafeParameterOperations(arg)) &&
          !(tokens[0] === "[" && index === args.length - 1 && arg === "]"),
      )
    )
      return true;
    return tokens[0] === "printf"
      ? args.some(
          (arg) =>
            arg === "-v" ||
            arg.startsWith("-v") ||
            /%[-+ 0#']*(?:\d+|\*)?(?:\.(?:\d+|\*)?)?[hlLjztL]*n/.test(arg),
        )
      : ["test", "["].includes(tokens[0]) && args.includes("-v");
  }
  if (!GIT_PROGRAMS.has(tokens[0] ?? "")) return true;
  try {
    if (repo && !insideOrEqual(repo.root, realpathSync(cwd))) return true;
  } catch {
    return true;
  }
  for (let i = 1; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token === "-C") {
      const directory = tokens[i + 1];
      try {
        if (!directory || realpathSync(resolve(cwd, directory)) !== realpathSync(cwd)) return true;
      } catch {
        return true;
      }
      i += 1;
      continue;
    }
    if (token.startsWith("-")) return true;
    if (!GIT_STATE_READ_COMMANDS.has(token)) return true;
    if (token === "worktree") return tokens[i + 1] !== "list" || tokens.length !== i + 2;
    if (["status", "diff", "add", "commit"].includes(token) && repo?.externalStatusHelper)
      return true;
    return (
      !["add", "commit"].includes(token) &&
      tokens
        .slice(i + 1)
        .some(
          (arg) =>
            /[$`*?{}~]|\[|\]/.test(arg) ||
            arg === "--output" ||
            arg.startsWith("--output=") ||
            arg === "-o" ||
            arg.startsWith("-o"),
        )
    );
  }
  return true;
}
function laneForbiddenMutationReason(command, cwd, context) {
  const executions = executedShellCommands(command, cwd);
  const hasPublication = executions.some((execution) =>
    execution.kind === "command"
      ? commandProgram(execution.tokens[0] ?? "", "gh") ||
        commandProgram(execution.tokens[0] ?? "", "git")
      : execution.publicationRelevant,
  );
  if (!isLaneDenialSession(cwd, context)) return undefined;
  if (!hasPublication) {
    const hiddenPublisherWrapper = executions.some(
      (execution) =>
        (execution.kind === "command" &&
          ["time", "timeout", "nice", "xargs"].some(
            (program) =>
              commandProgram(execution.tokens[0] ?? "", program) || execution.tokens[0] === program,
          )) ||
        (execution.kind === "command" && commandProgram(execution.tokens[0] ?? "", "git-push")),
    );
    return hiddenPublisherWrapper && publicationText(command)
      ? OPAQUE_SHELL_DENIAL_REASON
      : undefined;
  }
  if (
    /(?:^|[;&|]\s*)(?:while|until|function)\b|[A-Za-z_]\w*\s*\(\s*\)\s*\{/.test(command) ||
    (/(?:^|[;&|]\s*)for\b/.test(command) && !conservativeForLoop(command, cwd, context))
  )
    return OPAQUE_SHELL_DENIAL_REASON;
  const repo = linkedRepoInfo(cwd, true);
  const inheritedUnsafeEnv =
    inheritedGitEnvironment(context.env ?? process.env) || inheritedGitEnvironment(process.env);
  let priorMayChangeState = false;
  let opaquePublicationExpansion = false;
  for (const execution of executions) {
    if (execution.kind === "opaque") {
      if (execution.publicationRelevant) return OPAQUE_SHELL_DENIAL_REASON;
      priorMayChangeState = true;
      continue;
    }
    if (forbiddenGhMutation(execution.tokens)) return LANE_MERGE_DENIAL_REASON;
    opaquePublicationExpansion ||=
      (commandProgram(execution.tokens[0] ?? "", "git") &&
        execution.tokens.slice(1).some((token) => /[$`]/.test(token))) ||
      (commandProgram(execution.tokens[0] ?? "", "gh") &&
        execution.tokens.some(
          (token, index) => token === "pr" && /[$`]/.test(execution.tokens[index + 1] ?? ""),
        ));
    const unsafePush =
      (execution.outputRedirection || inheritedUnsafeEnv || execution.unsafeGitEnvironment) &&
      gitPushInvocation(execution.tokens, execution.cwd, repo) !== undefined;
    if (
      unsafePush ||
      pushesAwayFromLaneBranch(execution.tokens, execution.cwd, context, repo, priorMayChangeState)
    ) {
      const push = gitPushInvocation(execution.tokens, execution.cwd, repo);
      return priorMayChangeState &&
        push !== undefined &&
        !unsafePush &&
        !pushesAwayFromLaneBranch(execution.tokens, execution.cwd, context, repo, false)
        ? CHAINED_PUSH_DENIAL_REASON
        : LANE_PUSH_DENIAL_REASON;
    }
    priorMayChangeState ||=
      execution.outputRedirection ||
      execution.unsafeCommandEnvironment ||
      mayChangePushState(execution.tokens, execution.cwd, repo) ||
      hasUnquotedShellExpansion(command, true);
  }
  return opaquePublicationExpansion ? OPAQUE_SHELL_DENIAL_REASON : undefined;
}
export function blockLaneForbiddenBash(command, cwd, context = {}) {
  const reason = laneForbiddenMutationReason(command, cwd, context);
  return reason ? { block: true, reason: reason } : undefined;
}
function laneRepo(cwd, context) {
  if (typeof cwd !== "string" || cwd.length === 0) return undefined;
  const env = context.env ?? process.env;
  if (
    context.forwarded ||
    !isLaneSession(context.sessionName, env) ||
    inheritedGitEnvironment(env) ||
    inheritedGitEnvironment(process.env)
  )
    return undefined;
  try {
    const repo = linkedRepoInfo(cwd);
    if (
      !repo ||
      DEFAULT_BRANCHES.has(repo.branch) ||
      repo.defaultBranch === repo.branch ||
      !ownLaneBranch(context.sessionName, repo.branch) ||
      !insideOrEqual(repo.root, realpathSync(cwd))
    )
      return undefined;
    return repo;
  } catch {
    return undefined;
  }
}
export function authorizeLanePathAccess(path, surface, cwd, context = {}) {
  if (!["path_read", "path_write"].includes(surface)) return { kind: "defer" };
  const repo = laneRepo(cwd, context);
  if (!repo || typeof path !== "string" || path.length === 0) return { kind: "defer" };
  const target = resolve(cwd, path);
  const pins = join(repo.root, "config", "versions.env");
  return canonicalPath(target) === target && target === pins
    ? { kind: "allow" }
    : { kind: "defer" };
}
function originIsBound(repo, boundOriginUrl) {
  if (!boundOriginUrl) return false;
  const fetchUrls = gitLines(repo.root, "remote", "get-url", "--all", "origin");
  const pushUrls = gitLines(repo.root, "remote", "get-url", "--push", "--all", "origin");
  return (
    fetchUrls?.length === 1 &&
    pushUrls?.length === 1 &&
    fetchUrls[0] === boundOriginUrl &&
    pushUrls[0] === boundOriginUrl
  );
}
function githubRepository(url) {
  const match = url.match(
    /^(?:https:\/\/github\.com\/|git@github\.com:)([^/]+\/[^/]+?)(?:\.git)?$/,
  );
  return match?.[1]?.toLowerCase();
}
function optionValue(words, ...options) {
  let value;
  for (let i = 0; i < words.length; i += 1) {
    const option = words[i];
    const exact = options.includes(option);
    const attached = options.find((candidate) => option.startsWith(`${candidate}=`));
    if (!exact && !attached) continue;
    const next = exact ? words[i + 1] : option.slice(attached.length + 1);
    if (!next || value !== undefined) return null;
    value = next;
    if (exact) i += 1;
  }
  return value;
}
function safeBodyFile(cwd, repo, value) {
  if (value === "-") return true;
  if (secretChecksumPath(value, cwd)) return false;
  const canonical = canonicalPath(resolve(cwd, value));
  return Boolean(canonical && insideOrEqual(repo.root, canonical));
}
function ownPullRequestNumber(
  cwd,
  repo,
  boundOriginUrl,
  program = "gh",
  inheritedEnv = process.env,
) {
  const origin = githubRepository(boundOriginUrl);
  if (!origin) return undefined;
  const env = Object.fromEntries(
    Object.entries({ ...process.env, ...inheritedEnv }).filter(
      ([name]) => !name.startsWith("GIT_"),
    ),
  );
  const result = spawnSync(
    program,
    [
      "pr",
      "view",
      repo.branch,
      "--repo",
      origin,
      "--json",
      "number,headRefName,headRepository,headRepositoryOwner",
    ],
    { cwd: cwd, encoding: "utf8", env: env, timeout: 5e3 },
  );
  if (result.error || result.status !== 0) return undefined;
  try {
    const data = JSON.parse(result.stdout);
    const headRepository =
      data.headRepository?.nameWithOwner ||
      (data.headRepositoryOwner?.login && data.headRepository?.name
        ? `${data.headRepositoryOwner.login}/${data.headRepository.name}`
        : undefined);
    return Number.isSafeInteger(data.number) &&
      data.number > 0 &&
      data.headRefName === repo.branch &&
      headRepository?.toLowerCase() === origin
      ? data.number
      : undefined;
  } catch {
    return undefined;
  }
}
function authorizeGhWorkflow(words, cwd, repo, boundOriginUrl, env = process.env) {
  if (
    !GH_PROGRAMS.has(words[0]) ||
    words[1] !== "pr" ||
    !originIsBound(repo, boundOriginUrl) ||
    (env.GH_HOST && env.GH_HOST.toLowerCase() !== "github.com")
  )
    return { kind: "defer" };
  const originRepository = githubRepository(boundOriginUrl);
  if (!originRepository) return { kind: "defer" };
  const action = words[2];
  const args = words.slice(3);
  if (action === "create") {
    const head = optionValue(args, "--head", "-H");
    const repoOption = optionValue(args, "--repo", "-R");
    const base = optionValue(args, "--base", "-B");
    const bodyFile = optionValue(args, "--body-file", "-F");
    if (
      head === null ||
      repoOption === null ||
      base === null ||
      bodyFile === null ||
      head !== repo.branch ||
      (repoOption === undefined && env.GH_REPO) ||
      (repoOption !== undefined &&
        repoOption.toLowerCase().replace(/\.git$/, "") !== originRepository) ||
      (bodyFile !== undefined && !safeBodyFile(cwd, repo, bodyFile))
    )
      return {
        kind: "defer",
      };
    if (base !== undefined && base !== (repo.defaultBranch ?? base)) return { kind: "defer" };
    const valueOptions = new Set([
      "--assignee",
      "-a",
      "--base",
      "-B",
      "--body",
      "-b",
      "--body-file",
      "-F",
      "--head",
      "-H",
      "--label",
      "-l",
      "--milestone",
      "-m",
      "--project",
      "-p",
      "--repo",
      "-R",
      "--reviewer",
      "-r",
      "--title",
      "-t",
    ]);
    const flags = new Set([
      "--draft",
      "-d",
      "--fill",
      "-f",
      "--fill-first",
      "--fill-verbose",
      "--no-maintainer-edit",
    ]);
    for (let i = 0; i < args.length; i += 1) {
      const option = args[i];
      if (flags.has(option)) continue;
      const assignment = [...valueOptions].find((candidate) => option.startsWith(`${candidate}=`));
      if (assignment) continue;
      if (!valueOptions.has(option) || !args[i + 1]) return { kind: "defer" };
      i += 1;
    }
    return { kind: "allow" };
  }
  if (["edit", "comment", "ready"].includes(action)) {
    const repoOption = optionValue(args, "--repo", "-R");
    const bodyFile = optionValue(args, "--body-file", "-F");
    const addedReviewer = optionValue(args, "--add-reviewer");
    if (
      repoOption === null ||
      bodyFile === null ||
      addedReviewer === null ||
      (addedReviewer !== undefined &&
        ![
          "copilot",
          "copilot-pull-request-reviewer",
          "copilot-pull-request-reviewer[bot]",
        ].includes(addedReviewer)) ||
      (repoOption !== undefined &&
        repoOption.toLowerCase().replace(/\.git$/, "") !== originRepository) ||
      (repoOption === undefined &&
        env.GH_REPO &&
        env.GH_REPO.toLowerCase().replace(/\.git$/, "") !== originRepository) ||
      (bodyFile !== undefined && !safeBodyFile(cwd, repo, bodyFile))
    )
      return { kind: "defer" };
    const values =
      action === "edit"
        ? [
            "--add-assignee",
            "--add-label",
            "--add-project",
            "--add-reviewer",
            "--body",
            "-b",
            "--body-file",
            "-F",
            "--base",
            "-B",
            "--milestone",
            "-m",
            "--remove-assignee",
            "--remove-label",
            "--remove-project",
            "--remove-reviewer",
            "--repo",
            "-R",
            "--title",
            "-t",
          ]
        : action === "comment"
          ? ["--body", "-b", "--body-file", "-F", "--repo", "-R"]
          : ["--repo", "-R"];
    const valueOptions = new Set(values);
    const flags = new Set(
      action === "edit" ? ["--remove-milestone"] : action === "ready" ? ["--undo"] : [],
    );
    let selected;
    for (let i = 0; i < args.length; i += 1) {
      const option = args[i];
      if (flags.has(option)) continue;
      const assignment = [...valueOptions].find((candidate) => option.startsWith(`${candidate}=`));
      if (assignment) continue;
      if (!option.startsWith("-")) {
        if (selected !== undefined || !/^\d+$/.test(option) || i !== 0) return { kind: "defer" };
        selected = Number(option);
        continue;
      }
      if (!valueOptions.has(option) || !args[i + 1]) return { kind: "defer" };
      i += 1;
    }
    return selected === undefined || selected === ownPullRequestNumber(cwd, repo, boundOriginUrl)
      ? { kind: "allow" }
      : { kind: "defer" };
  }
  return { kind: "defer" };
}
function authorizeOwnPrApi(words, cwd, repo, boundOriginUrl) {
  if (!GH_PROGRAMS.has(words[0]) || words[1] !== "api") return undefined;
  let endpoint, method;
  const fields = [];
  for (let i = 2; i < words.length; i += 1) {
    const token = words[i];
    if (token === "-X" || token === "--method") {
      if (method || !words[i + 1]) return { kind: "defer" };
      method = words[++i];
    } else if (token.startsWith("--method=")) {
      if (method) return { kind: "defer" };
      method = token.slice("--method=".length);
    } else if (token === "-f" || token === "--raw-field") {
      const field = words[++i];
      if (!field) return { kind: "defer" };
      fields.push(field);
    } else if (token.startsWith("-")) return { kind: "defer" };
    else if (!endpoint) endpoint = token;
    else return { kind: "defer" };
  }
  const normalizedEndpoint = endpoint?.replace(/^\//, "");
  method ||= fields.length > 0 ? "POST" : undefined;
  const reviewers = normalizedEndpoint?.match(
    /^repos\/([^/]+\/[^/]+)\/pulls\/(\d+)\/requested_reviewers$/,
  );
  const reply = normalizedEndpoint?.match(
    /^repos\/([^/]+\/[^/]+)\/pulls\/(\d+)\/comments\/(?:\d+|__PI_LITERAL_VALUE__)\/replies$/,
  );
  const match = reviewers ?? reply;
  if (!match) return undefined;
  if (
    !originIsBound(repo, boundOriginUrl) ||
    (process.env.GH_HOST && process.env.GH_HOST.toLowerCase() !== "github.com")
  )
    return { kind: "defer" };
  const origin = githubRepository(boundOriginUrl);
  if (
    !origin ||
    method?.toLowerCase() !== "post" ||
    match[1].toLowerCase() !== origin ||
    ownPullRequestNumber(cwd, repo, boundOriginUrl) !== Number(match[2])
  )
    return { kind: "defer" };
  if (reviewers)
    return fields.length === 1 &&
      /^reviewers\[\]=(?:copilot|copilot-pull-request-reviewer(?:\[bot\])?)$/.test(fields[0])
      ? { kind: "allow" }
      : { kind: "defer" };
  return fields.length === 1 && /^body=[^@].*/.test(fields[0])
    ? { kind: "allow" }
    : { kind: "defer" };
}
function workflowRunBelongsToLane(cwd, repo, boundOriginUrl, runId, jobId) {
  if (!originIsBound(repo, boundOriginUrl)) return false;
  const origin = githubRepository(boundOriginUrl);
  if (!origin) return false;
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  const result = spawnSync(
    "gh",
    ["api", `repos/${origin}/actions/runs/${runId}`, "--method", "GET"],
    { cwd: cwd, encoding: "utf8", env: env, timeout: 5e3 },
  );
  if (result.error || result.status !== 0) return false;
  let run;
  try {
    run = JSON.parse(result.stdout);
  } catch {
    return false;
  }
  if (run?.head_branch !== repo.branch || run?.head_repository?.full_name?.toLowerCase() !== origin)
    return false;
  if (!jobId) return true;
  const job = spawnSync("gh", ["api", `repos/${origin}/actions/jobs/${jobId}`, "--method", "GET"], {
    cwd: cwd,
    encoding: "utf8",
    env: env,
    timeout: 5e3,
  });
  if (job.error || job.status !== 0) return false;
  try {
    return JSON.parse(job.stdout)?.run_id === Number(runId);
  } catch {
    return false;
  }
}
function authorizeRunRerun(words, cwd, repo, boundOriginUrl, env = process.env) {
  if (
    !GH_PROGRAMS.has(words[0]) ||
    words[1] !== "run" ||
    words[2] !== "rerun" ||
    !/^[0-9]+$/.test(words[3] ?? "") ||
    (env.GH_HOST && env.GH_HOST.toLowerCase() !== "github.com")
  )
    return { kind: "defer" };
  const args = words.slice(4);
  const repoOption = optionValue(args, "--repo", "-R");
  const origin = githubRepository(boundOriginUrl);
  if (
    repoOption === null ||
    !repoOption ||
    repoOption.toLowerCase().replace(/\.git$/, "") !== origin ||
    !originIsBound(repo, boundOriginUrl)
  )
    return { kind: "defer" };
  let index = 0;
  let jobId;
  while (index < args.length) {
    const arg = args[index];
    if ((arg === "--repo" || arg === "-R") && args[index + 1]) {
      index += 2;
      continue;
    }
    if (arg.startsWith("--repo=") || (arg.startsWith("-R") && arg.length > 2)) {
      index += 1;
      continue;
    }
    if (arg === "--job" && /^[0-9]+$/.test(args[index + 1] ?? "") && jobId === undefined) {
      jobId = args[index + 1];
      index += 2;
      continue;
    }
    if (arg.startsWith("--job=") && /^[0-9]+$/.test(arg.slice(6)) && jobId === undefined) {
      jobId = arg.slice(6);
      index += 1;
      continue;
    }
    if (arg === "--failed") {
      index += 1;
      continue;
    }
    return { kind: "defer" };
  }
  return workflowRunBelongsToLane(cwd, repo, boundOriginUrl, words[3], jobId)
    ? { kind: "allow" }
    : { kind: "defer" };
}
function laneIdentityVariable(name) {
  return /^(?:LANE|REX)_[A-Z0-9_]+$/.test(name);
}
function secretLikeIdentityVariable(name) {
  return /(?:TOKEN|SECRET|KEY|PASS|CREDENTIAL|PRIVATE|AUTH|COOKIE|BEARER)/i.test(name);
}
function authorizeLaneVariableRead(words, cwd) {
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (!trustedReadOnlyProgram(words[0], base, cwd)) return undefined;
  if (base === "printenv") {
    if (words.length < 2) return undefined;
    const names = words.slice(1);
    return names.every(
      (name) =>
        /^(?:LANE|REX)_\*$/.test(name) ||
        (laneIdentityVariable(name) && !secretLikeIdentityVariable(name)),
    )
      ? { kind: "allow" }
      : { kind: "defer" };
  }
  if (base !== "echo" || words.length !== 2) return undefined;
  const variables = [...words[1].matchAll(/\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?/g)].map(
    (match) => match[1],
  );
  if (variables.length === 0) return undefined;
  return variables.every((name) => laneIdentityVariable(name) && !secretLikeIdentityVariable(name))
    ? { kind: "allow" }
    : { kind: "defer" };
}
function secretChecksumPath(value, cwd) {
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  const canonical = canonicalPath(target) ?? target;
  const canonicalHome = canonicalPath(homedir()) ?? homedir();
  const relativeHome = relative(canonicalHome, canonical).replaceAll("\\", "/");
  const homeRoots = [
    ".ssh",
    ".aws",
    ".azure",
    ".config/gcloud",
    ".kube",
    ".docker",
    ".config/google-chrome",
    ".config/chromium",
    ".mozilla",
  ];
  const basename = canonical.replace(/\\/g, "/").split("/").at(-1)?.toLowerCase() ?? "";
  if (basename === ".env.example" || basename.endsWith(".env.example")) return false;
  return (
    homeRoots.some((root) => relativeHome === root || relativeHome.startsWith(`${root}/`)) ||
    /\.env(?:\.|$)/i.test(basename) ||
    /\.(?:pem|key)$/i.test(basename) ||
    ["auth.json", ".netrc", ".git-credentials"].includes(basename) ||
    relativeHome.startsWith(".config/gh/")
  );
}
function laneReceiptPaths(context) {
  const match = context.sessionName?.match(/^([a-z0-9][a-z0-9-]*)-(\d+)$/);
  if (!match) return undefined;
  const laneRoot = join(homedir(), ".developerlanes", match[1], "lanes");
  return {
    project: match[1],
    number: Number(match[2]),
    laneRoot: laneRoot,
    launchPath: join(laneRoot, `${Number(match[2])}-launch.json`),
    promptRoot: join(laneRoot, "prompts"),
  };
}
function ownLaneFiles(repo, context, paths) {
  try {
    const limit = 65536;
    const fd = openSync(
      paths.launchPath,
      constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0),
    );
    let receipt;
    try {
      const metadata = fstatSync(fd);
      if (!metadata.isFile() || metadata.size > limit) return undefined;
      const buffer = Buffer.alloc(limit + 1);
      let length = 0;
      while (length < buffer.length) {
        const count = readSync(fd, buffer, length, buffer.length - length, null);
        if (count === 0) break;
        length += count;
      }
      if (length > limit) return undefined;
      receipt = JSON.parse(buffer.subarray(0, length).toString("utf8"));
    } finally {
      closeSync(fd);
    }
    if (
      receipt.project !== paths.project ||
      Number(receipt.lane) !== paths.number ||
      receipt.name !== context.sessionName ||
      receipt.branch !== repo.branch ||
      realpathSync(receipt.worktree) !== repo.root ||
      !/^[0-9a-f]{64}$/.test(receipt.prompt_sha256)
    )
      return undefined;
    const promptPath = join(paths.promptRoot, `${receipt.prompt_sha256}.md`);
    const canonicalLaneRoot = realpathSync(paths.laneRoot);
    if (
      canonicalPath(paths.launchPath) !== paths.launchPath ||
      canonicalPath(promptPath) !== promptPath ||
      !inside(canonicalLaneRoot, realpathSync(promptPath))
    )
      return undefined;
    return { launchPath: paths.launchPath, promptPath: promptPath };
  } catch {
    return undefined;
  }
}
function checksumOperands(base, args) {
  if (base === "shasum") {
    if (args[0] === "-a" && args[1] === "256") args = args.slice(2);
    else if (args[0] === "-a256") args = args.slice(1);
    else return undefined;
  }
  if (args[0] === "--") args = args.slice(1);
  return args.some((arg) => arg.startsWith("-")) ? undefined : args;
}
function authorizeChecksum(words, cwd, repo, context) {
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (!["sha256sum", "shasum"].includes(base)) return undefined;
  // Settle the verdict here: a looser wrapper rule must not pick up an untrusted program.
  if (!trustedReadOnlyProgram(words[0], base, cwd)) return { kind: "defer" };
  const operands = checksumOperands(base, words.slice(1));
  if (!operands?.length) return { kind: "defer" };
  const paths = laneReceiptPaths(context);
  if (!paths) return { kind: "defer" };
  const targets = operands.map((operand) =>
    operand.startsWith("~/") ? join(homedir(), operand.slice(2)) : resolve(cwd, operand),
  );
  for (const target of targets) {
    const promptRelative = relative(paths.promptRoot, target);
    if (target !== paths.launchPath && !/^[0-9a-f]{64}\.md$/.test(promptRelative))
      return { kind: "defer" };
  }
  const owned = ownLaneFiles(repo, context, paths);
  if (!owned) return { kind: "defer" };
  for (const target of targets) {
    if (![owned.promptPath, owned.launchPath].includes(target)) return { kind: "defer" };
    try {
      accessSync(target, constants.R_OK);
      if (lstatSync(target).isSymbolicLink() || !statSync(target).isFile())
        return { kind: "defer" };
    } catch {
      return { kind: "defer" };
    }
  }
  return { kind: "allow" };
}
const XARGS_READERS = new Set([
  "sha256sum",
  "shasum",
  "md5sum",
  "ls",
  "wc",
  "stat",
  "file",
  "head",
  "cat",
  "grep",
  "rg",
]);
function readOnlyXargs(command, cwd, fromFind = false) {
  const words = shellWords(command);
  if (
    !words ||
    !commandMatches(words[0], ["xargs"]) ||
    !trustedReadOnlyProgram(words[0], "xargs", cwd)
  )
    return false;
  let i = 1;
  let nul = false;
  while (words[i]?.startsWith("-")) {
    const option = words[i++];
    if (option === "--") break;
    if (/^-[0r]+$/.test(option)) {
      nul ||= option.includes("0");
      continue;
    }
    if (option === "--null") {
      nul = true;
      continue;
    }
    if (option === "--no-run-if-empty") continue;
    if (/^-[nP][0-9]+$/.test(option)) continue;
    if (
      ["-n", "-P", "--max-args", "--max-procs"].includes(option) &&
      /^[0-9]+$/.test(words[i] ?? "")
    ) {
      i++;
      continue;
    }
    if (
      !fromFind &&
      ["-d", "--delimiter"].includes(option) &&
      /^(?:[\x20-\x7e]|\\[0abfnrtv\\])$/.test(words[i] ?? "")
    ) {
      i++;
      continue;
    }
    return false;
  }
  const program = words[i++];
  const base = program?.split("/").at(-1);
  if (
    !XARGS_READERS.has(base) ||
    !commandMatches(program, [base]) ||
    !trustedReadOnlyProgram(program, base, cwd)
  )
    return false;
  if (fromFind && !nul) return false;
  const args = words.slice(i);
  if (["sha256sum", "shasum", "md5sum"].includes(base))
    return checksumOperands(base, args) !== undefined;
  const endOfOptions = args.indexOf("--");
  const options = endOfOptions === -1 ? args : args.slice(0, endOfOptions);
  if (base === "file")
    return options.every((arg) => !arg.startsWith("-") || /^-[bhiLN]+$/.test(arg));
  // An option expecting a value (e.g. -e) can consume `--` as data.
  // Check all fixed argv, even after a possible separator, rather than guessing
  // whether rg will treat an executable-helper flag as an operand.
  if (base === "rg")
    return (
      !process.env.RIPGREP_CONFIG_PATH &&
      !args.some((arg) => {
        const name = arg.split("=", 1)[0];
        return (
          /^-[^-]*z/.test(arg) ||
          (name.length > 2 &&
            name.startsWith("--") &&
            ["--pre", "--pre-glob", "--hostname-bin", "--search-zip", "--exec"].some((flag) =>
              flag.startsWith(name),
            ))
        );
      })
    );
  return true;
}
function readOnlyFindXargsPipeline(command, cwd) {
  const separators = [];
  const units = splitShellChain(command, separators);
  if (units?.length !== 2 || separators.length !== 1 || separators[0] !== "|") return undefined;
  const find = shellWords(units[0]);
  // Only this producer proves every NUL-delimited operand starts with the
  // literal root, not '-'. Do not infer options from arbitrary pipeline data.
  if (
    find?.length !== 5 ||
    !commandMatches(find[0], ["find"]) ||
    !trustedReadOnlyProgram(find[0], "find", cwd) ||
    !find[1] ||
    find[1].startsWith("-") ||
    ["!", "(", ")", ","].includes(find[1]) ||
    find[2] !== "-type" ||
    find[3] !== "f" ||
    find[4] !== "-print0"
  )
    return undefined;
  return readOnlyXargs(units[1], cwd, true) ? units[1] : undefined;
}
// Keep the Bash extraction tripwires. A glob such as `unzip -l *` cannot
// distinguish a literal archive operand from additional options or expansion.
function authorizeArchiveListing(command, cwd) {
  const words = shellWords(command);
  if (words?.length !== 3) return undefined;
  const [program, flags, archive] = words;
  const base = program.replace(/\\/g, "/").split("/").at(-1);
  if (
    !["tar", "unzip"].includes(base) ||
    !archive ||
    archive.startsWith("-") ||
    !trustedReadOnlyProgram(program, base, cwd)
  )
    return undefined;
  if (base === "unzip" && flags === "-l" && !process.env.UNZIP && !process.env.UNZIPOPT)
    return { kind: "allow" };
  // Tar's file operand must be local, and only listing/compression flags are allowed.
  if (
    base === "tar" &&
    /^-?[zjJv]*t[zjJv]*f$/.test(flags) &&
    !archive.includes(":") &&
    !process.env.TAR_OPTIONS
  )
    return { kind: "allow" };
  return undefined;
}
function authorizePush(words, repo, boundOriginUrl, pushBranchValue) {
  if (
    !repo.defaultBranch ||
    !originIsBound(repo, boundOriginUrl) ||
    !repo.pushConfigReadable ||
    repo.followTags ||
    repo.recurseSubmodules ||
    repo.mirrorOrigin
  )
    return { kind: "defer" };
  const args = words.slice(2).filter((arg) => arg !== "--dry-run" && arg !== "-n");
  const branch = repo.branch;
  const pushBranch = validPushBranch(pushBranchValue, repo);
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
    if (
      [
        branchRemoteRead,
        branchMergeRead,
        branchPushRemoteRead,
        pushRemoteRead,
        pushDefaultRead,
      ].some((read) => read.state === "failed")
    )
      return { kind: "defer" };
    const value = (read) => (read.state === "value" ? read.lines[0] : undefined);
    const pushDefault = value(pushDefaultRead);
    const effectivePushRemote =
      value(branchPushRemoteRead) ?? value(pushRemoteRead) ?? value(branchRemoteRead);
    if (
      value(branchRemoteRead) !== "origin" ||
      value(branchMergeRead) !== `refs/heads/${branch}` ||
      effectivePushRemote !== "origin" ||
      (pushDefault !== undefined && !["simple", "current", "upstream"].includes(pushDefault)) ||
      remotePushRefspec.length > 0
    )
      return {
        kind: "defer",
      };
    const upstream = git(repo.root, "rev-parse", "--verify", `refs/remotes/origin/${branch}`);
    return upstream ? { kind: "allow" } : { kind: "defer" };
  }
  let refspec;
  const setsUpstream =
    args.length === 3 && (args[0] === "-u" || args[0] === "--set-upstream") && args[1] === "origin";
  if (args.length === 2 && args[0] === "origin") refspec = args[1];
  if (setsUpstream) refspec = args[2];
  if (refspec === "HEAD") refspec = branch;
  if (refspec === safeRefspec) return { kind: "allow" };
  if (
    setsUpstream &&
    pushBranch &&
    laneDestination(
      refspec?.includes(":") ? refspec.slice(refspec.indexOf(":") + 1) : refspec,
      undefined,
      pushBranch,
    )
  )
    return { kind: "defer" };
  if (
    pushBranch &&
    refspec === pushBranch &&
    barePushBranchIsSafe(repo, pushBranch) &&
    remotePushRefspec.length === 0 &&
    (gitReadFirst(configRead(repo.root, "push.default")) !== "upstream" ||
      laneDestination(
        gitReadFirst(configRead(repo.root, `branch.${pushBranch}.merge`)),
        branch,
        pushBranch,
      ))
  )
    return { kind: "allow" };
  if (
    pushBranch &&
    [
      `${branch}:${pushBranch}`,
      `${branch}:refs/heads/${pushBranch}`,
      `HEAD:${pushBranch}`,
      `HEAD:refs/heads/${pushBranch}`,
      `${pushBranch}:refs/heads/${pushBranch}`,
    ].includes(refspec)
  )
    return { kind: "allow" };
  return refspec === branch && remotePushRefspec.length === 0
    ? { kind: "allow" }
    : { kind: "defer" };
}
function scratchIdentityKey(context, repo) {
  const backendKey = laneSessionBackendKey(context.env ?? process.env);
  if (!context.sessionId || !context.sessionName || !backendKey) return undefined;
  return JSON.stringify([context.sessionId, context.sessionName, backendKey, repo.root]);
}
function ownLaneTempPath(value, cwd, context) {
  if (
    !LANE_SESSION_NAME.test(context.sessionName ?? "") ||
    /[\0\r\n*?\[\]{}$`!]/.test(value) ||
    value.split(/[\\/]/).includes("..") ||
    (value.startsWith("~") && !value.startsWith("~/"))
  )
    return false;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  for (const base of [resolve(tmpdir()), resolve(homedir(), "lanes-test")]) {
    const baseRelative = relative(base, target);
    if (
      !baseRelative ||
      baseRelative === ".." ||
      baseRelative.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) ||
      isAbsolute(baseRelative)
    )
      continue;
    const parts = baseRelative.split(/[\\/]/);
    const name = parts[0];
    const owned = name === context.sessionName || name.startsWith(`${context.sessionName}-`);
    if (!owned) continue;
    if (
      parts.some((part) => part.toLowerCase() === ".git") ||
      (base !== resolve(tmpdir()) &&
        (() => {
          try {
            return lstatSync(base).isSymbolicLink();
          } catch {
            return false;
          }
        })())
    )
      return false;
    let cursor = target;
    let found;
    for (;;) {
      try {
        const stat = lstatSync(cursor);
        if (stat.isSymbolicLink()) return false;
        found = { cursor: cursor, canonical: realpathSync(cursor), stat: stat };
        break;
      } catch {
        const parent = resolve(cursor, "..");
        if (parent === cursor) return false;
        cursor = parent;
      }
    }
    let canonicalBase;
    try {
      canonicalBase = realpathSync(base);
    } catch {
      return false;
    }
    const canonicalRelative = relative(canonicalBase, found.canonical);
    const lexicalRelative = relative(base, found.cursor);
    if (
      canonicalRelative !== lexicalRelative ||
      canonicalRelative.split(/[\\/]/).includes("..") ||
      isAbsolute(canonicalRelative)
    )
      return false;
    for (let component = found.cursor; component !== base; component = resolve(component, "..")) {
      const stat = lstatSync(component);
      if (
        stat.isSymbolicLink() ||
        (typeof process.getuid === "function" && stat.uid !== process.getuid())
      )
        return false;
    }
    return true;
  }
  return false;
}
function venvCommandTarget(words) {
  let start = 0;
  const base = words[0].replace(/\\/g, "/").split("/").at(-1);
  if (base === "uv" && words[1] === "venv" && ["uv", "/usr/bin/uv", "/bin/uv"].includes(words[0]))
    start = 2;
  else if (
    ["python", "python3"].includes(base) &&
    words[1] === "-m" &&
    words[2] === "venv" &&
    [base, `/usr/bin/${base}`, `/bin/${base}`].includes(words[0])
  )
    start = 3;
  else if (
    (base === "uv" && words[1] === "venv") ||
    (["python", "python3"].includes(base) && words[1] === "-m" && words[2] === "venv")
  )
    return null;
  else return undefined;
  const targets = [];
  for (let i = start; i < words.length; i += 1) {
    const word = words[i];
    if (word === "--") targets.push(...words.slice(i + 1));
    else if (word === "--prompt") {
      if (!words[i + 1]) return null;
      i += 1;
    } else if (
      word === "--python" ||
      word === "-p" ||
      word.startsWith("--python=") ||
      (base === "uv" && /^-p.+/.test(word))
    )
      return null;
    else if (!word.startsWith("-")) targets.push(word);
    else if (
      ![
        "--seed",
        "--clear",
        "--allow-existing",
        "--system-site-packages",
        "--copies",
        "--without-pip",
        "--upgrade-deps",
      ].includes(word)
    )
      return null;
  }
  return targets.length === 1 ? targets[0] : null;
}
function activeVenvPip(token, cwd, repo, context) {
  if (!["pip", "pip3"].includes(token)) return undefined;
  const active = context.env?.VIRTUAL_ENV;
  if (!active || !(ownLaneTempPath(active, cwd, context) || ownedVenvRoot(active, cwd, repo)))
    return undefined;
  const pathEntries = (context.env?.PATH ?? process.env.PATH ?? "").split(delimiter);
  for (const entry of pathEntries) {
    const candidate = resolve(cwd, entry, token);
    try {
      const canonical = realpathSync(candidate);
      if (!statSync(canonical).isFile()) continue;
      accessSync(canonical, constants.X_OK);
      return ownedVenvInterpreter(candidate, cwd, repo) || ownLaneTempPath(candidate, cwd, context)
        ? candidate
        : undefined;
    } catch {}
  }
  return undefined;
}
function ownedVenvPath(value, cwd, repo, allowMissing = false) {
  if (!value || /[\0\r\n*?\[\]{}$`!]/.test(value) || value.split(/[\\/]/).includes(".."))
    return false;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  const relativeTarget = relative(repo.root, target);
  if (
    !relativeTarget ||
    isAbsolute(relativeTarget) ||
    relativeTarget.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) ||
    relativeTarget.split(/[\\/]/, 2)[0] !== ".venv"
  )
    return false;
  let cursor = repo.root;
  for (const component of relativeTarget.split(/[\\/]/)) {
    cursor = resolve(cursor, component);
    let stat;
    try {
      stat = lstatSync(cursor);
    } catch (error) {
      return allowMissing && error?.code === "ENOENT";
    }
    if (stat.isSymbolicLink()) return false;
  }
  return true;
}
function ownedVenvRoot(value, cwd, repo) {
  if (!ownedVenvPath(value, cwd, repo)) return false;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  return relative(repo.root, target) === ".venv" && statSync(target).isDirectory();
}
function ownedVenvTarget(value, cwd, repo) {
  if (!ownedVenvPath(value, cwd, repo, true)) return false;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  return relative(repo.root, target) === ".venv";
}
function ownedVenvInterpreter(value, cwd, repo) {
  const basename = value?.split(/[\\/]/).at(-1);
  if (!value || !["python", "python3", "pip", "pip3"].includes(basename)) return false;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  if (
    !ownedVenvPath(resolve(target, ".."), cwd, repo) ||
    (["pip", "pip3"].includes(basename) && !ownedVenvPath(target, cwd, repo))
  )
    return false;
  try {
    return statSync(target).isFile();
  } catch {
    return false;
  }
}
function localInstallPathAllowed(value, cwd, repo, context) {
  const base =
    value.includes("@") && /^(?:git\+|https?:|ssh:)/.test(value) ? "" : value.replace(/\[.*$/, "");
  if (!base.startsWith(".") && !base.startsWith("/") && !base.startsWith("~"))
    return !base.includes("/") || /^(?:git\+|https?:|ssh:)/.test(value);
  try {
    const target = resolve(cwd, base);
    const canonical = canonicalPath(target);
    return (
      Boolean(canonical && insideOrEqual(repo.root, canonical)) ||
      ownLaneTempPath(base, cwd, context)
    );
  } catch {
    return false;
  }
}
function trustedRoutineProgram(token, base, cwd, context, allowOwned = false) {
  return (
    token === base ||
    token === `/usr/bin/${base}` ||
    token === `/bin/${base}` ||
    (allowOwned && ownLaneTempPath(token, cwd, context))
  );
}
function authorizeTempRoutine(command, cwd, repo, context, forms) {
  const words = forms.strictShell
    ? stripLiteralEnvironment(forms.strictShell)
    : forms.simpleWithHome
      ? stripLiteralEnvironment(forms.simpleWithHome)
      : undefined;
  if (!words || words.includes(OUTPUT_REDIRECT_TOKEN)) return undefined;
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  const target = venvCommandTarget(words);
  if (target !== undefined)
    return target && (ownLaneTempPath(target, cwd, context) || ownedVenvTarget(target, cwd, repo))
      ? { kind: "allow" }
      : { kind: "defer" };
  if (base === "mkdir") {
    if (!trustedRoutineProgram(words[0], "mkdir", cwd, context)) return { kind: "defer" };
    let operands = words.slice(1);
    while (["-p", "--parents"].includes(operands[0])) operands.shift();
    if (operands[0] === "--") operands.shift();
    return operands.length > 0 &&
      operands.every((word) => !word.startsWith("-") && ownLaneTempPath(word, cwd, context))
      ? { kind: "allow" }
      : { kind: "defer" };
  }
  let install = -1;
  let interpreter;
  if (
    (base === "python" || base === "python3") &&
    words[1] === "-m" &&
    words[2] === "pip" &&
    words[3] === "install"
  ) {
    install = 4;
    interpreter = trustedRoutineProgram(words[0], base, cwd, context, true)
      ? words[0]
      : ownedVenvInterpreter(words[0], cwd, repo)
        ? words[0]
        : undefined;
  } else if (["pip", "pip3"].includes(base) && words[1] === "install") {
    install = 2;
    interpreter =
      ownLaneTempPath(words[0], cwd, context) || ownedVenvInterpreter(words[0], cwd, repo)
        ? words[0]
        : activeVenvPip(words[0], cwd, repo, context);
  } else if (
    base === "uv" &&
    words[1] === "pip" &&
    words[2] === "install" &&
    trustedRoutineProgram(words[0], "uv", cwd, context)
  ) {
    if (context.env?.UV_PYTHON || context.env?.UV_SYSTEM_PYTHON) return { kind: "defer" };
    install = 3;
    for (let i = install; i < words.length; i += 1) {
      if (words[i] === "--python" && words[i + 1]) interpreter = words[++i];
      else if (words[i].startsWith("--python=")) interpreter = words[i].slice(9);
    }
    interpreter ||= context.env?.VIRTUAL_ENV;
  } else return undefined;
  const interpreterPath =
    base === "uv" && interpreter && !interpreter.includes("bin/")
      ? `${interpreter.replace(/\/$/, "")}/bin/python`
      : interpreter;
  if (
    !interpreterPath ||
    !(
      ownLaneTempPath(interpreterPath, cwd, context) ||
      ownedVenvInterpreter(interpreterPath, cwd, repo)
    )
  )
    return { kind: "defer" };
  const writeOptions = new Set([
    "--target",
    "-t",
    "--prefix",
    "--root",
    "--cache-dir",
    "--log",
    "--report",
    "--log-file",
  ]);
  const readOptions = new Set(["-e", "--editable", "-r", "--requirement", "-c", "--constraint"]);
  const flags = new Set([
    "-q",
    "-qq",
    "-v",
    "-vv",
    "-U",
    "--upgrade",
    "--pre",
    "--no-deps",
    "--no-cache",
    "--no-build-isolation",
    "--no-compile",
    "--compile",
    "--prefer-binary",
    "--refresh",
    "--strict",
  ]);
  for (let i = install; i < words.length; i += 1) {
    const word = words[i];
    if (word === "--python" || word.startsWith("--python=")) {
      if (word === "--python") i += 1;
      continue;
    }
    const attachedWrite = [...writeOptions].find((option) =>
      option.startsWith("--")
        ? word.startsWith(`${option}=`)
        : word.length > option.length && word.startsWith(option),
    );
    const attachedRead = [...readOptions].find((option) =>
      option.startsWith("--")
        ? word.startsWith(`${option}=`)
        : word.length > option.length && word.startsWith(option),
    );
    if (writeOptions.has(word) || attachedWrite) {
      const value = writeOptions.has(word)
        ? words[++i]
        : word.slice(attachedWrite.length + (word[attachedWrite.length] === "=" ? 1 : 0));
      if (!value || !ownLaneTempPath(value, cwd, context)) return { kind: "defer" };
      continue;
    }
    if (readOptions.has(word) || attachedRead) {
      const value = readOptions.has(word)
        ? words[++i]
        : word.slice(attachedRead.length + (word[attachedRead.length] === "=" ? 1 : 0));
      if (!value || !localInstallPathAllowed(value, cwd, repo, context)) return { kind: "defer" };
      continue;
    }
    if (flags.has(word) || /^-(?:q+|v+)$/.test(word)) continue;
    if (word.startsWith("-")) return { kind: "defer" };
    if (!localInstallPathAllowed(word, cwd, repo, context)) return { kind: "defer" };
  }
  return { kind: "allow" };
}
function containsGitMetadata(root) {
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
function ownedTransferPath(value, cwd, repo, context) {
  if (
    !value ||
    /[\0\r\n*?\[\]{}$`!]/.test(value) ||
    value.split(/[\\/]/).some((part) => part === ".." || part.toLowerCase() === ".git") ||
    (value.startsWith("~") && !value.startsWith("~/"))
  )
    return false;
  if (ownLaneTempPath(value, cwd, context)) return true;
  const target = value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
  if (!inside(repo.root, target)) return false;
  let cursor = target;
  for (;;) {
    try {
      const stat = lstatSync(cursor);
      if (stat.isSymbolicLink()) return false;
      break;
    } catch {
      const parent = resolve(cursor, "..");
      if (parent === cursor) return false;
      cursor = parent;
    }
  }
  const canonical = canonicalPath(cursor);
  const canonicalRelative = canonical ? relative(repo.root, canonical) : undefined;
  return Boolean(
    canonical &&
      insideOrEqual(repo.root, canonical) &&
      !canonicalRelative?.split(/[\\/]/).some((part) => part.toLowerCase() === ".git"),
  );
}
function resolveOwnedTransferPath(value, cwd) {
  return value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
}
function containsUnsafeMoveEntry(root) {
  try {
    for (const entry of readdirSync(root, { withFileTypes: true })) {
      if (entry.name.toLowerCase() === ".git" || entry.isSymbolicLink()) return true;
      if (entry.isDirectory()) {
        const nested = containsUnsafeMoveEntry(join(root, entry.name));
        if (nested !== false) return nested;
      }
    }
    return false;
  } catch {
    return undefined;
  }
}
function authorizeOwnedTransfer(words, cwd, repo, context) {
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (
    !["mv", "cp"].includes(base) ||
    ![base, `/usr/bin/${base}`, `/bin/${base}`].includes(words[0])
  )
    return undefined;
  const operands = words.slice(1);
  if (operands[0] === "--") operands.shift();
  if (
    operands.length !== 2 ||
    operands.some((operand) => operand.startsWith("-")) ||
    !operands.every((operand) => ownedTransferPath(operand, cwd, repo, context))
  )
    return { kind: "defer" };
  if (base === "mv") {
    try {
      const source = resolveOwnedTransferPath(operands[0], cwd);
      if (statSync(source).isDirectory() && containsUnsafeMoveEntry(source) !== false)
        return { kind: "defer" };
    } catch {
      return { kind: "defer" };
    }
  } else {
    const destination = resolveOwnedTransferPath(operands[1], cwd);
    try {
      if (
        statSync(destination).isDirectory() &&
        !ownedTransferPath(
          join(destination, operands[0].replace(/.*[\\/]/, "")),
          cwd,
          repo,
          context,
        )
      )
        return { kind: "defer" };
    } catch {}
  }
  return { kind: "allow" };
}
function authorizeUnpushedAmend(words, cwd, repo, context) {
  if (!gitSubcommandIs(words, "commit")) return undefined;
  const invocation = parseGitC(words, cwd, repo);
  if (!invocation) return { kind: "defer" };
  const args = invocation.words.slice(2);
  if (args.length !== 2 || !args.includes("--amend") || !args.includes("--no-edit"))
    return { kind: "defer" };
  if (!originIsBound(repo, context.boundOriginUrl)) return { kind: "defer" };
  const configuredRemote = configRead(repo.root, `branch.${repo.branch}.remote`);
  const configuredMerge = configRead(repo.root, `branch.${repo.branch}.merge`);
  if ([configuredRemote, configuredMerge].some((read) => read.state === "failed"))
    return { kind: "defer" };
  if ((configuredRemote.state === "unset") !== (configuredMerge.state === "unset"))
    return { kind: "defer" };
  const remote = configuredRemote.state === "value" ? configuredRemote.lines[0] : "origin";
  const ref =
    configuredMerge.state === "value" ? configuredMerge.lines[0] : `refs/heads/${repo.branch}`;
  if (remote !== "origin" || !ref?.startsWith("refs/heads/") || ref.includes(".."))
    return { kind: "defer" };
  const refs = new Set([ref, `refs/heads/${repo.branch}`]);
  if (context.pushBranch) refs.add(`refs/heads/${context.pushBranch}`);
  const head = git(repo.root, "rev-parse", "--verify", "HEAD^{commit}");
  if (!head) return { kind: "defer" };
  const lookup = gitProcess(repo.root, "ls-remote", "--refs", "origin");
  if (lookup.error || lookup.status !== 0) return { kind: "defer" };
  const ownPullRequest = ownPullRequestNumber(cwd, repo, context.boundOriginUrl);
  const publishedCommits = new Set();
  for (const line of lookup.stdout.split("\n").filter(Boolean)) {
    const published = line.match(/^([0-9a-f]{40,64})\t([^\s]+)$/);
    if (
      !published ||
      refs.has(published[2]) ||
      published[1] === head ||
      (ownPullRequest && published[2].startsWith(`refs/pull/${ownPullRequest}/`))
    )
      return { kind: "defer" };
    publishedCommits.add(published[1]);
  }
  for (const published of publishedCommits) {
    const object = gitProcess(repo.root, "cat-file", "-e", `${published}^{commit}`);
    if (object.error || ![0, 128].includes(object.status)) return { kind: "defer" };
    if (object.status === 128) continue;
    const ancestry = gitProcess(repo.root, "merge-base", "--is-ancestor", head, published);
    if (ancestry.error || ancestry.status !== 1) return { kind: "defer" };
  }
  return { kind: "allow" };
}
function authorizeRemove(words, cwd, repo, context, restrictRecursiveToOwnedRoots = false) {
  const operands = words.slice(1);
  let recursive = false;
  let force = false;
  while (operands[0]?.startsWith("-")) {
    const options = operands.shift();
    if (options === "--") break;
    if (!options || !/^-(r|R|f|rf|fr|rR|Rf|fR|Rr|rRf|rfR|Rrf|Rfr|frR|fRr)$/.test(options))
      return { kind: "defer" };
    recursive ||= /[rR]/.test(options);
    force ||= /f/.test(options);
  }
  if (operands.length === 0) return { kind: "defer" };
  const identityKey = scratchIdentityKey(context, repo);
  const registered = identityKey ? scratchRoots().get(identityKey) : undefined;
  for (const operand of operands) {
    if (
      operand.split(/[\\/]/).includes("..") ||
      (operand.startsWith("~") && !operand.startsWith("~/"))
    )
      return { kind: "defer" };
    try {
      const target =
        operand === "~"
          ? homedir()
          : operand.startsWith("~/")
            ? join(homedir(), operand.slice(2))
            : resolve(cwd, operand);
      const worktreePath = relative(repo.root, target);
      if (
        worktreePath !== "" &&
        inside(repo.root, target) &&
        worktreePath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git")
      )
        return { kind: "defer" };
      let stat;
      try {
        stat = lstatSync(target);
      } catch {
        if (recursive && force && ownLaneTempPath(operand, cwd, context)) continue;
        return { kind: "defer" };
      }
      if (stat.isSymbolicLink()) return { kind: "defer" };
      if (stat.isDirectory() && !recursive) return { kind: "defer" };
      if (stat.isDirectory() && recursive && containsGitMetadata(target) !== false)
        return {
          kind: "defer",
        };
      const canonical = realpathSync(target);
      const lexicalInsideWorktree = inside(repo.root, target);
      const canonicalWorktreePath = relative(repo.root, canonical);
      if (
        lexicalInsideWorktree &&
        canonicalWorktreePath.split(/[\\/]/).some((component) => component.toLowerCase() === ".git")
      )
        return { kind: "defer" };
      const inWorktree = lexicalInsideWorktree && inside(repo.root, canonical);
      const configuredScratchRoot = resolve(homedir(), "lanes-test");
      const canonicalScratchRoot = canonicalPath(configuredScratchRoot);
      const laneScratchRoot =
        canonicalScratchRoot === configuredScratchRoot ? canonicalScratchRoot : undefined;
      const scratchRelative = laneScratchRoot ? relative(laneScratchRoot, target) : "";
      const scratchName = scratchRelative.split(/[\\/]/, 1)[0];
      const conventionalScratch = Boolean(
        laneScratchRoot &&
          scratchName &&
          (scratchName === context.sessionName ||
            scratchName.startsWith(`${context.sessionName}-`)) &&
          inside(laneScratchRoot, target),
      );
      const conventionalRoot = conventionalScratch
        ? resolve(laneScratchRoot, scratchName)
        : undefined;
      const conventionalCanonical = conventionalRoot ? realpathSync(conventionalRoot) : undefined;
      const conventionalStats = conventionalRoot ? statSync(conventionalRoot) : undefined;
      const conventionalPath = conventionalRoot ? relative(conventionalRoot, target) : "";
      const conventionalCanonicalPath = conventionalRoot
        ? relative(conventionalRoot, canonical)
        : "";
      const inConventionalScratch = Boolean(
        conventionalRoot &&
          conventionalCanonical === conventionalRoot &&
          conventionalStats?.isDirectory() &&
          (typeof process.getuid !== "function" || conventionalStats.uid === process.getuid()) &&
          !conventionalPath
            .split(/[\\/]/)
            .some((component) => component.toLowerCase() === ".git") &&
          !conventionalCanonicalPath
            .split(/[\\/]/)
            .some((component) => component.toLowerCase() === ".git") &&
          inside(conventionalRoot, target) &&
          inside(conventionalRoot, canonical),
      );
      const inScratch =
        inConventionalScratch ||
        [...(registered?.entries() ?? [])].some(([root, grant]) => {
          const lexicalScratchPath = relative(root, target);
          const canonicalScratchPath = relative(root, canonical);
          if (
            !inside(root, target) ||
            !inside(root, canonical) ||
            lexicalScratchPath
              .split(/[\\/]/)
              .some((component) => component.toLowerCase() === ".git") ||
            canonicalScratchPath
              .split(/[\\/]/)
              .some((component) => component.toLowerCase() === ".git")
          )
            return false;
          try {
            const current = statSync(root);
            const held = fstatSync(grant.handle);
            return (
              current.dev === grant.device &&
              current.ino === grant.inode &&
              held.dev === grant.device &&
              held.ino === grant.inode
            );
          } catch {
            return false;
          }
        });
      const inOwnedVenv = ownedVenvPath(operand, cwd, repo, true);
      if (restrictRecursiveToOwnedRoots && recursive && force) {
        if (!inScratch && !inOwnedVenv && !ownLaneTempPath(operand, cwd, context))
          return { kind: "defer" };
      } else if (!inWorktree && !inScratch && !ownLaneTempPath(operand, cwd, context))
        return { kind: "defer" };
    } catch {
      return { kind: "defer" };
    }
  }
  return { kind: "allow" };
}
function stripLiteralEnvironment(words) {
  const remaining = [...words];
  const assignment = /^([A-Za-z_][A-Za-z0-9_]*)=[A-Za-z0-9_./:+,@~^-]*$/;
  const safeName = (name) =>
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
      if (!match || !safeName(match[1])) break;
      remaining.shift();
      count += 1;
    }
    return count;
  };
  if (remaining[0] && ENV_PROGRAMS.has(remaining[0])) {
    remaining.shift();
    if (consumeAssignments() === 0) return undefined;
  } else consumeAssignments();
  return remaining.length > 0 && !assignment.test(remaining[0]) ? remaining : undefined;
}
function unwrapRoutineWrapper(words) {
  let remaining = [...words],
    wrapped = false;
  for (let count = 0; count < 8; count += 1) {
    const program = remaining[0];
    if (program && ENV_PROGRAMS.has(program)) {
      wrapped = true;
      remaining.shift();
      let option = false;
      while (remaining[0]) {
        const assignment = remaining[0].match(/^([A-Za-z_][A-Za-z0-9_]*)=/);
        if (assignment) {
          if (/^(?:PATH|GIT_|GH_|LD_|DYLD_|NODE_OPTIONS$|PYTHONPATH$)/.test(assignment[1]))
            return undefined;
          remaining.shift();
          option = true;
          continue;
        }
        if (remaining[0] === "-u" || remaining[0] === "--unset") {
          if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(remaining[1] ?? "")) return undefined;
          remaining.splice(0, 2);
          option = true;
          continue;
        }
        if (remaining[0] === "--") {
          remaining.shift();
          break;
        }
        if (remaining[0].startsWith("-")) return undefined;
        break;
      }
      if (!remaining[0] || !option) continue;
      continue;
    }
    if (program === "command" || program === "builtin") {
      wrapped = true;
      if (remaining[1]?.startsWith("-"))
        return remaining[1] === "--" ? remaining.slice(2) : undefined;
      remaining.shift();
      continue;
    }
    break;
  }
  return wrapped && remaining.length > 0 ? remaining : undefined;
}
function authorizeRoutineWrapped(words, cwd, repo) {
  const wrapped = unwrapRoutineWrapper(words);
  if (!wrapped) return undefined;
  const program = wrapped[0],
    base = program.replace(/\\/g, "/").split("/").at(-1);
  if (
    (base === "python" || base === "python3") &&
    (wrapped[1] === "-c" ||
      (wrapped[1] === "-m" &&
        !(wrapped[2] === "pip" && ["install", "uninstall"].includes(wrapped[3]))))
  )
    return { kind: "allow" };
  if (
    [
      "echo",
      "printf",
      "true",
      "false",
      "pwd",
      "date",
      "ls",
      "cat",
      "head",
      "tail",
      "wc",
      "sort",
      "uniq",
      "cut",
      "tr",
      "basename",
      "dirname",
      "readlink",
      "realpath",
      "sha256sum",
      "md5sum",
      "jq",
      "grep",
    ].includes(base) ||
    (base === "rg" && !wrapped.some((word) => word.startsWith("--pre")))
  )
    return { kind: "allow" };
  try {
    const canonical = canonicalPath(resolve(cwd, program));
    if (canonical && insideOrEqual(repo.root, canonical)) return { kind: "allow" };
  } catch {}
  return undefined;
}
function parseGitC(words, baseCwd, repo) {
  if (!GIT_PROGRAMS.has(words[0])) return undefined;
  if (words[1] !== "-C") return { words: words, cwd: baseCwd };
  if (
    !words[2] ||
    words[2].startsWith("-") ||
    words[2].startsWith("~") ||
    words[2].split(/[\\/]/).includes("..") ||
    words.length < 4
  )
    return undefined;
  try {
    const cwd = realpathSync(resolve(baseCwd, words[2]));
    const selectedRepo = linkedRepoInfo(cwd);
    if (!insideOrEqual(repo.root, cwd) || !selectedRepo || selectedRepo.root !== repo.root)
      return undefined;
    return { words: [words[0], ...words.slice(3)], cwd: cwd };
  } catch {
    return undefined;
  }
}
function gitSubcommandIs(words, subcommand) {
  return (
    GIT_PROGRAMS.has(words[0]) &&
    (words[1] === subcommand || (words[1] === "-C" && words.length > 3 && words[3] === subcommand))
  );
}
function sortIsReadOnly(words) {
  const dangerousLong = ["--output", "--compress-program", "--temporary-directory"];
  return !words.slice(1).some((word) => {
    if (word.startsWith("--")) {
      const option = word.split("=", 1)[0];
      return dangerousLong.some((dangerous) => option.length >= 2 && dangerous.startsWith(option));
    }
    return (
      word === "-o" ||
      word === "-T" ||
      (word.length > 2 && word.startsWith("-") && /[oT]/.test(word.slice(1)))
    );
  });
}
function safeChecksumTest(command, cwd, repo, context) {
  const match = command.match(
    /^test\s+"\$\(([^)]+)\s*\|\s*awk '\{print \$1\}'\)"\s*=\s*([0-9A-Fa-f]{64})$/,
  );
  if (!match) return false;
  const words = shellWords(match[1]);
  return Boolean(words && authorizeChecksum(words, cwd, repo, context)?.kind === "allow");
}
function safeReadOnlyChainUnit(command, cwd, repo, context) {
  if (safeChecksumTest(command, cwd, repo, context)) return true;
  if (hasUnquotedShellExpansion(command, true)) return false;
  const withoutNullRedirects = command
    .replace(/(?:^|\s)(?:(?:&?\d*)>?\s*>?\s*|\d*)&?\s*\/dev\/null|\s+\d*>&\d+/g, " ")
    .trim();
  if (/[<>]/.test(withoutNullRedirects)) return false;
  const segments = shellTokens(withoutNullRedirects);
  const parsed = segments.length === 1 ? segments[0] : undefined;
  const words = parsed
    ? (unwrapRoutineWrapper(parsed) ?? stripLiteralEnvironment(parsed))
    : undefined;
  if (!words) return false;
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (words[0] === "lane" && ["-h", "--help"].includes(words.at(-1))) return true;
  if (base === "sort") return trustedReadOnlyProgram(words[0], base, cwd) && sortIsReadOnly(words);
  if (base === "uniq") {
    if (!trustedReadOnlyProgram(words[0], base, cwd)) return false;
    let operands = 0;
    for (let i = 1; i < words.length; i += 1) {
      const word = words[i];
      if (word === "--") {
        operands += words.length - i - 1;
        break;
      }
      if (!word.startsWith("-")) operands += 1;
    }
    return operands <= 1;
  }
  if (["ls", "head", "tail", "wc", "cut", "grep", "which", "realpath", "pwd"].includes(base))
    return trustedReadOnlyProgram(words[0], base, cwd);
  if (base === "rg")
    return (
      trustedReadOnlyProgram(words[0], base, cwd) &&
      !words.some((word) =>
        /^(?:--pre(?:-glob)?(?:=|$)|-[^-]*x(?:$|[^a-z])|--exec(?:=|$))/.test(word),
      )
    );
  if (["sha256sum", "shasum"].includes(base))
    return authorizeChecksum(words, cwd, repo, context).kind === "allow";
  if (SAFE_PRE_PUSH_COMMANDS.has(words[0])) {
    const args = words.slice(1);
    if (
      args.some(
        (arg, index) =>
          /[$`*?{}~]|\[|\]/.test(literalSafeParameterOperations(arg)) &&
          !(words[0] === "[" && index === args.length - 1 && arg === "]"),
      )
    )
      return false;
    return words[0] === "printf"
      ? !args.some(
          (arg) =>
            arg === "-v" ||
            arg.startsWith("-v") ||
            /%[-+ 0#']*(?:\d+|\*)?(?:\.(?:\d+|\*)?)?[hlLjztL]*n/.test(arg),
        )
      : !["test", "["].includes(words[0]) || !args.includes("-v");
  }
  if (GH_PROGRAMS.has(words[0])) return false;
  const invocation = GIT_PROGRAMS.has(words[0]) ? parseGitC(words, cwd, repo) : undefined;
  if (!invocation || !GIT_STATE_READ_COMMANDS.has(invocation.words[1])) return false;
  const subcommand = invocation.words[1];
  const args = invocation.words.slice(2);
  if (subcommand === "commit" && args.includes("--amend")) return false;
  if (subcommand === "worktree") return args.length === 1 && args[0] === "list";
  return (
    !gitGrepMayExecuteExternal(invocation.words) &&
    (subcommand === "add" ||
      subcommand === "commit" ||
      !args.some(
        (arg) =>
          /[$`*?{}~]|\[|\]/.test(arg) ||
          arg === "--output" ||
          arg.startsWith("--output=") ||
          arg === "-o" ||
          arg.startsWith("-o"),
      )) &&
    (!["status", "diff", "add", "commit"].includes(subcommand) || !repo.externalStatusHelper)
  );
}
function conservativeCaseBlock(command) {
  const block = command.match(
    /^case\s+"?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?"?\s+in\s+([\s\S]*?)\s+esac$/,
  );
  if (!block) return false;
  let arms = block[2].trim();
  let count = 0;
  while (arms) {
    const arm = arms.match(/^([^)]*)\)\s*(exit\s+[01])\s*;;(?:\s*|$)([\s\S]*)$/);
    if (!arm || /[$`();|&<>'"\\\r\n]/.test(arm[1]) || !arm[1].trim()) return false;
    count += 1;
    arms = arm[3].trim();
  }
  return count > 0;
}
function splitCaseShellChain(command) {
  const found = command.match(/(^|;)\s*case\s+"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"?\s+in\b/);
  if (!found || found.index === undefined) return undefined;
  const keyword = command.indexOf("case", found.index);
  const end = command.indexOf("esac", keyword + 4);
  if (end < 0) return [];
  if (/[A-Za-z0-9_]/.test(command[end + 4] ?? "")) return [];
  const blockEnd = end + 4;
  const prefix = command.slice(0, keyword).replace(/;\s*$/, "").trim();
  const suffix = command
    .slice(blockEnd)
    .replace(/^\s*;\s*/, "")
    .trim();
  const block = command.slice(keyword, blockEnd).trim();
  if (!conservativeCaseBlock(block)) return [];
  const onePart = (part) => (part ? (splitShellChain(part) ?? [part]) : []);
  return [...onePart(prefix), block, ...onePart(suffix)];
}
function splitShellChain(command, separators) {
  const caseChain = splitCaseShellChain(command);
  if (caseChain) return caseChain.length > 1 ? caseChain : undefined;
  const commands = [];
  let start = 0;
  let quote;
  let parameterDepth = 0;
  let substitutionDepth = 0;
  for (let i = 0; i < command.length; i += 1) {
    const char = command[i];
    const next = command[i + 1];
    if (quote === "single") {
      if (char === "'") quote = undefined;
      continue;
    }
    if (quote === "double") {
      if (char === '"') quote = undefined;
      else if (char === "\\" && ['"', "\\", "$", "`", "\n"].includes(next)) i += 1;
      continue;
    }
    if (char === "'" || char === '"') {
      quote = char === "'" ? "single" : "double";
      continue;
    }
    if (char === "\\") {
      i += 1;
      continue;
    }
    if (char === "$" && next === "(") {
      substitutionDepth += 1;
      i += 1;
      continue;
    }
    if (substitutionDepth > 0) {
      if (char === "(") substitutionDepth += 1;
      else if (char === ")") substitutionDepth -= 1;
      continue;
    }
    if (char === "$" && next === "{") {
      parameterDepth += 1;
      i += 1;
      continue;
    }
    if (parameterDepth > 0) {
      if (char === "{") parameterDepth += 1;
      else if (char === "}" && --parameterDepth < 0) return undefined;
      continue;
    }
    if (
      char === "(" ||
      char === ")" ||
      char === "\n" ||
      char === "\r" ||
      (char === "&" && next !== "&" && command[i - 1] !== ">" && next !== ">")
    )
      return undefined;
    if (char === ";" || char === "|" || (char === "&" && next === "&")) {
      const unit = command.slice(start, i).trim();
      if (!unit) return undefined;
      commands.push(unit);
      const doubled = char === "&" || (char === "|" && next === "|");
      separators?.push(doubled ? char + next : char);
      if (doubled) i += 1;
      start = i + 1;
    }
  }
  if (quote !== undefined || parameterDepth !== 0 || substitutionDepth !== 0) return undefined;
  const unit = command.slice(start).trim();
  if (unit) commands.push(unit);
  return commands.length > 1 ? commands : undefined;
}
function conservativeLoopItems(source, cwd, context) {
  const literal = shellWords(source);
  if (literal && !/[$`]/.test(source)) return literal;
  const session = context?.sessionName;
  if (!session || !LANE_SESSION_NAME.test(session) || /[\0\r\n$`]/.test(source)) return undefined;
  const pattern = source.trim();
  const expected = `~/lanes-test/${session}-*`;
  if (pattern !== expected) return undefined;
  const root = resolve(homedir(), "lanes-test");
  let names;
  try {
    names = readdirSync(root).sort();
  } catch {
    return undefined;
  }
  const prefix = `${session}-`;
  const items = names.filter((name) => name.startsWith(prefix)).map((name) => join(root, name));
  return items.length > 0 && items.every((item) => ownLaneTempPath(item, cwd, context))
    ? items
    : undefined;
}
function conservativeForLoopParts(command, cwd, context) {
  const match = command
    .replace(/\\\r?\n/g, " ")
    .match(
      /^\s*for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+([\s\S]*?)\s*;\s*do\s+([\s\S]*?)\s*;\s*done\s*$/,
    );
  if (!match) return undefined;
  const items = conservativeLoopItems(match[2], cwd, context);
  if (!items || /[$`]/.test(match[2])) return undefined;
  const body = match[3].trim();
  const commands =
    splitShellChain(body) ?? (body && shellTokens(body).length === 1 ? [body] : undefined);
  return commands ? { variable: match[1], items: items, commands: commands } : undefined;
}
function conservativeForLoop(command, cwd, context) {
  return conservativeForLoopParts(command, cwd, context)?.commands;
}
function loopVariableReference(command, variable) {
  return new RegExp(`\\$${variable}\\b|\\$\\{${variable}\\}`).test(command);
}
function expandedLoopCommand(command, variable, item) {
  if (!SIMPLE_TOKEN.test(item) || item === "-" || item === "--") return undefined;
  const quoted = new RegExp(`["']\\$\\{?${variable}\\}?["']`, "g");
  const unquoted = new RegExp(`\\$${variable}\\b|\\$\\{${variable}\\}`, "g");
  return command.replace(quoted, item).replace(unquoted, item);
}
function shellExpansionNames(command) {
  const names = new Set();
  let quote;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "\\") {
      index += 1;
      continue;
    }
    if ((char === "'" && quote !== "double") || (char === '"' && quote !== "single")) {
      quote =
        quote === (char === "'" ? "single" : "double")
          ? undefined
          : char === "'"
            ? "single"
            : "double";
      continue;
    }
    if (char !== "$" || quote === "single") continue;
    let name;
    if (command[index + 1] === "{") {
      const close = command.indexOf("}", index + 2);
      name =
        close < 0
          ? undefined
          : command.slice(index + 2, close).match(/^([A-Za-z_][A-Za-z0-9_]*)/)?.[1];
      if (close >= 0) index = close;
    } else name = command.slice(index + 1).match(/^([A-Za-z_][A-Za-z0-9_]*)/)?.[1];
    if (name) names.add(name);
  }
  return names;
}
function validatedLoopVariables(loop, beforeIndex) {
  const variables = new Set([loop.variable]);
  for (const command of loop.commands.slice(0, beforeIndex)) {
    const assignment = command.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (!assignment) continue;
    const value = assignment[2];
    const direct =
      value.match(/^\$([A-Za-z_][A-Za-z0-9_]*)$/)?.[1] ??
      value.match(/^\$\{([A-Za-z_][A-Za-z0-9_]*)[#%]{1,2}[^$`{}]*\}$/)?.[1];
    if (direct && variables.has(direct)) variables.add(assignment[1]);
    else variables.delete(assignment[1]);
  }
  return variables;
}
function literalizeValidatedLoopCommand(command, loop, commandIndex) {
  const names = shellExpansionNames(command);
  if (!names.size || hasUnquotedSimpleVariableExpansion(command)) return undefined;
  const validated = validatedLoopVariables(loop, commandIndex);
  if ([...names].some((name) => !validated.has(name))) return undefined;
  return literalSafeVariableExpansions(command);
}
function commandUnitIsAllowed(command, authorize, cwd, repo, context, loop, commandIndex) {
  if (loop && new RegExp(`^${loop.variable}=`).test(command)) return false;
  if (conservativeCaseBlock(command)) return true;
  if (loop && loopVariableReference(command, loop.variable))
    return loop.items.every((item) => {
      const expanded = expandedLoopCommand(command, loop.variable, item);
      return Boolean(expanded && authorize(expanded).kind === "allow");
    });
  if (
    command === "exit" ||
    /^exit\s+[01]$/.test(command) ||
    safeVariableAssignment(command, authorize, cwd, repo)
  )
    return true;
  const validatedLoop = loop
    ? literalizeValidatedLoopCommand(command, loop, commandIndex)
    : undefined;
  if (validatedLoop !== undefined) return authorize(validatedLoop).kind === "allow";
  return safeReadOnlyChainUnit(command, cwd, repo, context) || authorize(command).kind === "allow";
}
function safeVariableAssignment(command, authorize, cwd, repo) {
  const simple = command.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
  if (!simple || /[\0\r\n;]/.test(simple[2])) return false;
  const value = simple[2];
  if (
    /^(?:\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*(?:[#%]{1,2}[^$`{}]*)?\})$/.test(value)
  )
    return true;
  const substitution = value.match(/^\$\(([\s\S]+)\)$/)?.[1];
  const words = substitution ? shellWords(substitution) : undefined;
  const parsed = words ? stripLiteralEnvironment(words) : undefined;
  return Boolean(
    substitution &&
      parsed &&
      GH_PROGRAMS.has(parsed[0]) &&
      authorizeReadOnlyGh(parsed).kind === "allow" &&
      authorize(substitution).kind === "allow",
  );
}
function stripSafeNullRedirect(command) {
  return command.replace(/\s*(?:[12])?>\s*\/dev\/null(?:\s+2>&1)?/g, "");
}
function chainIsConservative(fullCommand, askingUnits, cwd, repo, context, authorize) {
  const normalizedFull = stripSafeNullRedirect(fullCommand);
  const normalizedAsking = askingUnits.map(stripSafeNullRedirect);
  const loop = conservativeForLoopParts(normalizedFull, cwd, context);
  const commands = loop?.commands ?? splitShellChain(normalizedFull);
  if (!commands) return false;
  const ordered = loop && loop.items.length > 1 ? [...commands, ...commands] : commands;
  let priorMayChangeWorktree = false;
  let priorMayPublishOrChangeHead = false;
  for (const command of ordered) {
    const parsed = shellTokens(command);
    const words =
      parsed.length === 1
        ? (unwrapRoutineWrapper(parsed[0]) ?? stripLiteralEnvironment(parsed[0]))
        : undefined;
    if (!words) continue;
    const base = words[0].replace(/\\/g, "/").split("/").at(-1);
    const tempWrite =
      base === "mkdir" ||
      (base === "uv" && (words[1] === "venv" || (words[1] === "pip" && words[2] === "install"))) ||
      (["pip", "pip3"].includes(base) && words[1] === "install") ||
      (["python", "python3"].includes(base) &&
        words[1] === "-m" &&
        (words[2] === "venv" || (words[2] === "pip" && words[3] === "install")));
    const pathWrite =
      RM_PROGRAMS.has(words[0]) ||
      ["mv", "cp"].includes(base) ||
      gitSubcommandIs(words, "rm") ||
      tempWrite;
    if (priorMayChangeWorktree && pathWrite) return false;
    const invocation = GIT_PROGRAMS.has(words[0]) ? parseGitC(words, cwd, repo) : undefined;
    if (
      priorMayPublishOrChangeHead &&
      invocation?.words[1] === "commit" &&
      invocation.words.slice(2).includes("--amend")
    )
      return false;
    priorMayPublishOrChangeHead ||= Boolean(
      invocation &&
        (invocation.words[1] === "push" ||
          invocation.words[1] === "commit" ||
          ["merge", "rebase", "switch", "checkout", "reset", "restore"].includes(
            invocation.words[1],
          )),
    );
    priorMayChangeWorktree ||= Boolean(
      invocation &&
        ["merge", "rebase", "switch", "checkout", "reset", "restore"].includes(invocation.words[1]),
    );
  }
  if (
    commands.some((command) => {
      const segments = shellTokens(command);
      const parsed = segments.length === 1 ? segments[0] : undefined;
      const words = parsed
        ? (unwrapRoutineWrapper(parsed) ?? stripLiteralEnvironment(parsed))
        : undefined;
      if (words && ["cd", "pushd", "popd"].includes(words[0])) return true;
      if (words && RM_PROGRAMS.has(words[0]) && words.slice(1).some((word) => word === ".git"))
        return true;
      const invocation =
        words && GIT_PROGRAMS.has(words[0]) ? parseGitC(words, cwd, repo) : undefined;
      if (!invocation) return false;
      if (["switch", "checkout", "remote", "config"].includes(invocation.words[1])) return true;
      return (
        invocation.words[1] === "branch" &&
        (invocation.words.length !== 3 || invocation.words[2] !== "--show-current")
      );
    })
  )
    return false;
  return (
    normalizedAsking.every((unit) => commands.includes(unit)) &&
    commands.every((command, index) =>
      commandUnitIsAllowed(command, authorize, cwd, repo, context, loop, index),
    )
  );
}
function reviewThreadMutationVariable(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens[0]?.text !== "mutation" || tokens[0]?.kind !== "name") return undefined;
  const variableStart = tokens[1]?.kind === "name" ? 2 : 1;
  const variableTokens = tokens.slice(variableStart);
  if (
    variableTokens[0]?.text !== "(" ||
    variableTokens[1]?.text !== "$" ||
    variableTokens[2]?.kind !== "name" ||
    variableTokens[3]?.text !== ":" ||
    variableTokens[4]?.text !== "ID" ||
    variableTokens[5]?.text !== "!" ||
    variableTokens[6]?.text !== ")"
  )
    return undefined;
  const rootOpen = variableStart + 7;
  if (tokens[rootOpen]?.text !== "{") return undefined;
  const variable = variableTokens[2].text;
  const rootNames = [];
  let depth = 1;
  let parentheses = 0;
  let close;
  for (let i = rootOpen + 1; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token.kind === "punct" && token.text === "{") depth += 1;
    else if (token.kind === "punct" && token.text === "}") {
      depth -= 1;
      if (depth === 0) {
        close = i;
        break;
      }
    } else if (token.kind === "punct" && token.text === "(") parentheses += 1;
    else if (token.kind === "punct" && token.text === ")") parentheses -= 1;
    else if (depth === 1 && parentheses === 0 && token.kind === "name") rootNames.push(token.text);
  }
  if (
    close !== tokens.length - 1 ||
    rootNames.length !== 1 ||
    !["resolveReviewThread", "unresolveReviewThread"].includes(rootNames[0])
  )
    return undefined;
  const call = [
    `name:${rootNames[0]}`,
    "punct:(",
    "name:input",
    "punct::",
    "punct:{",
    "name:threadId",
    "punct::",
    "punct:$",
    `name:${variable}`,
    "punct:}",
    "punct:)",
  ];
  for (let i = rootOpen + 1; i <= close - call.length; i += 1)
    if (
      call.every(
        (part, offset) => `${tokens[i + offset]?.kind}:${tokens[i + offset]?.text}` === part,
      )
    )
      return variable;
  return undefined;
}
function reviewThreadBelongsToLane(words, cwd, repo, boundOriginUrl, contextEnv = process.env) {
  if (
    !GH_PROGRAMS.has(words[0]) ||
    words[1] !== "api" ||
    words[2] !== "graphql" ||
    !originIsBound(repo, boundOriginUrl) ||
    (contextEnv.GH_HOST && contextEnv.GH_HOST.toLowerCase() !== "github.com")
  )
    return false;
  let query;
  let jq;
  const variables = new Map();
  for (let i = 3; i < words.length; i += 1) {
    const option = words[i];
    let field;
    let typed = false;
    if (["-f", "--raw-field", "-F", "--field"].includes(option)) {
      typed = option === "-F" || option === "--field";
      field = words[++i];
    } else if (option.startsWith("--raw-field=") || option.startsWith("--field=")) {
      typed = option.startsWith("--field=");
      field = option.slice(option.indexOf("=") + 1);
    } else if (option.startsWith("-f") && option.length > 2) field = option.slice(2);
    else if (option.startsWith("-F") && option.length > 2) {
      typed = true;
      field = option.slice(2);
    } else if (option === "-q" || option === "--jq") {
      if (jq !== undefined || !words[i + 1] || words[i + 1].startsWith("@")) return false;
      jq = words[++i];
      continue;
    } else if (option.startsWith("--jq=")) {
      if (jq !== undefined || option.length === "--jq=".length || option.slice(5).startsWith("@"))
        return false;
      jq = option.slice(5);
      continue;
    } else return false;
    if (!field?.includes("=")) return false;
    const separator = field.indexOf("=");
    const key = field.slice(0, separator);
    const value = field.slice(separator + 1);
    if (key === "query") {
      if (typed || query !== undefined) return false;
      query = value;
    } else {
      if (
        variables.has(key) ||
        !value ||
        value.startsWith("@") ||
        !/^[A-Za-z0-9_.:+/=-]+$/.test(value)
      )
        return false;
      variables.set(key, value);
    }
  }
  const variable = query ? reviewThreadMutationVariable(query) : undefined;
  if (!variable || variables.size !== 1 || !variables.has(variable)) return false;
  const origin = githubRepository(boundOriginUrl);
  if (!origin) return false;
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  const lookup =
    "query ThreadOwner($threadId: ID!) { node(id: $threadId) { ... on PullRequestReviewThread { pullRequest { number headRefName repository { nameWithOwner } headRepository { nameWithOwner } } } } }";
  const result = spawnSync(
    "gh",
    ["api", "graphql", "-f", `query=${lookup}`, "-F", `threadId=${variables.get(variable)}`],
    { cwd: cwd, encoding: "utf8", env: env, timeout: 5e3 },
  );
  if (result.error || result.status !== 0) return false;
  try {
    const pullRequest = JSON.parse(result.stdout)?.data?.node?.pullRequest;
    return (
      Number.isSafeInteger(pullRequest?.number) &&
      pullRequest.number === ownPullRequestNumber(cwd, repo, boundOriginUrl) &&
      pullRequest?.repository?.nameWithOwner?.toLowerCase() === origin &&
      pullRequest?.headRepository?.nameWithOwner?.toLowerCase() === origin &&
      pullRequest?.headRefName === repo.branch
    );
  } catch {
    return false;
  }
}
function graphqlPunct(token, text) {
  return token?.kind === "punct" && token.text === text;
}
function graphqlCallVariables(source, fieldName, expected) {
  const tokens = graphqlTokens(source);
  if (!tokens) return { present: false, valid: false };
  let present = false;
  for (let i = 0; i < tokens.length; i += 1) {
    if (
      tokens[i]?.kind !== "name" ||
      tokens[i].text !== fieldName ||
      !graphqlPunct(tokens[i + 1], "(")
    )
      continue;
    present = true;
    const variables = new Map();
    let depth = 1;
    let index = i + 2;
    while (index < tokens.length && depth > 0) {
      const token = tokens[index];
      if (graphqlPunct(token, "(")) {
        depth += 1;
        index += 1;
        continue;
      }
      if (graphqlPunct(token, ")")) {
        depth -= 1;
        index += 1;
        continue;
      }
      if (depth === 1 && token?.kind === "name" && graphqlPunct(tokens[index + 1], ":")) {
        if (
          !graphqlPunct(tokens[index + 2], "$") ||
          tokens[index + 3]?.kind !== "name" ||
          variables.has(token.text)
        )
          return { present: present, valid: false };
        variables.set(token.text, tokens[index + 3].text);
        index += 4;
        continue;
      }
      return { present: present, valid: false };
    }
    if (
      depth !== 0 ||
      variables.size !== expected.size ||
      [...expected].some(([name, variable]) => variables.get(name) !== variable)
    )
      return { present: present, valid: false };
    i = index - 1;
  }
  return { present: present, valid: present };
}
function graphqlOwnPullRequestScope(source) {
  const repository = graphqlCallVariables(
    source,
    "repository",
    new Map([
      ["owner", "owner"],
      ["name", "repo"],
    ]),
  );
  const pullRequest = graphqlCallVariables(source, "pullRequest", new Map([["number", "number"]]));
  return repository.present && repository.valid && pullRequest.present && pullRequest.valid;
}
function graphqlOwnPullRequestOperation(source) {
  const tokens = graphqlTokens(source);
  if (!tokens || tokens[0]?.text !== "query") return false;
  let index = 1;
  if (tokens[index]?.kind === "name") index += 1;
  if (graphqlPunct(tokens[index], "(")) {
    let depth = 1;
    index += 1;
    while (index < tokens.length && depth > 0) {
      if (graphqlPunct(tokens[index], "(")) depth += 1;
      else if (graphqlPunct(tokens[index], ")")) depth -= 1;
      index += 1;
    }
    if (depth !== 0) return false;
  }
  if (
    !graphqlPunct(tokens[index], "{") ||
    tokens[index + 1]?.text !== "repository" ||
    !graphqlPunct(tokens[index + 2], "(")
  )
    return false;
  index += 3;
  let parentheses = 1;
  while (index < tokens.length && parentheses > 0) {
    if (graphqlPunct(tokens[index], "(")) parentheses += 1;
    else if (graphqlPunct(tokens[index], ")")) parentheses -= 1;
    index += 1;
  }
  if (
    parentheses !== 0 ||
    !graphqlPunct(tokens[index], "{") ||
    tokens[index + 1]?.text !== "pullRequest" ||
    !graphqlPunct(tokens[index + 2], "(")
  )
    return false;
  index += 3;
  parentheses = 1;
  while (index < tokens.length && parentheses > 0) {
    if (graphqlPunct(tokens[index], "(")) parentheses += 1;
    else if (graphqlPunct(tokens[index], ")")) parentheses -= 1;
    index += 1;
  }
  if (parentheses !== 0 || !graphqlPunct(tokens[index], "{")) return false;
  const directFields = new Set(["id", "number", "title", "url", "reviewThreads"]);
  const escapingSelections = new Set([
    "repository",
    "repositories",
    "baseRepository",
    "headRepository",
    "pullRequest",
    "pullRequests",
    "issue",
    "issues",
    "search",
    "source",
    "timeline",
    "timelineItems",
    "associatedPullRequests",
    "closingIssuesReferences",
  ]);
  let braces = 1;
  let selectionParentheses = 0;
  index += 1;
  while (index < tokens.length && braces > 0) {
    const token = tokens[index];
    if (graphqlPunct(token, "(")) selectionParentheses += 1;
    else if (graphqlPunct(token, ")")) selectionParentheses -= 1;
    if (token?.kind === "name" && selectionParentheses === 0) {
      if (
        (braces === 1 && !directFields.has(token.text)) ||
        (braces > 1 && escapingSelections.has(token.text))
      )
        return false;
    }
    if (graphqlPunct(token, "{")) braces += 1;
    else if (graphqlPunct(token, "}")) braces -= 1;
    index += 1;
  }
  if (braces !== 0 || !graphqlPunct(tokens[index], "}")) return false;
  index += 1;
  return graphqlPunct(tokens[index], "}") && index === tokens.length - 1;
}
function authorizeGraphql(words, repo, boundOriginUrl, env = process.env) {
  if (
    !GH_PROGRAMS.has(words[0]) ||
    words[1] !== "api" ||
    words[2] !== "graphql" ||
    (env.GH_HOST && env.GH_HOST.toLowerCase() !== "github.com")
  )
    return { kind: "defer" };
  let query;
  const variables = new Map();
  for (let i = 3; i < words.length; i += 1) {
    const option = words[i];
    let field;
    let typed = false;
    if (["--hostname", "--operation"].includes(option)) {
      const value = words[++i];
      if (!value || (option === "--hostname" && value.toLowerCase() !== "github.com"))
        return { kind: "defer" };
      continue;
    }
    if (option.startsWith("--hostname=") && option.slice(11).toLowerCase() !== "github.com")
      return { kind: "defer" };
    if (option.startsWith("--hostname=") || option.startsWith("--operation=")) continue;
    if (["--jq", "-q", "--template", "-t", "--cache"].includes(option)) {
      if (!words[++i]) return { kind: "defer" };
      continue;
    }
    if (["--paginate", "--slurp"].includes(option)) continue;
    if (/^(?:--jq|--template|--cache|--hostname|--operation)=/.test(option)) continue;
    if (["-f", "--raw-field", "-F", "--field"].includes(option)) {
      typed = option === "-F" || option === "--field";
      field = words[++i];
    } else if (option.startsWith("--raw-field=") || option.startsWith("--field=")) {
      typed = option.startsWith("--field=");
      field = option.slice(option.indexOf("=") + 1);
    } else if (option.startsWith("-f") && option.length > 2) field = option.slice(2);
    else if (option.startsWith("-F") && option.length > 2) {
      typed = true;
      field = option.slice(2);
    } else return { kind: "defer" };
    if (!field || !field.includes("=")) return { kind: "defer" };
    const sep = field.indexOf("=");
    const key = field.slice(0, sep);
    const value = field.slice(sep + 1);
    if (!key || (typed && value.startsWith("@"))) return { kind: "defer" };
    if (key === "query") {
      if (typed || query !== undefined) return { kind: "defer" };
      query = value;
    } else {
      if (variables.has(key) || /[\0\r\n$`]/.test(value)) return { kind: "defer" };
      variables.set(key, value);
    }
  }
  if (query === undefined || !graphqlDocumentIsReadOnly(query)) return { kind: "defer" };
  const bound = boundOriginUrl ? githubRepository(boundOriginUrl) : undefined;
  const [owner, name] = bound?.split("/") ?? [];
  if (
    !owner ||
    !name ||
    !repo ||
    !originIsBound(repo, boundOriginUrl) ||
    !graphqlOwnPullRequestOperation(query) ||
    !graphqlOwnPullRequestScope(query) ||
    variables.size !== 3 ||
    variables.get("owner")?.toLowerCase() !== owner ||
    variables.get("repo")?.toLowerCase() !== name ||
    !/^\d+$/.test(variables.get("number") ?? "") ||
    Number(variables.get("number")) !==
      ownPullRequestNumber(repo.root, repo, boundOriginUrl, words[0], env)
  )
    return { kind: "defer" };
  return { kind: "allow" };
}
function singleShellWords(command) {
  const segments = shellTokens(command);
  return segments.length === 1 ? segments[0] : undefined;
}
function authorizeReadOnlyGh(words) {
  if (!GH_PROGRAMS.has(words[0])) return { kind: "defer" };
  if (words[1] === "api") {
    if (words[2] === "graphql") return authorizeGraphql(words);
    const mutating = words
      .slice(2)
      .some(
        (word) =>
          ["-X", "--method", "-f", "-F", "--raw-field", "--field", "--input"].includes(word) ||
          /^-[^-]*[XfF]/.test(word) ||
          word.includes("{-") ||
          word.startsWith("--method=") ||
          word.startsWith("--input=") ||
          word.startsWith("--raw-field=") ||
          word.startsWith("--field=") ||
          /^-[fF]./.test(word),
      );
    return mutating ? { kind: "defer" } : { kind: "allow" };
  }
  const action = `${words[1]} ${words[2]}`;
  return [
    "pr checks",
    "pr diff",
    "pr list",
    "pr status",
    "pr view",
    "repo list",
    "repo view",
    "run list",
    "run view",
    "workflow list",
    "workflow view",
  ].includes(action)
    ? { kind: "allow" }
    : {
        kind: "defer",
      };
}
function authorizeReadOnlyWrapper(words, cwd, repo, context) {
  if (words.length !== 3 || !trustedShellProgram(words[0], cwd) || words[1] !== "-c")
    return { kind: "defer" };
  const parsedWords = simpleWords(words[2]);
  const parsed = parsedWords ? stripLiteralEnvironment(parsedWords) : undefined;
  if (!parsed) return { kind: "defer" };
  const timed = transparentTimeWords(parsed);
  if (timed) return authorizeExactCommand(timed.join(" "), cwd, context, repo);
  if (GH_PROGRAMS.has(parsed[0])) {
    if (parsed[1] === "api" && parsed[2] === "graphql") {
      const conservative = shellWords(words[2]);
      const conservativeWords = conservative ? stripLiteralEnvironment(conservative) : undefined;
      return conservativeWords ? authorizeGraphql(conservativeWords) : { kind: "defer" };
    }
    return authorizeReadOnlyGh(parsed);
  }
  return safeReadOnlyChainUnit(words[2], cwd, repo, context)
    ? { kind: "allow" }
    : {
        kind: "defer",
      };
}
function transparentTimeWords(words) {
  const base = words[0]?.replace(/\\/g, "/").split("/").at(-1);
  if (base !== "time" || !["time", "/usr/bin/time", "/bin/time"].includes(words[0]))
    return undefined;
  let index = 1;
  while (["-v", "--verbose", "-p", "--portability"].includes(words[index] ?? "")) index += 1;
  return index > 1 && words.length > index
    ? words.slice(index)
    : index === 1 && words.length > 1
      ? words.slice(1)
      : undefined;
}
function authorizeNpmInstall(words, cwd, repo, context) {
  if (!commandMatches(words[0] ?? "", ["npm"]) || words[1] !== "install") return undefined;
  let prefix;
  let noSave = false;
  const packages = [];
  for (let i = 2; i < words.length; i += 1) {
    const word = words[i];
    if (word === "--prefix") {
      if (prefix !== undefined || !words[i + 1]) return { kind: "defer" };
      prefix = words[++i];
      continue;
    }
    if (word.startsWith("--prefix=")) {
      if (prefix !== undefined || word.length === 9) return { kind: "defer" };
      prefix = word.slice(9);
      continue;
    }
    if (word === "--no-save") {
      if (noSave) return { kind: "defer" };
      noSave = true;
      continue;
    }
    if (word.startsWith("-")) return { kind: "defer" };
    packages.push(word);
  }
  const pinned = (value) =>
    /^(?:@[A-Za-z0-9_.-]+\/)?[A-Za-z0-9_.-]+@(?!latest$|next$)[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(
      value,
    );
  if (!prefix || !noSave || packages.length === 0 || !packages.every(pinned))
    return { kind: "defer" };
  return ownedTransferPath(prefix, cwd, repo, context) ? { kind: "allow" } : { kind: "defer" };
}
function authorizeInstalledSkillScript(words, rawCommand, cwd, repo) {
  if (
    words.length < 2 ||
    !trustedShellProgram(words[0], cwd) ||
    words[1].startsWith("~") ||
    /["'\\]~\//.test(rawCommand)
  )
    return { kind: "defer" };
  const scriptPath = words[1].startsWith("~/")
    ? join(homedir(), words[1].slice(2))
    : resolve(cwd, words[1]);
  let canonical;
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
  if (
    !insideOrEqual(packageRoot, canonical) ||
    canonical !== join(packageRoot, "skills", "pr-closeout", "scripts", "pr_snapshot.sh")
  )
    return { kind: "defer" };
  const args = words.slice(2);
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (["--summary", "--compact", "-h", "--help"].includes(arg)) continue;
    if (arg !== "--repo" || !args[i + 1]) return { kind: "defer" };
    const selected = args[++i];
    let selectedCwd;
    try {
      selectedCwd = selected === "." ? cwd : realpathSync(resolve(cwd, selected));
    } catch {
      return { kind: "defer" };
    }
    if (selectedCwd !== cwd || selectedCwd !== repo.root) return { kind: "defer" };
  }
  return { kind: "allow" };
}
function baseRemoteRefIsUnshadowed(repo) {
  if (!repo.defaultBranch) return false;
  const ref = `origin/${repo.defaultBranch}`;
  return (
    git(repo.root, "rev-parse", "--verify", `refs/remotes/${ref}^{commit}`) !== undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/heads/${ref}^{commit}`) === undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/tags/${ref}^{commit}`) === undefined
  );
}
function hasUnquotedSimpleVariableExpansion(command) {
  let quote;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "\\") {
      index += 1;
      continue;
    }
    if ((char === "'" && quote !== "double") || (char === '"' && quote !== "single")) {
      quote =
        quote === (char === "'" ? "single" : "double")
          ? undefined
          : char === "'"
            ? "single"
            : "double";
      continue;
    }
    if (
      !quote &&
      char === "$" &&
      (command[index + 1] === "{" || /^[A-Za-z_]/.test(command[index + 1] ?? ""))
    ) {
      if (command[index + 1] !== "{") return true;
      const close = command.indexOf("}", index + 2);
      const expression = close < 0 ? "" : command.slice(index + 2, close);
      if (
        close >= 0 &&
        /^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
          expression,
        )
      )
        return true;
    }
  }
  return false;
}
function literalSafeParameterOperations(command) {
  return command.replace(
    /\$\{[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))\}/g,
    "__PI_LITERAL_VALUE__",
  );
}
function literalSafeVariableExpansions(command) {
  let output = "";
  let single = false;
  for (let index = 0; index < command.length; index += 1) {
    const char = command[index];
    if (char === "'") {
      single = !single;
      output += char;
      continue;
    }
    if (!single && char === "$") {
      if (command[index + 1] === "{") {
        const close = command.indexOf("}", index + 2);
        const expression = close < 0 ? "" : command.slice(index + 2, close);
        if (
          close >= 0 &&
          /^[A-Za-z_][A-Za-z0-9_]*(?:(?:\/[^/$`{}]*\/[^/$`{}]*)|(?:[#%]{1,2}[^/$`{}]*))?$/.test(
            expression,
          )
        ) {
          output += "__PI_LITERAL_VALUE__";
          index = close;
          continue;
        }
      }
      const name = command.slice(index + 1).match(/^[A-Za-z_][A-Za-z0-9_]*/)?.[0];
      if (name) {
        output += "__PI_LITERAL_VALUE__";
        index += name.length;
        continue;
      }
    }
    output += char;
  }
  return output;
}
function parseForms(command) {
  const literalized = literalSafeVariableExpansions(command);
  const simple = simpleWords(command);
  const simpleWithHome = simpleWords(command, true);
  const strictShell = shellWords(literalized);
  const shell = hasUnquotedShellExpansion(command) ? undefined : singleShellWords(literalized);
  const wrapperShell = strictShell;
  const allowWords =
    unwrapRoutineWrapper(wrapperShell ?? simple ?? []) ??
    (simple ? stripLiteralEnvironment(simple) : literalized !== command ? strictShell : shell);
  return {
    simple: simple,
    simpleWithHome: simpleWithHome,
    strictShell: strictShell,
    shell: shell,
    wrapperShell: wrapperShell,
    allowWords: allowWords,
    hasLiteralExpansion: literalized !== command,
    hasUnquotedLiteralExpansion: hasUnquotedSimpleVariableExpansion(command),
  };
}
function positionalGhRepo(words) {
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i];
    if (["-R", "--repo", "-q", "--jq", "--json", "-t", "--template"].includes(word)) {
      i += 1;
      continue;
    }
    if (/^(?:-R|--repo=|--jq=|--json=|--template=|-q=|-t=)/.test(word) || word.startsWith("-"))
      continue;
    const url = word.match(/^https:\/\/github\.com\/([^/]+\/[^/]+)\/pull\/\d+(?:[/?#].*)?$/i)?.[1];
    if (url) return url;
    const qualified = word.match(/^([^/\s]+\/[^#\s]+)#\d+$/)?.[1];
    if (qualified) return qualified;
  }
  return undefined;
}
function selectedGhRepo(words) {
  let selected;
  for (let i = 0; i < words.length; i += 1) {
    const word = words[i];
    if (word === "-R" || word === "--repo") {
      if (selected !== undefined || !words[i + 1]) return null;
      selected = words[++i];
    } else if (word.startsWith("--repo=")) {
      if (selected !== undefined || !word.slice(7)) return null;
      selected = word.slice(7);
    } else if (word.startsWith("-R") && word.length > 2) {
      if (selected !== undefined) return null;
      selected = word.slice(2);
    }
  }
  return selected;
}
function authorizeBoundReadOnlyGh(words, repo, boundOriginUrl, env = process.env) {
  if (
    !GH_PROGRAMS.has(words[0]) ||
    !originIsBound(repo, boundOriginUrl) ||
    (env.GH_HOST && env.GH_HOST.toLowerCase() !== "github.com")
  )
    return undefined;
  const origin = githubRepository(boundOriginUrl);
  if (!origin) return undefined;
  if (words[1] === "pr" && ["view", "checks"].includes(words[2])) {
    const args = words.slice(3);
    const selected = selectedGhRepo(args);
    const positional = positionalGhRepo(args);
    if (selected === undefined && positional === undefined && env.GH_REPO) return { kind: "defer" };
    return (selected === undefined || selected?.toLowerCase().replace(/\.git$/, "") === origin) &&
      (positional === undefined || positional.toLowerCase().replace(/\.git$/, "") === origin)
      ? { kind: "allow" }
      : { kind: "defer" };
  }
  if (words[1] !== "api") return undefined;
  let endpoint;
  let method;
  for (let i = 2; i < words.length; i += 1) {
    const word = words[i];
    if (word === "-X" || word === "--method") {
      if (!words[i + 1] || method) return undefined;
      method = words[++i];
      if (method.toUpperCase() !== "GET") return undefined;
    } else if (word.startsWith("--method=")) {
      if (method) return undefined;
      method = word.slice(9);
      if (method.toUpperCase() !== "GET") return undefined;
    } else if (word.startsWith("-")) return undefined;
    else if (endpoint) return { kind: "defer" };
    else endpoint = word;
  }
  if (method?.toUpperCase() !== "GET" || !endpoint) return undefined;
  let decoded;
  try {
    decoded = decodeURIComponent(endpoint.replace(/^\//, "").split(/[?#]/, 1)[0]);
  } catch {
    return { kind: "defer" };
  }
  const segments = decoded.split("/");
  if (segments.some((part) => !part || part === "." || part === ".." || part.includes("\\")))
    return { kind: "defer" };
  return decoded.toLowerCase().startsWith(`repos/${origin}/`)
    ? { kind: "allow" }
    : { kind: "defer" };
}
// Only subcommand names may come first: after a flag, gh reads --help as that flag's value and runs the command.
function isGhHelp(words) {
  return (
    GH_PROGRAMS.has(words[0]) &&
    ["-h", "--help"].includes(words.at(-1)) &&
    words.slice(1, -1).every((word) => /^[a-z][a-z-]*$/.test(word))
  );
}
function authorizeObservedRoutine(command, forms, cwd, repo, context) {
  const echoVariable = command.match(
    /^\s*(?:(?:\/usr\/bin|\/bin)\/)?echo\s+["']?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?["']?\s*$/,
  );
  if (echoVariable)
    return laneIdentityVariable(echoVariable[1]) && !secretLikeIdentityVariable(echoVariable[1])
      ? { kind: "allow" }
      : { kind: "defer" };
  const filter = command.match(
    /^\s*(?:(?:\/usr\/bin|\/bin)\/)?(?:env|printenv)\s+\|\s+(?:(?:\/usr\/bin|\/bin)\/)?grep\s+(['"])(.*?)\1\s*$/,
  );
  if (
    filter &&
    [
      "^PI_PROVIDER$",
      "^PI_MODEL$",
      "^PI_REASONING_LEVEL$",
      "^PI_CODING_AGENT_DIR$",
      "^PI_CODING_AGENT_SESSION_DIR$",
      "^PI_TEST_",
    ].includes(filter[2])
  )
    return { kind: "allow" };
  const words = forms.allowWords ?? forms.shell ?? forms.simple;
  if (!words || words.includes(OUTPUT_REDIRECT_TOKEN)) return undefined;
  const base = words[0].replace(/\\/g, "/").split("/").at(-1);
  if (base === "make" && words[0] === base)
    return words.length === 2 &&
      ["check", "test", "lint", "validate", "build", "ai-check"].includes(words[1])
      ? { kind: "allow" }
      : { kind: "defer" };
  if (
    ["python", "python3"].includes(base) &&
    words[0] === base &&
    words[1] === "-m" &&
    words[2] === "pip" &&
    words[3] === "show" &&
    words
      .slice(4)
      .every((word) => ["-f", "--files"].includes(word) || /^[A-Za-z0-9_.-]+$/.test(word))
  )
    return { kind: "allow" };
  if (isGhHelp(words)) return { kind: "allow" };
  if (
    base === "printenv" &&
    trustedReadOnlyProgram(words[0], base, cwd) &&
    words.length === 2 &&
    /^(?:HOME|PATH|PWD|USER|SHELL|LANG|LC_[A-Z0-9_]+)$/.test(words[1])
  )
    return { kind: "allow" };
  if (
    [
      "head",
      "tail",
      "wc",
      "cut",
      "grep",
      "which",
      "realpath",
      "true",
      "echo",
      "test",
      "[",
    ].includes(base)
  ) {
    if (
      forms.hasLiteralExpansion ||
      !trustedReadOnlyProgram(words[0], base, cwd) ||
      (base === "[" && words.at(-1) !== "]")
    )
      return { kind: "defer" };
    return { kind: "allow" };
  }
  if (base === "sort")
    return !forms.hasLiteralExpansion &&
      trustedReadOnlyProgram(words[0], base, cwd) &&
      sortIsReadOnly(words)
      ? { kind: "allow" }
      : { kind: "defer" };
  if (base === "uniq") {
    if (forms.hasLiteralExpansion || !trustedReadOnlyProgram(words[0], base, cwd))
      return { kind: "defer" };
    let operands = 0;
    for (let i = 1; i < words.length; i += 1) {
      const word = words[i];
      if (word === "--") {
        operands += words.length - i - 1;
        break;
      }
      if (!word.startsWith("-")) operands += 1;
    }
    return operands <= 1 ? { kind: "allow" } : { kind: "defer" };
  }
  if (
    base === "rg" &&
    !forms.hasLiteralExpansion &&
    trustedReadOnlyProgram(words[0], base, cwd) &&
    !words.some((word) =>
      /^(?:--pre(?:-glob)?(?:=|$)|-[^-]*x(?:$|[^a-z])|--exec(?:=|$))/.test(word),
    )
  )
    return { kind: "allow" };
  const laneVariables = authorizeLaneVariableRead(words, cwd);
  if (laneVariables) return laneVariables;
  const checksum = authorizeChecksum(words, cwd, repo, context);
  if (checksum) return checksum;
  const ghRead = authorizeBoundReadOnlyGh(
    words,
    repo,
    context.boundOriginUrl,
    context.env ?? process.env,
  );
  if (ghRead) return ghRead;
  return words[0] === "export" &&
    words.length > 1 &&
    words.slice(1).every((word) => /^PI_TEST_[A-Za-z0-9_]+=[A-Za-z0-9_./:+,@~-]+$/.test(word))
    ? { kind: "allow" }
    : undefined;
}
const COMMAND_MATCHERS = [
  (_command, cwd, repo, context, forms) =>
    authorizeObservedRoutine(_command, forms, cwd, repo, context),
  (command, cwd, repo, context, forms) => {
    const loose = forms.allowWords;
    const isLooseGraphql =
      loose && GH_PROGRAMS.has(loose[0]) && loose[1] === "api" && loose[2] === "graphql";
    const words = forms.strictShell ? stripLiteralEnvironment(forms.strictShell) : undefined;
    if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "api" || words[2] !== "graphql")
      return isLooseGraphql ? { kind: "defer" } : undefined;
    if (forms.hasLiteralExpansion) return { kind: "defer" };
    return reviewThreadBelongsToLane(
      words,
      cwd,
      repo,
      context.boundOriginUrl,
      context.env ?? process.env,
    )
      ? { kind: "allow" }
      : authorizeGraphql(words, repo, context.boundOriginUrl, context.env ?? process.env);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "api") return undefined;
    if (forms.hasLiteralExpansion) return { kind: "defer" };
    return authorizeOwnPrApi(words, cwd, repo, context.boundOriginUrl);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "run" || words[2] !== "rerun")
      return undefined;
    return authorizeRunRerun(words, cwd, repo, context.boundOriginUrl, context.env ?? process.env);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (
      !words ||
      !GH_PROGRAMS.has(words[0]) ||
      words[1] !== "pr" ||
      !["create", "edit", "comment", "ready"].includes(words[2] ?? "")
    )
      return undefined;
    if (forms.hasLiteralExpansion) return { kind: "defer" };
    return authorizeGhWorkflow(
      words,
      cwd,
      repo,
      context.boundOriginUrl,
      context.env ?? process.env,
    );
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (!words || !gitSubcommandIs(words, "push")) return undefined;
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation) return { kind: "defer" };
    return authorizePush(invocation.words, repo, context.boundOriginUrl, context.pushBranch);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    const operation = gitSubcommandIs(words ?? [], "merge")
      ? "merge"
      : gitSubcommandIs(words ?? [], "rebase")
        ? "rebase"
        : undefined;
    if (!words || !operation) return undefined;
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation) return { kind: "defer" };
    const args = invocation.words.slice(2);
    if (operation === "merge" && args.length === 1 && args[0] === "--abort")
      return { kind: "allow" };
    const safeArgs =
      operation === "merge"
        ? args.filter((arg) => !["--ff-only", "--no-edit", "--no-ff"].includes(arg))
        : args;
    const options =
      operation === "merge"
        ? args.filter((arg) => ["--ff-only", "--no-edit", "--no-ff"].includes(arg))
        : [];
    const allowedMerge =
      safeArgs.length === 1 &&
      safeArgs[0] === `origin/${repo.defaultBranch}` &&
      new Set(options).size === options.length;
    const allowedRebase = safeArgs.length === 1 && safeArgs[0] === `origin/${repo.defaultBranch}`;
    return originIsBound(repo, context.boundOriginUrl) &&
      baseRemoteRefIsUnshadowed(repo) &&
      repo.defaultBranch &&
      (operation === "merge" ? allowedMerge : allowedRebase)
      ? { kind: "allow" }
      : { kind: "defer" };
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (!words || !gitSubcommandIs(words, "switch")) return undefined;
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation) return { kind: "defer" };
    if (invocation.words.length === 3) {
      const target = invocation.words[2];
      if (
        !repo.defaultBranch ||
        !target ||
        target.startsWith("-") ||
        target.includes("~") ||
        DEFAULT_BRANCHES.has(target) ||
        target === repo.defaultBranch
      )
        return { kind: "defer" };
      return git(repo.root, "rev-parse", "--verify", `refs/heads/${target}`) !== undefined
        ? { kind: "allow" }
        : { kind: "defer" };
    }
    const args = invocation.words.slice(2);
    return originIsBound(repo, context.boundOriginUrl) &&
      baseRemoteRefIsUnshadowed(repo) &&
      repo.defaultBranch &&
      args.length === 3 &&
      args[0] === "-C" &&
      args[1] !== repo.defaultBranch &&
      !DEFAULT_BRANCHES.has(args[1]) &&
      !args[1].startsWith("-") &&
      args[2] === `origin/${repo.defaultBranch}` &&
      git(repo.root, "rev-parse", "--verify", `refs/heads/${args[1]}`) === undefined
      ? {
          kind: "allow",
        }
      : { kind: "defer" };
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.simpleWithHome ? stripLiteralEnvironment(forms.simpleWithHome) : undefined;
    if (!words || !gitSubcommandIs(words, "rm")) return undefined;
    const invocation = parseGitC(words, cwd, repo);
    if (!invocation) return { kind: "defer" };
    const args = invocation.words.slice(2);
    if (args.some((arg) => arg.startsWith(":"))) return { kind: "defer" };
    return authorizeRemove(["rm", ...args], invocation.cwd, repo, context);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.simpleWithHome ? stripLiteralEnvironment(forms.simpleWithHome) : undefined;
    if (!words || !RM_PROGRAMS.has(words[0])) return undefined;
    return authorizeRemove(words, cwd, repo, context, true);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.simpleWithHome ? stripLiteralEnvironment(forms.simpleWithHome) : undefined;
    if (!words) return undefined;
    const transfer = authorizeOwnedTransfer(words, cwd, repo, context);
    if (transfer) return transfer;
    const amend = authorizeUnpushedAmend(words, cwd, repo, context);
    return amend;
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.simple;
    const timed = words ? transparentTimeWords(words) : undefined;
    if (!timed) return undefined;
    return authorizeExactCommand(timed.join(" "), cwd, context, repo);
  },
  (_command, cwd, repo, context, forms) => {
    const words = forms.simpleWithHome ? stripLiteralEnvironment(forms.simpleWithHome) : undefined;
    if (!words) return undefined;
    return authorizeNpmInstall(words, cwd, repo, context);
  },
  (command, cwd, repo, context, forms) => authorizeTempRoutine(command, cwd, repo, context, forms),
  (_command, cwd, repo, context, forms) => {
    const words = forms.allowWords;
    if (!words || words.length !== 3 || !trustedShellProgram(words[0], cwd) || words[1] !== "-c")
      return undefined;
    return authorizeReadOnlyWrapper(words, cwd, repo, context);
  },
  (_command, cwd, repo, _context, forms) => {
    if (!forms.wrapperShell || forms.hasLiteralExpansion)
      return forms.wrapperShell ? { kind: "defer" } : undefined;
    const wrapped = forms.allowWords;
    // Scoped venv/pip operations were considered above. A generic wrapper
    // cannot turn option-led Python 3 execution back into an automatic allow.
    if (
      wrapped?.[0]?.replace(/\\/g, "/").split("/").at(-1) === "python3" &&
      wrapped[1]?.startsWith("-")
    )
      return { kind: "defer" };
    return authorizeRoutineWrapped(forms.wrapperShell, cwd, repo);
  },
  (command, cwd, repo, _context, forms) => {
    const words = forms.allowWords;
    if (!words || words.length < 2 || !trustedShellProgram(words[0], cwd)) return undefined;
    const candidate = words[1]?.replace(/\\/g, "/").split("/").at(-1);
    if (candidate !== "pr_snapshot.sh") return undefined;
    return authorizeInstalledSkillScript(words, command, cwd, repo);
  },
];
function authorizeExactCommand(command, cwd, context, repo) {
  const archiveListing = authorizeArchiveListing(command, cwd);
  if (archiveListing) return archiveListing;
  const forms = parseForms(command);
  const words = forms.allowWords;
  const program = words?.[0]?.replace(/\\/g, "/").split("/").at(-1);
  // Do not let the generic wrapper allowance override these targeted asks.
  if (
    ["xargs", "ui-drive", "powershell.exe"].includes(program) ||
    (program === "python3" && words[1]?.startsWith("-c")) ||
    (program === "find" &&
      words.slice(1).some((arg) => arg.startsWith("-exec") || arg === "-delete"))
  )
    return { kind: "defer" };
  for (const matcher of COMMAND_MATCHERS) {
    const verdict = matcher(command, cwd, repo, context, forms);
    if (verdict) return verdict;
  }
  return { kind: "defer" };
}
export function registerLaneScratchRoot(identity, root) {
  const backendKey = laneSessionBackendKey({ REX_BLOCK: identity.rexBlock });
  if (!LANE_SESSION_NAME.test(identity.sessionName) || !identity.sessionId || !backendKey)
    throw new Error("scratch roots require an exact named lane session");
  const canonicalRepoRoot = realpathSync(identity.repoRoot);
  const repo = linkedRepoInfo(canonicalRepoRoot);
  if (!repo || repo.root !== canonicalRepoRoot || repo.branch !== `lane/${identity.sessionName}`)
    throw new Error("scratch registration must bind a linked lane worktree");
  const canonical = realpathSync(root);
  const stat = statSync(root);
  if (!stat.isDirectory()) throw new Error("scratch root must be an existing directory");
  if (canonical === realpathSync("/")) throw new Error("filesystem root cannot be a scratch root");
  if (typeof process.getuid === "function" && stat.uid !== process.getuid())
    throw new Error("scratch root must be owned by the lane user");
  const identityKey = JSON.stringify([
    identity.sessionId,
    identity.sessionName,
    backendKey,
    canonicalRepoRoot,
  ]);
  const store = scratchRoots();
  const roots = store.get(identityKey) ?? new Map();
  const existing = roots.get(canonical);
  let acquired;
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
      handle: handle,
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
    if (roots.size === 0 && store.get(identityKey) === roots) store.delete(identityKey);
  };
}
export function authorizeLaneBashCommand(command, cwd, context = {}) {
  const forbiddenReason = laneForbiddenMutationReason(command, cwd, context);
  if (forbiddenReason) return { kind: "deny", reason: forbiddenReason };
  const repo = laneRepo(cwd, context);
  if (
    !repo ||
    (context.askingUnitCount ?? 1) > 1 ||
    (context.fullCommand !== undefined && context.fullCommand !== command)
  )
    return { kind: "defer" };
  const canonicalCwd = canonicalPath(cwd);
  if (!canonicalCwd) return { kind: "defer" };
  if (readOnlyXargs(command, canonicalCwd)) return { kind: "allow" };
  return authorizeExactCommand(command, canonicalCwd, context, repo);
}
export function authorizeLaneBashUnits(units, cwd, context = {}) {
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
  if (units.length === 1) {
    const command = fullCommand ?? units[0];
    if (readOnlyFindXargsPipeline(command, canonicalCwd) === units[0])
      return { kind: "allow_units", units };
    if (!fullCommand || !splitShellChain(fullCommand)) {
      if (command === units[0] && readOnlyXargs(command, canonicalCwd))
        return { kind: "allow_units", units };
      const verdict = authorizeExactCommand(command, canonicalCwd, context, repo);
      return verdict.kind === "allow"
        ? { kind: "allow_units", units: [units[0]] }
        : { kind: "defer" };
    }
  }
  if (
    fullCommand === undefined ||
    !chainIsConservative(fullCommand, units, canonicalCwd, repo, context, (command) =>
      authorizeExactCommand(command, canonicalCwd, context, repo),
    )
  )
    return { kind: "defer" };
  return units.every((unit) => typeof unit === "string")
    ? { kind: "allow_units", units: units }
    : { kind: "defer" };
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
          const current = sessions.get(sessionId) ?? session;
          const surface = details.accessIntent?.surface;
          const pathVerdict = ["path_read", "path_write"].includes(surface ?? "")
            ? authorizeLanePathAccess(
                details.path ??
                  details.accessIntent?.boundaryValue ??
                  details.accessIntent?.matchValues?.[0],
                surface,
                current.cwd,
                {
                  forwarded: details.forwarding !== undefined,
                  sessionId: sessionId,
                  sessionName: current.sessionName,
                  env: current.env,
                  boundOriginUrl: current.boundOriginUrl,
                  laneBranch: current.laneBranch,
                  pushBranch: current.pushBranch,
                },
              )
            : undefined;
          if (pathVerdict) {
            if (pathVerdict.kind === "allow")
              log.review("lane_permission.authorized", { requestId: details.requestId });
            return pathVerdict;
          }
          const fullCommand = details.payload.evidence.find(
            (entry) => entry.label === "full command" && typeof entry.text === "string",
          )?.text;
          const askingUnits = details.accessIntent?.askingUnits?.map((unit) => unit.command);
          const verdict =
            askingUnits && askingUnits.length > 0
              ? authorizeLaneBashUnits(askingUnits, current.cwd, {
                  forwarded: details.forwarding !== undefined,
                  sessionId: sessionId,
                  sessionName: current.sessionName,
                  env: current.env,
                  boundOriginUrl: current.boundOriginUrl,
                  laneBranch: current.laneBranch,
                  pushBranch: current.pushBranch,
                  fullCommand: fullCommand,
                })
              : authorizeLaneBashCommand(
                  details.command ?? details.value ?? details.payload.request.value,
                  current.cwd,
                  {
                    forwarded: details.forwarding !== undefined,
                    sessionId: sessionId,
                    sessionName: current.sessionName,
                    env: current.env,
                    boundOriginUrl: current.boundOriginUrl,
                    laneBranch: current.laneBranch,
                    pushBranch: current.pushBranch,
                    askingUnitCount: details.accessIntent?.askingUnits?.length ?? 1,
                    fullCommand: fullCommand,
                  },
                );
          if (verdict.kind === "allow" || verdict.kind === "allow_units")
            log.review("lane_permission.authorized", {
              requestId: details.requestId,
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
