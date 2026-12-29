// Approves work on the lane's own pull request, and read-only `gh` calls.
import { spawnSync } from "node:child_process";
import { homedir } from "node:os";
import { join, relative, resolve } from "node:path";
import { canonicalPath, githubRepository, insideOrEqual, originIsBound } from "./git.ts";
import {
  graphqlDocumentIsReadOnly,
  graphqlOwnPullRequestOperation,
  graphqlOwnPullRequestScope,
  reviewThreadMutationVariable,
} from "./graphql.ts";

export const GH_PROGRAMS = new Set(["gh", "/usr/bin/gh", "/bin/gh"]);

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

export function ownPullRequestNumber(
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

export function authorizeGhWorkflow(words, cwd, repo, boundOriginUrl, env = process.env) {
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

export function authorizeOwnPrApi(words, cwd, repo, boundOriginUrl) {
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

export function authorizeRunRerun(words, cwd, repo, boundOriginUrl, env = process.env) {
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

export function reviewThreadBelongsToLane(
  words,
  cwd,
  repo,
  boundOriginUrl,
  contextEnv = process.env,
) {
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

export function authorizeGraphql(words, repo, boundOriginUrl, env = process.env) {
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

export function authorizeReadOnlyGh(words) {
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

export function authorizeBoundReadOnlyGh(words, repo, boundOriginUrl, env = process.env) {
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
export function isGhHelp(words) {
  return (
    GH_PROGRAMS.has(words[0]) &&
    ["-h", "--help"].includes(words.at(-1)) &&
    words.slice(1, -1).every((word) => /^[a-z][a-z-]*$/.test(word))
  );
}
