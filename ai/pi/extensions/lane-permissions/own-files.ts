// Approves deletes, moves and installs inside the lane's worktree and its own scratch folders.
import {
  accessSync,
  closeSync,
  constants,
  fstatSync,
  lstatSync,
  openSync,
  readdirSync,
  realpathSync,
  statSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { delimiter, isAbsolute, join, relative, resolve } from "node:path";
import { laneSessionBackendKey } from "../lane-native-editor-core.ts";
import { OUTPUT_REDIRECT_TOKEN, commandMatches, stripLiteralEnvironment } from "./shell.ts";
import { LANE_SESSION_NAME, canonicalPath, inside, insideOrEqual, linkedRepoInfo } from "./git.ts";

const SCRATCH_ROOTS_KEY = Symbol.for("@gotgenes/dotfiles:lane-permission-scratch-roots");

export const RM_PROGRAMS = new Set(["rm", "/usr/bin/rm", "/bin/rm"]);

function scratchRoots() {
  const store = globalThis;
  const existing = store[SCRATCH_ROOTS_KEY];
  if (existing) return existing;
  const created = new Map();
  store[SCRATCH_ROOTS_KEY] = created;
  return created;
}

function scratchIdentityKey(context, repo) {
  const backendKey = laneSessionBackendKey(context.env ?? process.env);
  if (!context.sessionId || !context.sessionName || !backendKey) return undefined;
  return JSON.stringify([context.sessionId, context.sessionName, backendKey, repo.root]);
}

export function ownLaneTempPath(value, cwd, context) {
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

export function authorizeTempRoutine(command, cwd, repo, context, forms) {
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

export function authorizeOwnedTransfer(words, cwd, repo, context) {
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

export function authorizeRemove(words, cwd, repo, context, restrictRecursiveToOwnedRoots = false) {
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

export function authorizeNpmInstall(words, cwd, repo, context) {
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
