// Approves pushes and history changes on the lane's own branch.
import {
  DEFAULT_BRANCHES,
  barePushBranchIsSafe,
  baseRemoteRefIsUnshadowed,
  configAll,
  configRead,
  git,
  gitProcess,
  gitReadFirst,
  gitSubcommandIs,
  laneDestination,
  originIsBound,
  parseGitC,
  validPushBranch,
} from "./git.ts";
import { ownPullRequestNumber } from "./own-pr.ts";

export function authorizePush(words, repo, boundOriginUrl, pushBranchValue) {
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

export function authorizeUnpushedAmend(words, cwd, repo, context) {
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

export function authorizeBaseUpdate(words, cwd, repo, context) {
  if (!words) return undefined;
  const operation = ["merge", "rebase"].find((name) => gitSubcommandIs(words, name));
  if (!operation) return undefined;
  const invocation = parseGitC(words, cwd, repo);
  if (!invocation) return { kind: "defer" };
  const args = invocation.words.slice(2);
  if (operation === "merge" && args.length === 1 && args[0] === "--abort") return { kind: "allow" };
  const isMergeOption = (arg) =>
    operation === "merge" && ["--ff-only", "--no-edit", "--no-ff"].includes(arg);
  const options = args.filter(isMergeOption);
  const targets = args.filter((arg) => !isMergeOption(arg));
  return repo.defaultBranch &&
    targets.length === 1 &&
    targets[0] === `origin/${repo.defaultBranch}` &&
    new Set(options).size === options.length &&
    originIsBound(repo, context.boundOriginUrl) &&
    baseRemoteRefIsUnshadowed(repo)
    ? { kind: "allow" }
    : { kind: "defer" };
}

export function authorizeSwitch(words, cwd, repo, context) {
  if (!words || !gitSubcommandIs(words, "switch")) return undefined;
  const invocation = parseGitC(words, cwd, repo);
  if (!invocation || !repo.defaultBranch) return { kind: "defer" };
  const args = invocation.words.slice(2);
  const isDefault = (branch) => DEFAULT_BRANCHES.has(branch) || branch === repo.defaultBranch;
  const exists = (branch) =>
    git(repo.root, "rev-parse", "--verify", `refs/heads/${branch}`) !== undefined;
  if (args.length === 1) {
    const [target] = args;
    return target &&
      !target.startsWith("-") &&
      !target.includes("~") &&
      !isDefault(target) &&
      exists(target)
      ? { kind: "allow" }
      : { kind: "defer" };
  }
  const [option, branch, start] = args;
  return args.length === 3 &&
    option === "-C" &&
    !isDefault(branch) &&
    !branch.startsWith("-") &&
    start === `origin/${repo.defaultBranch}` &&
    originIsBound(repo, context.boundOriginUrl) &&
    baseRemoteRefIsUnshadowed(repo) &&
    !exists(branch)
    ? { kind: "allow" }
    : { kind: "defer" };
}
