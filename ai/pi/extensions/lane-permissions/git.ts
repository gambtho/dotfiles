// Reads repository, worktree and lane branch facts.
import { spawnSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join, relative, resolve } from "node:path";
import { isLaneSession, laneSessionBackendKey } from "../lane-native-editor-core.ts";
import { literalSafeParameterOperations } from "./shell.ts";

export const LANE_SESSION_NAME = /^[a-z0-9][a-z0-9-]*-\d+$/;

const LANE_CREATION_SUFFIX = /^[0-9a-f]{32}$/;

export const DEFAULT_BRANCHES = new Set(["main", "master", "trunk"]);

export const GIT_PROGRAMS = new Set(["git", "/usr/bin/git", "/bin/git"]);

export function expandPath(value, cwd) {
  return value.startsWith("~/") ? join(homedir(), value.slice(2)) : resolve(cwd, value);
}

export function canonicalPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return undefined;
  }
}

export function inside(root, target) {
  const path = relative(root, target);
  return (
    path !== "" &&
    path !== ".." &&
    !path.startsWith(`..${process.platform === "win32" ? "\\" : "/"}`) &&
    !isAbsolute(path)
  );
}

export function insideOrEqual(root, target) {
  return relative(root, target) === "" || inside(root, target);
}

export function inheritedGitEnvironment(env) {
  return Object.entries(env).some(([name]) => name.startsWith("GIT_") && name !== "GIT_PAGER");
}

export function withoutGitEnvironment(env) {
  return Object.fromEntries(Object.entries(env).filter(([name]) => !name.startsWith("GIT_")));
}

export function gitProcess(cwd, ...args) {
  const env = withoutGitEnvironment(process.env);
  return spawnSync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...env, GIT_PAGER: "cat" },
    timeout: 5e3,
  });
}

export function git(cwd, ...args) {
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

export function gitLines(cwd, ...args) {
  const read = gitRead(cwd, ...args);
  return read.state === "value" ? read.lines : read.state === "unset" ? [] : undefined;
}

export function configRead(cwd, key, bool = false) {
  return gitRead(cwd, "config", ...(bool ? ["--bool"] : []), "--get", key);
}

export function configAll(cwd, key) {
  return gitRead(cwd, "config", "--get-all", key);
}

export function gitReadFirst(read) {
  return read.state === "value" ? read.lines[0] : undefined;
}

export function linkedRepoInfo(cwd, allowDetached = false) {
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
      root,
      branch: branch ?? "",
      defaultBranch,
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
      pushConfigReadable,
    };
  } catch {
    return undefined;
  }
}

export function ownLaneBranch(sessionName, branch) {
  if (!sessionName || !LANE_SESSION_NAME.test(sessionName) || !branch) return undefined;
  const legacy = `lane/${sessionName}`;
  if (branch === legacy) return branch;
  return branch.startsWith(`${legacy}-`) &&
    LANE_CREATION_SUFFIX.test(branch.slice(legacy.length + 1))
    ? branch
    : undefined;
}

export function isLaneDenialSession(cwd, context) {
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

export function validPushBranch(value, repo) {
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

export function laneDestination(destination, laneBranch, pushBranch) {
  return [laneBranch, pushBranch]
    .filter(Boolean)
    .some((branch) => destination === branch || destination === `refs/heads/${branch}`);
}

export function sourceResolvesToBranch(repo, source) {
  return Boolean(
    repo &&
      source &&
      git(repo.root, "rev-parse", "--symbolic-full-name", "--verify", source)?.startsWith(
        "refs/heads/",
      ),
  );
}

export function barePushBranchIsSafe(repo, branch) {
  return (
    sourceResolvesToBranch(repo, branch) &&
    git(repo.root, "rev-parse", "--symbolic-full-name", "--verify", branch) ===
      `refs/heads/${branch}`
  );
}

export const GIT_STATE_READ_COMMANDS = new Set([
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

export const SAFE_PRE_PUSH_COMMANDS = new Set([
  "sha256sum",
  "shasum",
  "test",
  "[",
  "printf",
  "echo",
  "true",
]);

export function prePushCommandIsInert(words) {
  const args = words.slice(1);
  const expands = args.some(
    (arg, index) =>
      /[$`*?{}~]|\[|\]/.test(literalSafeParameterOperations(arg)) &&
      !(words[0] === "[" && index === args.length - 1 && arg === "]"),
  );
  if (expands) return false;
  // `printf -v`, `printf %n` and `test -v` can set or evaluate shell variables.
  if (words[0] === "printf")
    return !args.some(
      (arg) =>
        arg.startsWith("-v") || /%[-+ 0#']*(?:\d+|\*)?(?:\.(?:\d+|\*)?)?[hlLjztL]*n/.test(arg),
    );
  return !["test", "["].includes(words[0]) || !args.includes("-v");
}

export function gitArgumentsMayWrite(args) {
  return args.some(
    (arg) =>
      /[$`*?{}~]|\[|\]/.test(arg) ||
      arg === "--output" ||
      arg.startsWith("--output=") ||
      arg.startsWith("-o"),
  );
}

export function gitGrepMayExecuteExternal(words) {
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

export function laneRepo(cwd, context) {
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

export function originIsBound(repo, boundOriginUrl) {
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

export function githubRepository(url) {
  const match = url.match(
    /^(?:https:\/\/github\.com\/|git@github\.com:)([^/]+\/[^/]+?)(?:\.git)?$/,
  );
  return match?.[1]?.toLowerCase();
}

export function parseGitC(words, baseCwd, repo) {
  if (!GIT_PROGRAMS.has(words[0])) return undefined;
  if (words[1] !== "-C") return { words, cwd: baseCwd };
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
    return { words: [words[0], ...words.slice(3)], cwd };
  } catch {
    return undefined;
  }
}

export function gitSubcommandIs(words, subcommand) {
  return (
    GIT_PROGRAMS.has(words[0]) &&
    (words[1] === subcommand || (words[1] === "-C" && words.length > 3 && words[3] === subcommand))
  );
}

export function baseRemoteRefIsUnshadowed(repo) {
  if (!repo.defaultBranch) return false;
  const ref = `origin/${repo.defaultBranch}`;
  return (
    git(repo.root, "rev-parse", "--verify", `refs/remotes/${ref}^{commit}`) !== undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/heads/${ref}^{commit}`) === undefined &&
    git(repo.root, "rev-parse", "--verify", `refs/tags/${ref}^{commit}`) === undefined
  );
}
