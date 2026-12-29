// Approves `&&`, `;` and `|` chains and simple loops only when every part is safe.
import { readdirSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import {
  SIMPLE_TOKEN,
  conservativeCaseBlock,
  hasUnquotedShellExpansion,
  hasUnquotedSimpleVariableExpansion,
  literalSafeParameterOperations,
  literalSafeVariableExpansions,
  shellExpansionNames,
  shellTokens,
  shellWords,
  splitShellChain,
  stripLiteralEnvironment,
  unwrapRoutineWrapper,
} from "./shell.ts";
import {
  GIT_PROGRAMS,
  GIT_STATE_READ_COMMANDS,
  LANE_SESSION_NAME,
  SAFE_PRE_PUSH_COMMANDS,
  gitGrepMayExecuteExternal,
  gitSubcommandIs,
  parseGitC,
} from "./git.ts";
import { GH_PROGRAMS, authorizeReadOnlyGh } from "./own-pr.ts";
import { RM_PROGRAMS, ownLaneTempPath } from "./own-files.ts";
import { authorizeChecksum, sortIsReadOnly, trustedReadOnlyProgram } from "./readers.ts";

function safeChecksumTest(command, cwd, repo, context) {
  const match = command.match(
    /^test\s+"\$\(([^)]+)\s*\|\s*awk '\{print \$1\}'\)"\s*=\s*([0-9A-Fa-f]{64})$/,
  );
  if (!match) return false;
  const words = shellWords(match[1]);
  return Boolean(words && authorizeChecksum(words, cwd, repo, context)?.kind === "allow");
}

export function safeReadOnlyChainUnit(command, cwd, repo, context) {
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

export function conservativeForLoop(command, cwd, context) {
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

export function chainIsConservative(fullCommand, askingUnits, cwd, repo, context, authorize) {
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
