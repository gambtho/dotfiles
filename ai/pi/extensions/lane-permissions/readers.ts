// Recognises read-only programs from trusted folders.
import {
  accessSync,
  closeSync,
  constants,
  fstatSync,
  lstatSync,
  openSync,
  readSync,
  realpathSync,
  statSync,
} from "node:fs";
import { homedir } from "node:os";
import { delimiter, join, relative, resolve } from "node:path";
import {
  OUTPUT_REDIRECT_TOKEN,
  commandMatches,
  shellWords,
  splitShellChain,
  unwrapRoutineWrapper,
} from "./shell.ts";
import { canonicalPath, inside, insideOrEqual } from "./git.ts";
import { authorizeBoundReadOnlyGh, isGhHelp } from "./own-pr.ts";

export function trustedShellProgram(token, cwd) {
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

export function trustedReadOnlyProgram(token, base, cwd) {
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

export function authorizeChecksum(words, cwd, repo, context) {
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

export function readOnlyXargs(command, cwd, fromFind = false) {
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

export function readOnlyFindXargsPipeline(command, cwd) {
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
export function authorizeArchiveListing(command, cwd) {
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

export function authorizeRoutineWrapped(words, cwd, repo) {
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

export function sortIsReadOnly(words) {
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

export function authorizeInstalledSkillScript(words, rawCommand, cwd, repo) {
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

export function authorizeObservedRoutine(command, forms, cwd, repo, context) {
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
