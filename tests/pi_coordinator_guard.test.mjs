import assert from "node:assert/strict";
import fs, {
  chmodSync, linkSync, mkdirSync, mkdtempSync, readFileSync, realpathSync,
  renameSync, rmSync, statSync, symlinkSync, writeFileSync,
} from "node:fs";
import { execFileSync } from "node:child_process";
import { registerHooks, syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import test from "node:test";

const host = process.env.PI_TEST_HOST_ROOT;
assert.ok(host, "PI_TEST_HOST_ROOT must select an installed Pi SDK");
const guard = new URL("../ai/pi/coordinator/guard.ts", import.meta.url).href;
const entry = pathToFileURL(join(host, "dist/index.js")).href;
const hook = registerHooks({ resolve(specifier, context, nextResolve) {
  if (context.parentURL === guard && specifier === "@earendil-works/pi-coding-agent") {
    return { url: entry, shortCircuit: true };
  }
  return nextResolve(specifier, context);
} });
const { COORDINATOR_GUARD_VERSION, createCoordinatorFileTools } = await import(guard);
hook.deregister();

function fixture(t) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "pi-coordinator-")));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, "home");
  const repoRoot = join(home, ".dotfiles");
  const lanesHome = join(home, "registry");
  const reportsRoot = join(lanesHome, "project", "reports");
  const enrollment = join(lanesHome, "enrollments");
  const workspace = join(home, "workspace");
  const drafts = join(workspace, "drafts");
  const state = join(workspace, "STATE.md");
  const lanesInstall = join(home, "lanes-install");
  const skillRoot = join(home, "skill");
  const context = {
    version: COORDINATOR_GUARD_VERSION, workspace, home, repoRoot, lanesHome, reportsRoot, lanesInstall, skillRoot,
    enrollmentRoots: [enrollment], protectedPaths: [join(reportsRoot, "private")],
    writableFiles: [state], writableDirectories: [drafts],
  };
  for (const dir of [home, workspace, drafts, repoRoot, reportsRoot, enrollment, lanesInstall, skillRoot]) {
    mkdirSync(dir, { recursive: true, mode: 0o700 });
  }
  return { context, root, state, drafts, enrollment };
}

function put(path, content = "private\n") {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, content);
  return path;
}

function calls(context) {
  const tools = createCoordinatorFileTools(context);
  assert.deepEqual(tools.map(tool => tool.name), ["read", "write", "edit"]);
  const call = (index, input, cwd = context.workspace, signal) => tools[index].execute("test", input, signal, undefined, { cwd });
  return {
    read: async (path, params = {}) => (await call(0, { path, ...params })).content[0].text,
    write: (path, content = "updated\n", cwd, signal) => call(1, { path, content }, cwd, signal),
    edit: (path, oldText = "before", newText = "after") => call(2, { path, edits: [{ oldText, newText }] }),
  };
}

const linux = { skip: process.platform !== "linux" && "guard requires Linux procfs" };

test("only the guarded Pi file tools are exposed; State and drafts work", linux, async t => {
  const { context, state, drafts } = fixture(t);
  const { repoRoot, skillRoot, reportsRoot, workspace } = context;
  const { read, write, edit } = calls(context);
  const nested = join(drafts, "nested");
  mkdirSync(nested);
  for (const [root, name] of [[repoRoot, "README.md"], [skillRoot, "SKILL.md"], [reportsRoot, "1-REPORT.md"], [workspace, "handoff.md"]]) {
    const path = put(join(root, name), "one\ntwo\nthree\n");
    assert.match(await read(path, { offset: 2, limit: 1 }), /^two\n/);
    await assert.rejects(write(path), /denied/);
    await assert.rejects(edit(path, "one"), /denied/);
  }
  await write("STATE.md", "before\n");
  assert.equal(statSync(state).mode & 0o777, 0o600);
  const result = await edit(state);
  assert.match(result.details.diff, /\+.*after/);
  assert.equal(await read("STATE.md"), "after\n");
  const draft = join(nested, "prompt.txt");
  put(draft, "before\r\nsecond\r\n");
  await edit(draft);
  assert.equal(readFileSync(draft, "utf8"), "after\r\nsecond\r\n");
  await write(draft);
  assert.equal(readFileSync(draft, "utf8"), "updated\n");
  put(join(workspace, "long.md"), "x".repeat(80 * 1024));
  assert.match(await read("long.md"), /exceeds Pi's output limit/);
  await assert.rejects(write("drafts/uncreated/missing.md"), /ENOENT/);
  await assert.rejects(write("STATE.md", "wrong cwd", repoRoot), /denied/);
  await assert.rejects(write("STATE.md", "aborted", workspace, AbortSignal.abort()), /aborted/i);
  assert.equal(readFileSync(state, "utf8"), "after\n");
});

test("hard denies win over read grants; writes do not permit executable configuration", linux, async t => {
  const { context, drafts, enrollment, root } = fixture(t);
  const { home, repoRoot, lanesHome, reportsRoot, lanesInstall } = context;
  const { read, write, edit } = calls(context);
  for (const path of [
    join(root, "outside.md"), join(lanesHome, "state.json"), join(enrollment, "inputs", "prompt.md"),
    join(lanesInstall, "README.md"), join(home, ".pi", "agent", "auth.json"), join(home, ".config", "gh", "hosts.yml"),
    join(home, ".git-credentials"), join(home, ".netrc"), join(repoRoot, ".git", "config"),
    join(repoRoot, ".git", "hooks", "pre-commit"), join(repoRoot, ".gitconfig"),
    join(reportsRoot, "private", "prompt.md"), join(drafts, "secrets.md"), join(drafts, ".envrc"),
    join(drafts, ".claude", "settings.local.json"), join(drafts, ".pi", "sessions", "history.md"),
  ]) {
    put(path);
    await assert.rejects(read(path), /denied/);
    await assert.rejects(write(path), /denied/);
    await assert.rejects(edit(path, "private"), /denied/);
    assert.equal(readFileSync(path, "utf8"), "private\n");
  }
  for (const path of ["drafts/AGENTS.md", "drafts/.claude/commands/run.md", "drafts/load.ts", "drafts/../STATE.md"]) {
    await assert.rejects(write(path), /denied/);
  }
  const otherRepo = join(home, "other-repo");
  mkdirSync(otherRepo);
  const unapproved = put(join(repoRoot, "README.md"));
  await assert.rejects(calls({ ...context, repoRoot: otherRepo }).read(unapproved), /denied/);

  const executable = put(join(drafts, "script.txt"));
  chmodSync(executable, 0o700);
  await assert.rejects(write(executable), /denied/);
  await assert.rejects(edit(executable, "private"), /denied/);
});

test("rejects links, FIFO and replaced parent directories", linux, async t => {
  const { context, drafts, root } = fixture(t);
  const { read, write, edit } = calls(context);
  const external = put(join(root, "external.md"));
  const paths = [join(drafts, "link.md"), join(drafts, "hard.md"), join(drafts, "parent", "external.md"), join(drafts, "fifo.md")];
  symlinkSync(external, paths[0]);
  linkSync(external, paths[1]);
  symlinkSync(root, join(drafts, "parent"));
  execFileSync("mkfifo", [paths[3]]);
  for (const path of paths) {
    await assert.rejects(read(path), /denied|ENOTDIR/);
    await assert.rejects(write(path), /denied|ENOTDIR/);
    await assert.rejects(edit(path, "private"), /denied|ENOTDIR/);
  }
  renameSync(drafts, `${drafts}.old`);
  const substituted = put(join(drafts, "replaced.md"));
  await assert.rejects(read(substituted), /denied/);
  await assert.rejects(write(substituted), /denied/);
  assert.equal(readFileSync(substituted, "utf8"), "private\n");
  assert.equal(readFileSync(external, "utf8"), "private\n");
});

test("edit refuses a moved parent or changed target after reading the old file", linux, async t => {
  const { context, drafts } = fixture(t);
  const { edit } = calls(context);
  for (const swapParent of [false, true]) {
    const parent = join(drafts, swapParent ? "move" : "stay");
    const path = put(join(parent, "target.md"), "before\n");
    const originalRead = fs.readSync;
    const replacement = t.mock.method(fs, "readSync", (...args) => {
      const count = originalRead(...args);
      queueMicrotask(() => {
        if (swapParent) renameSync(parent, `${parent}.old`);
        else renameSync(path, `${path}.old`);
        put(path, "replacement\n");
      });
      return count;
    });
    syncBuiltinESMExports();
    try {
      await assert.rejects(edit(path), /denied/);
      assert.equal(replacement.mock.callCount(), 1);
    } finally {
      replacement.mock.restore();
      syncBuiltinESMExports();
    }
    assert.equal(readFileSync(path, "utf8"), "replacement\n");
    assert.equal(readFileSync(swapParent ? join(`${parent}.old`, "target.md") : `${path}.old`, "utf8"), "before\n");
  }
});

test("no implicit context or broad grants", () => {
  assert.throws(() => createCoordinatorFileTools(), /denied/);
  assert.throws(() => createCoordinatorFileTools({ version: 2 }), /denied/);
});

test("invalid and overlapping launcher roots are refused", linux, t => {
  const { context, drafts, state } = fixture(t);
  const link = join(context.home, "linked");
  symlinkSync(context.skillRoot, link);
  for (const override of [
    { workspace: undefined }, { workspace: context.repoRoot }, { repoRoot: context.home },
    { reportsRoot: context.lanesHome }, { repoRoot: context.lanesInstall }, { reportsRoot: context.enrollmentRoots[0] },
    { writableDirectories: [context.workspace] }, { writableFiles: [join(drafts, "AGENTS.md")] },
    { writableFiles: [state], enrollmentRoots: [] }, { protectedPaths: undefined },
  ]) assert.throws(() => createCoordinatorFileTools({ ...context, ...override }), /denied/);
  assert.throws(() => createCoordinatorFileTools({ ...context, skillRoot: link }), /ENOTDIR|ELOOP/);
  chmodSync(context.workspace, 0o755);
  assert.throws(() => createCoordinatorFileTools(context), /denied/);
});
