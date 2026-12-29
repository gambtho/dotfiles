// Runs the rules in order and returns the verdict.
import { join, resolve } from "node:path";
import {
  parseForms,
  shellWords,
  simpleWords,
  splitShellChain,
  stripLiteralEnvironment,
  transparentTimeWords,
} from "./shell.ts";
import {
  DEFAULT_BRANCHES,
  baseRemoteRefIsUnshadowed,
  canonicalPath,
  git,
  gitSubcommandIs,
  laneRepo,
  originIsBound,
  parseGitC,
} from "./git.ts";
import { laneForbiddenMutationReason } from "./guard.ts";
import { authorizePush, authorizeUnpushedAmend } from "./own-branch.ts";
import {
  GH_PROGRAMS,
  authorizeGhWorkflow,
  authorizeGraphql,
  authorizeOwnPrApi,
  authorizeReadOnlyGh,
  authorizeRunRerun,
  reviewThreadBelongsToLane,
} from "./own-pr.ts";
import {
  RM_PROGRAMS,
  authorizeNpmInstall,
  authorizeOwnedTransfer,
  authorizeRemove,
  authorizeTempRoutine,
} from "./own-files.ts";
import {
  authorizeArchiveListing,
  authorizeInstalledSkillScript,
  authorizeObservedRoutine,
  authorizeRoutineWrapped,
  readOnlyFindXargsPipeline,
  readOnlyXargs,
  trustedShellProgram,
} from "./readers.ts";
import { chainIsConservative, safeReadOnlyChainUnit } from "./chains.ts";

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
