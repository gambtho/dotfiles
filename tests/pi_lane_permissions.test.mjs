import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import {
  authorizeLaneBashCommand,
  permissionServiceModulePath,
} from "../ai/pi/extensions/lane-permissions.ts";


test("lane authorizer resolves the installed permission service", () => {
  assert.equal(
    permissionServiceModulePath("/example agent"),
    "/example agent/npm/node_modules/@gotgenes/pi-permission-system/src/service.ts",
  );
});

function git(cwd, ...args) {
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith("GIT_")),
  );
  return execFileSync("git", ["-C", cwd, ...args], { encoding: "utf8", env }).trim();
}

function setupLinkedWorktree(t) {
  const root = mkdtempSync(join(tmpdir(), "pi-lane-permissions-"));
  const primary = join(root, "primary");
  const worktree = join(root, "lane");
  const bare = join(root, "origin.git");
  mkdirSync(primary);
  git(primary, "init", "-b", "main");
  writeFileSync(join(primary, "tracked.txt"), "base\n");
  git(primary, "add", "tracked.txt");
  git(primary, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base");
  git(root, "init", "--bare", bare);
  git(primary, "remote", "add", "origin", bare);
  git(primary, "push", "origin", "main");
  git(primary, "remote", "set-head", "origin", "main");
  git(primary, "worktree", "add", "-b", "lane/task", worktree, "main");
  t.after(() => git(primary, "worktree", "remove", "--force", worktree));
  return { root, primary, worktree };
}

test("lane authorizer allows only the current non-default branch to origin", (t) => {
  const { worktree } = setupLinkedWorktree(t);

  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push -u origin lane/task", worktree), { kind: "defer" });
  assert.deepEqual(
    authorizeLaneBashCommand("git push --set-upstream origin lane/task:refs/heads/lane/task", worktree),
    { kind: "allow" },
  );
  assert.deepEqual(authorizeLaneBashCommand("git push origin other", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push origin main", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:main", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git push -u origin lane/task:refs/heads/lane/task", worktree), { kind: "allow" });
  git(worktree, "config", "push.followTags", "true");
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "defer" });
  git(worktree, "config", "--unset", "push.followTags");
  git(worktree, "config", "push.recurseSubmodules", "on-demand");
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "defer" });
  git(worktree, "config", "--unset", "push.recurseSubmodules");
  git(worktree, "config", "submodule.recurse", "true");
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "defer" });
  git(worktree, "config", "--unset", "submodule.recurse");
  assert.deepEqual(authorizeLaneBashCommand("git push --force origin lane/task", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task", worktree, { forwarded: true }), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git reset --hard HEAD", worktree, { askingUnitCount: 2 }), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git reset --hard HEAD", worktree, { fullCommand: "cd elsewhere && git reset --hard HEAD" }), { kind: "defer" });
  git(worktree, "remote", "set-head", "origin", "--delete");
  assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "defer" });
});

test("lane authorizer does not trust inherited Git repository variables", (t) => {
  const { root, worktree } = setupLinkedWorktree(t);
  const outside = join(root, "outside.txt");
  writeFileSync(outside, "outside\n");
  const previousDir = process.env.GIT_DIR;
  const previousTree = process.env.GIT_WORK_TREE;
  process.env.GIT_DIR = git(worktree, "rev-parse", "--absolute-git-dir");
  process.env.GIT_WORK_TREE = root;
  try {
    assert.deepEqual(authorizeLaneBashCommand("rm outside.txt", root), { kind: "defer" });
    assert.deepEqual(authorizeLaneBashCommand("git push origin lane/task:refs/heads/lane/task", worktree), { kind: "defer" });
  } finally {
    if (previousDir === undefined) delete process.env.GIT_DIR;
    else process.env.GIT_DIR = previousDir;
    if (previousTree === undefined) delete process.env.GIT_WORK_TREE;
    else process.env.GIT_WORK_TREE = previousTree;
  }
});

test("lane authorizer allows bare rm only for existing files canonically inside the linked worktree", (t) => {
  const { root, primary, worktree } = setupLinkedWorktree(t);
  const inside = join(worktree, "inside.txt");
  const outside = join(root, "outside.txt");
  writeFileSync(inside, "inside\n");
  writeFileSync(outside, "outside\n");
  writeFileSync(join(worktree, "outside.txt"), "decoy\n");
  mkdirSync(join(worktree, "directory"));
  mkdirSync(join(root, "subdirectory"));
  symlinkSync(outside, join(worktree, "outside-link"));
  symlinkSync(root, join(worktree, "outside-dir"));
  symlinkSync(join(root, "subdirectory"), join(worktree, "outside-subdirectory"));

  assert.deepEqual(authorizeLaneBashCommand("rm inside.txt", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git rm tracked.txt", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git rm -rf directory", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand(`rm -- ${inside}`, worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("rm ~/artifact", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand(`rm ${outside}`, primary), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("rm outside-link", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("rm outside-dir/outside.txt", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("rm outside-subdirectory/../outside.txt", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("rm directory", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("rm -rf directory", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("rm -rf outside-dir", worktree), { kind: "defer" });
});

test("lane authorizer allows worktree-local risky Git operations on a non-default branch", (t) => {
  const { primary, worktree } = setupLinkedWorktree(t);
  git(primary, "branch", "other");

  assert.deepEqual(authorizeLaneBashCommand("git switch other", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git switch -c new-branch", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git checkout -f other", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git checkout -f missing", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git switch --ignore-other-worktrees -Cmain other", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git switch --force-create main other", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git restore tracked.txt", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git checkout -- tracked.txt", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git reset --hard HEAD~1", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git reset --hard HEAD", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git commit --amend --no-edit", worktree), { kind: "allow" });
  assert.deepEqual(authorizeLaneBashCommand("git branch -D other", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git rm ../outside.txt", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push --force origin lane/task", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git push upstream lane/task", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("gh pr comment 1 --body note", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("gh auth token", worktree), { kind: "defer" });
  assert.deepEqual(authorizeLaneBashCommand("git switch main", worktree), { kind: "defer" });
});
