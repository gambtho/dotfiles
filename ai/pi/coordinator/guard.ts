// Inert library: only a trusted coordinator launcher should load/register these tools.
import { randomUUID } from "node:crypto";
import {
  closeSync, constants as F, fstatSync, linkSync, lstatSync, openSync, readlinkSync,
  readSync, renameSync, unlinkSync, writeFileSync, type BigIntStats,
} from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import {
  createEditToolDefinition, createReadToolDefinition, createWriteToolDefinition,
  type EditOperations, type ReadOperations, type WriteOperations,
} from "@earendil-works/pi-coding-agent";

export const COORDINATOR_GUARD_VERSION = 1;

export interface CoordinatorGuardContext {
  version: typeof COORDINATOR_GUARD_VERSION;
  home: string;
  workspace: string;
  repoRoot: string;
  reportsRoot: string;
  skillRoot: string;
  lanesHome: string;
  lanesInstall: string;
  enrollmentRoots: readonly string[];
  protectedPaths: readonly string[]; // Additional launcher-known credentials, state and runtime configuration.
  writableFiles: readonly string[];
  writableDirectories: readonly string[]; // Existing directories; only .md and .txt descendants.
}

const O_PATH = 0o10000000; // Linux: acquire an inode without opening a device, pipe, etc.
const fdPath = (fd: number) => `/proc/self/fd/${fd}`;
const stat = (fd: number) => fstatSync(fd, { bigint: true });
const same = (a: BigIntStats, b: BigIntStats) => a.dev === b.dev && a.ino === b.ino;
const unchanged = (a: BigIntStats, b: BigIntStats) => same(a, b) && a.ctimeNs === b.ctimeNs;
const within = (path: string, root: string) => path === root || path.startsWith(`${root}/`);
const overlap = (a: string, b: string) => within(a, b) || within(b, a);
const denied = (): never => { throw new Error("Coordinator file access denied"); };
const missing = (error: unknown) => (error as NodeJS.ErrnoException)?.code === "ENOENT";
const blocked = /^(?:\.git(?:config|-credentials)?|\.gitmodules|\.env(?:rc|\..*)?|\.netrc|\.npmrc|\.pypirc|\.ssh|\.aws|\.azure|\.gnupg|\.kube|\.docker|\.pi|\.mcp\.json|hooks|auth\.json|(?:secrets?|credentials?)(?:[._-].*)?|.+\.(?:key|pem|p12|pfx))$/i;
const dataName = (name: string) => !/^(?:\.|agents\.md$|claude\.md$|skill\.md$)/i.test(name) && /\.(?:md|txt)$/i.test(name);
const maxBytes = 8 * 1024 * 1024;

function absolute(path: string) {
  if (typeof path !== "string" || !isAbsolute(path) || path === "/" || path !== resolve(path) || /[\x00-\x1f]/.test(path)) denied();
  return path;
}

// Walk one component at a time. Node has no openat API; Linux procfs lets us
// address immediate children of an already-open directory without re-walking it.
function directory(path: string, visit: (fd: number, part: string) => void = () => {}) {
  const flags = F.O_DIRECTORY | F.O_NOFOLLOW | O_PATH;
  let fd = openSync("/", flags);
  try {
    let part = "";
    for (const name of path.split("/").filter(Boolean)) {
      const next = openSync(join(fdPath(fd), name), flags);
      closeSync(fd);
      fd = next;
      part += `/${name}`;
      if (readlinkSync(fdPath(fd)) !== part) denied();
      visit(fd, part);
    }
    return fd;
  } catch (error) {
    closeSync(fd);
    throw error;
  }
}

function openFile(parent: number, path: string, writable: boolean) {
  const fd = openSync(join(fdPath(parent), basename(path)), O_PATH | F.O_NOFOLLOW);
  try {
    const info = stat(fd);
    if (!info.isFile() || info.nlink !== 1n || readlinkSync(fdPath(fd)) !== path ||
        (writable && (info.mode & 0o7111n) !== 0n)) denied();
    return fd;
  } catch (error) {
    closeSync(fd);
    throw error;
  }
}

function readBytes(fd: number, path: string) {
  const before = stat(fd);
  if (before.nlink !== 1n || before.size > BigInt(maxBytes) || readlinkSync(fdPath(fd)) !== path) denied();
  const input = openSync(fdPath(fd), F.O_RDONLY | F.O_NONBLOCK);
  try {
    const bytes = Buffer.alloc(Number(before.size));
    for (let pos = 0; pos < bytes.length;) {
      const count = readSync(input, bytes, pos, bytes.length - pos, pos);
      if (!count) denied();
      pos += count;
    }
    if (!unchanged(before, stat(input)) || readlinkSync(fdPath(fd)) !== path) denied();
    return bytes;
  } finally {
    closeSync(input);
  }
}

export function createCoordinatorFileTools(context: CoordinatorGuardContext) {
  if (process.platform !== "linux" || context?.version !== COORDINATOR_GUARD_VERSION) denied();
  const { workspace, repoRoot, reportsRoot, skillRoot, home, lanesHome, lanesInstall } = context;
  const list = (paths: readonly string[]) => {
    if (!Array.isArray(paths)) denied();
    return Array.from(paths, absolute);
  };
  const enrollments = list(context.enrollmentRoots);
  const files = list(context.writableFiles);
  const drafts = list(context.writableDirectories);
  if (!enrollments.length || !files.length) denied();
  const dotfiles = join(absolute(home), ".dotfiles");
  const hard = [lanesInstall, ...enrollments, ...list(context.protectedPaths),
    ...[".pi", ".config/gh", ".config/gcloud", ".config/op", ".local/share/keyrings"].map(p => join(home, p)),
    "/proc", "/sys", "/dev"].map(absolute);
  const roots = [workspace, repoRoot, reportsRoot, skillRoot].map(absolute);
  absolute(lanesHome);

  function allowed(path: string, root: string) {
    if (hard.some(p => within(path, p)) ||
        (within(path, lanesHome) && root !== reportsRoot) ||
        (within(path, dotfiles) && root !== repoRoot)) denied();
    const parts = path.split("/");
    if (parts.some(p => blocked.test(p)) || parts.some((p, i) =>
      /^\.claude$/i.test(p) && /^settings.*\.json$/i.test(parts[i + 1] ?? ""))) denied();
  }

  const pins = new Map<string, BigIntStats>();
  for (const [index, root] of roots.entries()) {
    if (roots.slice(0, index).some(p => overlap(root, p)) ||
        within(home, root) || within(lanesHome, root) || (within(dotfiles, root) && root !== dotfiles)) denied();
    allowed(root, root);
  }
  const dataPath = (path: string) => path !== workspace && within(path, workspace) &&
    !path.slice(workspace.length + 1).split("/").some(part => part.startsWith("."));
  for (const path of [...files, ...drafts]) {
    allowed(path, workspace);
    if (!dataPath(path)) denied();
  }
  if (files.some(p => !dataName(basename(p)))) denied();
  for (const path of [...roots, ...drafts]) {
    const fd = directory(path);
    try {
      const info = stat(fd);
      if (path === workspace && (info.uid !== BigInt(process.getuid!()) || (info.mode & 0o077n) !== 0n)) denied();
      pins.set(path, info);
    } finally { closeSync(fd); }
  }

  function target(path: string, write: boolean, cwd?: string) {
    if ((cwd !== undefined && cwd !== workspace) || typeof path !== "string" || !path ||
        /^[~@]/.test(path) || path.split("/").includes("..")) denied();
    const full = absolute(resolve(workspace, path));
    const root = roots.find(p => within(full, p));
    if (!root || full === root) return denied();
    allowed(full, root);
    if (write && (!dataPath(full) || !dataName(basename(full)) ||
        !(files.includes(full) || drafts.some(p => p !== full && within(full, p))))) denied();
    return full;
  }

  const parentOf = (path: string) => directory(dirname(path), (fd, part) => {
    const pin = pins.get(part);
    if (pin && !same(pin, stat(fd))) denied();
  });
  function replace(parent: number, path: string, content: string, expected?: BigIntStats) {
    if (typeof content !== "string" || Buffer.byteLength(content) > maxBytes) denied();
    const dest = join(fdPath(parent), basename(path));
    const temp = join(fdPath(parent), `.coordinator-${randomUUID()}`);
    if (readlinkSync(fdPath(parent)) !== dirname(path)) denied();
    const fd = openSync(temp, F.O_WRONLY | F.O_CREAT | F.O_EXCL | F.O_NOFOLLOW, 0o600);
    try {
      writeFileSync(fd, content, "utf8");
      const current = parentOf(path);
      try {
        if (!same(stat(current), stat(parent)) || !same(stat(fd), lstatSync(temp, { bigint: true })) || stat(fd).nlink !== 1n) denied();
        if (expected) {
          const old = openFile(current, path, true);
          try { if (!unchanged(expected, stat(old))) denied(); }
          finally { closeSync(old); }
          renameSync(temp, dest); // Replaces the directory entry; never writes through it.
        } else {
          linkSync(temp, dest); // Atomic no-clobber publication of a new file.
        }
      } finally { closeSync(current); }
    } finally {
      try {
        if (same(stat(fd), lstatSync(temp, { bigint: true }))) unlinkSync(temp);
      } catch (error) { if (!missing(error)) throw error; }
      finally { closeSync(fd); }
    }
  }

  // Inert operations on the template definitions: only the bound execution
  // below knows how to open files. No use of Pi's default filesystem operations.
  const access = async () => {};
  const readFile = async () => denied();
  const writeFile = async () => denied();
  const read = (load: ReadOperations["readFile"] = readFile) => createReadToolDefinition(workspace, { operations: { access, readFile: load } });
  const edit = (load: EditOperations["readFile"] = readFile, save: EditOperations["writeFile"] = writeFile) =>
    createEditToolDefinition(workspace, { operations: { access, readFile: load, writeFile: save } });
  const write = (save: WriteOperations["writeFile"] = writeFile) =>
    createWriteToolDefinition(workspace, { operations: { mkdir: access, writeFile: save } });

  return [
    { ...read(), description: "Read allowed text files (up to 8 MiB).", async execute(id, input, signal, update, ctx) {
      signal?.throwIfAborted();
      const path = target(input.path, false, ctx?.cwd);
      const parent = parentOf(path);
      try {
        const fd = openFile(parent, path, false);
        try {
          const bytes = readBytes(fd, path);
          // Pi's built-in path resolver also probes paths. Give it only the
          // already-verified descriptor, never the original model input.
          const result = await read(async () => bytes).execute(id, { ...input, path: fdPath(fd) }, signal, update, ctx);
          if (!result.details?.truncation?.firstLineExceedsLimit) return result;
          const text = "[The selected line exceeds Pi's output limit.]";
          return { ...result, content: [{ type: "text", text }], structuredContent: text };
        } finally { closeSync(fd); }
      } finally { closeSync(parent); }
    } } satisfies ReturnType<typeof read>,
    { ...write(), description: "Write an allowed data file in an existing workspace directory.", async execute(id, input, signal, update, ctx) {
      const path = target(input.path, true, ctx?.cwd);
      return write(async (_path, content) => {
        const parent = parentOf(path);
        try {
          let old: number | undefined;
          try { old = openFile(parent, path, true); } catch (error) { if (!missing(error)) throw error; }
          try { replace(parent, path, content, old === undefined ? undefined : stat(old)); }
          finally { if (old !== undefined) closeSync(old); }
        } finally { closeSync(parent); }
      }).execute(id, { ...input, path }, signal, update, ctx);
    } } satisfies ReturnType<typeof write>,
    { ...edit(), async execute(id, input, signal, update, ctx) {
      const path = target(input.path, true, ctx?.cwd);
      let parent: number | undefined;
      let fd: number | undefined;
      let expected: BigIntStats;
      try {
        return await edit(async () => {
          parent = parentOf(path);
          fd = openFile(parent, path, true);
          expected = stat(fd);
          return readBytes(fd, path);
        }, async (_path: string, content: string) => {
          if (parent === undefined || fd === undefined || !unchanged(expected, stat(fd))) denied();
          replace(parent!, path, content, expected);
        }).execute(id, { ...input, path }, signal, update, ctx);
      } finally {
        if (fd !== undefined) closeSync(fd);
        if (parent !== undefined) closeSync(parent);
      }
    } } satisfies ReturnType<typeof edit>,
  ] as const;
}
