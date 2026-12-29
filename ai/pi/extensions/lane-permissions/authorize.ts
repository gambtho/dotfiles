// Runs the rules in order and returns the verdict.
import { join, resolve } from "node:path";
import {
  parseForms,
  programName,
  shellWords,
  simpleWords,
  splitShellChain,
  stripLiteralEnvironment,
  transparentTimeWords,
} from "./shell.ts";
import { canonicalPath, gitSubcommandIs, laneRepo, parseGitC } from "./git.ts";
import { laneForbiddenMutationReason } from "./guard.ts";
import {
  authorizeBaseUpdate,
  authorizePush,
  authorizeSwitch,
  authorizeUnpushedAmend,
} from "./own-branch.ts";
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
  if (canonicalPath(target) !== target || target !== pins) return { kind: "defer" };
  context.matchedRules?.add("own-version-pins");
  return { kind: "allow" };
}

function authorizeReadOnlyWrapper(script, cwd, repo, context) {
  const parsedWords = simpleWords(script);
  const parsed = parsedWords ? stripLiteralEnvironment(parsedWords) : undefined;
  if (!parsed) return { kind: "defer" };
  const timed = transparentTimeWords(parsed);
  if (timed) return authorizeExactCommand(timed.join(" "), cwd, context, repo);
  if (GH_PROGRAMS.has(parsed[0])) {
    if (parsed[1] === "api" && parsed[2] === "graphql") {
      const conservative = shellWords(script);
      const conservativeWords = conservative ? stripLiteralEnvironment(conservative) : undefined;
      return conservativeWords ? authorizeGraphql(conservativeWords) : { kind: "defer" };
    }
    return authorizeReadOnlyGh(parsed);
  }
  return safeReadOnlyChainUnit(script, cwd, repo, context) ? { kind: "allow" } : { kind: "defer" };
}

function wordsWithHome(forms) {
  return forms.simpleWithHome ? stripLiteralEnvironment(forms.simpleWithHome) : undefined;
}

// The first rule that returns a verdict decides; undefined means the rule does not apply.
// The names appear in the permission review log.
const RULES = [
  { name: "archive-listing", authorize: (command, cwd) => authorizeArchiveListing(command, cwd) },
  {
    name: "routine-read",
    authorize: (command, cwd, repo, context, forms) =>
      authorizeObservedRoutine(command, forms, cwd, repo, context),
  },
  {
    name: "own-pr-graphql",
    authorize(_command, cwd, repo, context, forms) {
      const isGraphql = (words) =>
        words && GH_PROGRAMS.has(words[0]) && words[1] === "api" && words[2] === "graphql";
      const words = forms.strictShell ? stripLiteralEnvironment(forms.strictShell) : undefined;
      if (!isGraphql(words)) return isGraphql(forms.allowWords) ? { kind: "defer" } : undefined;
      if (forms.hasLiteralExpansion) return { kind: "defer" };
      const env = context.env ?? process.env;
      return reviewThreadBelongsToLane(words, cwd, repo, context.boundOriginUrl, env)
        ? { kind: "allow" }
        : authorizeGraphql(words, repo, context.boundOriginUrl, env);
    },
  },
  {
    name: "own-pr-api",
    authorize(_command, cwd, repo, context, forms) {
      const words = forms.allowWords;
      if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "api") return undefined;
      if (forms.hasLiteralExpansion) return { kind: "defer" };
      return authorizeOwnPrApi(words, cwd, repo, context.boundOriginUrl);
    },
  },
  {
    name: "own-ci-rerun",
    authorize(_command, cwd, repo, context, forms) {
      const words = forms.allowWords;
      if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "run" || words[2] !== "rerun")
        return undefined;
      return authorizeRunRerun(
        words,
        cwd,
        repo,
        context.boundOriginUrl,
        context.env ?? process.env,
      );
    },
  },
  {
    name: "own-pr",
    authorize(_command, cwd, repo, context, forms) {
      const words = forms.allowWords;
      if (!words || !GH_PROGRAMS.has(words[0]) || words[1] !== "pr") return undefined;
      if (!["create", "edit", "comment", "ready"].includes(words[2])) return undefined;
      if (forms.hasLiteralExpansion) return { kind: "defer" };
      return authorizeGhWorkflow(
        words,
        cwd,
        repo,
        context.boundOriginUrl,
        context.env ?? process.env,
      );
    },
  },
  {
    name: "own-push",
    authorize(_command, cwd, repo, context, forms) {
      const words = forms.allowWords;
      if (!words || !gitSubcommandIs(words, "push")) return undefined;
      const invocation = parseGitC(words, cwd, repo);
      if (!invocation) return { kind: "defer" };
      return authorizePush(invocation.words, repo, context.boundOriginUrl, context.pushBranch);
    },
  },
  {
    name: "base-update",
    authorize: (_command, cwd, repo, context, forms) =>
      authorizeBaseUpdate(forms.allowWords, cwd, repo, context),
  },
  {
    name: "branch-switch",
    authorize: (_command, cwd, repo, context, forms) =>
      authorizeSwitch(forms.allowWords, cwd, repo, context),
  },
  {
    name: "own-git-rm",
    authorize(_command, cwd, repo, context, forms) {
      const words = wordsWithHome(forms);
      if (!words || !gitSubcommandIs(words, "rm")) return undefined;
      const invocation = parseGitC(words, cwd, repo);
      if (!invocation) return { kind: "defer" };
      const args = invocation.words.slice(2);
      if (args.some((arg) => arg.startsWith(":"))) return { kind: "defer" };
      return authorizeRemove(["rm", ...args], invocation.cwd, repo, context);
    },
  },
  {
    name: "own-rm",
    authorize(_command, cwd, repo, context, forms) {
      const words = wordsWithHome(forms);
      if (!words || !RM_PROGRAMS.has(words[0])) return undefined;
      return authorizeRemove(words, cwd, repo, context, true);
    },
  },
  {
    name: "own-transfer",
    authorize(_command, cwd, repo, context, forms) {
      const words = wordsWithHome(forms);
      return words && authorizeOwnedTransfer(words, cwd, repo, context);
    },
  },
  {
    name: "unpushed-amend",
    authorize(_command, cwd, repo, context, forms) {
      const words = wordsWithHome(forms);
      return words && authorizeUnpushedAmend(words, cwd, repo, context);
    },
  },
  {
    name: "time",
    authorize(_command, cwd, repo, context, forms) {
      const timed = forms.simple ? transparentTimeWords(forms.simple) : undefined;
      return timed && authorizeExactCommand(timed.join(" "), cwd, context, repo);
    },
  },
  {
    name: "own-npm-install",
    authorize(_command, cwd, repo, context, forms) {
      const words = wordsWithHome(forms);
      return words && authorizeNpmInstall(words, cwd, repo, context);
    },
  },
  {
    name: "own-python-environment",
    authorize: (_command, cwd, repo, context, forms) =>
      authorizeTempRoutine(cwd, repo, context, forms),
  },
  {
    name: "read-only-shell",
    authorize(_command, cwd, repo, context, forms) {
      const words = forms.allowWords;
      if (!words || words.length !== 3 || !trustedShellProgram(words[0], cwd) || words[1] !== "-c")
        return undefined;
      return authorizeReadOnlyWrapper(words[2], cwd, repo, context);
    },
  },
  {
    name: "wrapped-command",
    authorize(_command, cwd, repo, _context, forms) {
      if (!forms.wrapperShell) return undefined;
      if (forms.hasLiteralExpansion) return { kind: "defer" };
      const wrapped = forms.allowWords;
      // Scoped venv/pip operations were considered above. A generic wrapper
      // cannot turn option-led Python 3 execution back into an automatic allow.
      if (programName(wrapped?.[0]) === "python3" && wrapped[1]?.startsWith("-"))
        return { kind: "defer" };
      return authorizeRoutineWrapped(forms.wrapperShell, cwd, repo);
    },
  },
  {
    name: "pr-snapshot",
    authorize(command, cwd, repo, _context, forms) {
      const words = forms.allowWords;
      if (!words || words.length < 2 || !trustedShellProgram(words[0], cwd)) return undefined;
      if (programName(words[1]) !== "pr_snapshot.sh") return undefined;
      return authorizeInstalledSkillScript(words, command, cwd, repo);
    },
  },
];

function authorizeExactCommand(command, cwd, context, repo) {
  const forms = parseForms(command);
  const words = forms.allowWords;
  const program = programName(words?.[0]);
  // Do not let the generic wrapper allowance override these targeted asks.
  if (
    ["xargs", "ui-drive", "powershell.exe"].includes(program) ||
    (program === "python3" && words[1]?.startsWith("-c")) ||
    (program === "find" &&
      words.slice(1).some((arg) => arg.startsWith("-exec") || arg === "-delete"))
  )
    return { kind: "defer" };
  for (const { name, authorize } of RULES) {
    const verdict = authorize(command, cwd, repo, context, forms);
    if (!verdict) continue;
    if (verdict.kind === "allow") context.matchedRules?.add(name);
    return verdict;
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
  if (readOnlyXargs(command, canonicalCwd)) {
    context.matchedRules?.add("read-only-xargs");
    return { kind: "allow" };
  }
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
  const authorize = (command) => authorizeExactCommand(command, canonicalCwd, context, repo);
  if (units.length === 1) {
    const command = fullCommand ?? units[0];
    const single = !fullCommand || !splitShellChain(fullCommand);
    if (
      readOnlyFindXargsPipeline(command, canonicalCwd) === units[0] ||
      (single && command === units[0] && readOnlyXargs(command, canonicalCwd))
    ) {
      context.matchedRules?.add("read-only-xargs");
      return { kind: "allow_units", units };
    }
    if (single)
      return authorize(command).kind === "allow"
        ? { kind: "allow_units", units: [units[0]] }
        : { kind: "defer" };
  }
  if (
    fullCommand === undefined ||
    !units.every((unit) => typeof unit === "string") ||
    !chainIsConservative(fullCommand, units, canonicalCwd, repo, context, authorize)
  )
    return { kind: "defer" };
  context.matchedRules?.add("chain");
  return { kind: "allow_units", units };
}
