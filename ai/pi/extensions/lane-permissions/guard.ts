// Blocks merges and pushes away from the lane's own branch, before any prompt or session approval.
import { realpathSync } from "node:fs";
import { delimiter, join, resolve } from "node:path";
import {
  ENV_PROGRAMS,
  OPAQUE_HEREDOC_TOKEN,
  OPAQUE_SHELL_TOKEN,
  OUTPUT_REDIRECT_TOKEN,
  commandMatches,
  hasUnquotedShellExpansion,
  literalSafeParameterOperations,
  shellAssignment,
  shellTokens,
} from "./shell.ts";
import {
  GIT_PROGRAMS,
  GIT_STATE_READ_COMMANDS,
  LANE_SESSION_NAME,
  SAFE_PRE_PUSH_COMMANDS,
  barePushBranchIsSafe,
  configAll,
  configRead,
  gitGrepMayExecuteExternal,
  gitReadFirst,
  inheritedGitEnvironment,
  insideOrEqual,
  isLaneDenialSession,
  laneDestination,
  linkedRepoInfo,
  ownLaneBranch,
  sourceResolvesToBranch,
  validPushBranch,
} from "./git.ts";
import { graphqlHasForbiddenField } from "./graphql.ts";
import { conservativeForLoop } from "./chains.ts";

const LANE_MERGE_DENIAL_REASON = "lanes never merge; Tom merges";

const LANE_PUSH_DENIAL_REASON =
  "lanes may push only lane/<project>-<n> or lane/<project>-<n>-<32 lowercase hex>; push an own branch instead";

const CHAINED_PUSH_DENIAL_REASON =
  "run `git push` as its own command; an earlier command in this line could change what is pushed";

const OPAQUE_SHELL_DENIAL_REASON = "opaque shell syntax could hide a merge or push";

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

export function laneForbiddenMutationReason(command, cwd, context) {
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
