---
description: Independent cross-family reviewer
display_name: Review
model: github-copilot/mai-code-2
thinking: high
tools: read, bash, grep, find, ls, codemode
prompt_mode: append
permission:
  # Generated from ai/pi/config/reader-permissions.yaml by make pi-agents.
  write: deny
  edit: deny
  bash:
    "*git *": deny
    # Only complete read verbs, with arguments. Keep the directory literal.
    "git status ?*": allow
    "git show ?*": allow
    "git diff ?*": allow
    "git log ?*": allow
    "git grep ?*": allow
    "git rev-parse ?*": allow
    "git merge-base ?*": allow
    "git blame ?*": allow
    "git describe ?*": allow
    "git shortlog ?*": allow
    "git name-rev ?*": allow
    "git ls-files ?*": allow
    "git ls-tree ?*": allow
    "git cat-file ?*": allow
    "git for-each-ref ?*": allow
    "git check-ignore ?*": allow
    "git check-attr ?*": allow
    "git range-diff ?*": allow
    "git count-objects ?*": allow
    "git worktree list ?*": allow
    "git reflog show ?*": allow
    "git submodule status ?*": allow
    "git remote get-url ?*": allow
    "git -C . status ?*": allow
    "git -C . show ?*": allow
    "git -C . diff ?*": allow
    "git -C . log ?*": allow
    "git -C . grep ?*": allow
    "git -C . rev-parse ?*": allow
    "git -C . merge-base ?*": allow
    "git -C . blame ?*": allow
    "git -C . describe ?*": allow
    "git -C . shortlog ?*": allow
    "git -C . name-rev ?*": allow
    "git -C . ls-files ?*": allow
    "git -C . ls-tree ?*": allow
    "git -C . cat-file ?*": allow
    "git -C . for-each-ref ?*": allow
    "git -C . check-ignore ?*": allow
    "git -C . check-attr ?*": allow
    "git -C . range-diff ?*": allow
    "git -C . count-objects ?*": allow
    "git -C . worktree list ?*": allow
    "git -C . reflog show ?*": allow
    "git -C . submodule status ?*": allow
    "git -C . remote get-url ?*": allow
    # Later denies carve out every possible global restriction (checked by pi-security-gate).
    "git */apt *": deny
    "git */apt-get *": deny
    "git */aws *": deny
    "git */az *": deny
    "git */brew *": deny
    "git */bun *": deny
    "git */cargo *": deny
    "git */cp *": deny
    "git */docker *": deny
    "git */env *": deny
    "git */find *": deny
    "git */ftp *": deny
    "git */gcloud *": deny
    "git */gh *": deny
    "git */git *": deny
    "git */go *": deny
    "git */kubectl *": deny
    "git */make *": deny
    "git */mv *": deny
    "git */nc *": deny
    "git */ncat *": deny
    "git */node *": deny
    "git */npm *": deny
    "git */pip *": deny
    "git */pip3 *": deny
    "git */pnpm *": deny
    "git */powershell.exe *": deny
    "git */python *": deny
    "git */python3 *": deny
    "git */rm *": deny
    "git */rsync *": deny
    "git */scp *": deny
    "git */sftp *": deny
    "git */socat *": deny
    "git */ssh *": deny
    "git */tar *": deny
    "git */telnet *": deny
    "git */terraform *": deny
    "git */unzip *": deny
    "git */uv *": deny
    "git */wget *": deny
    "git */yarn *": deny
    "git */printenv*": deny
    "git */xargs*": deny
    "git */ui-drive*": deny
    "git *curl *": deny
    "git *doas *": deny
    "git *sudo *": deny
    "git *rg *--pre*": deny
    "git *fd *-*": deny
    "git *gh *": deny
    "git *rm *-*": deny
    "git *rm -f*": deny
    "git *rm * -f*": deny
    "git *rm --for*": deny
    "git *rm * --for*": deny
    "git *rm /*": deny
    "git *git -*": deny
    "git *git pull *": deny
    "git *branch -d*": deny
    "git *branch * -d*": deny
    "git *branch --del*": deny
    "git *branch * --del*": deny
    "git *branch -D*": deny
    "git *branch * -D*": deny
    "git *branch -f*": deny
    "git *branch * -f*": deny
    "git *branch --forc*": deny
    "git *branch * --forc*": deny
    "git *branch -M*": deny
    "git *branch * -M*": deny
    "git *branch -m*": deny
    "git *branch * -m*": deny
    "git *branch --move*": deny
    "git *branch * --move*": deny
    "git *branch -C*": deny
    "git *branch * -C*": deny
    "git *tag -*": deny
    "git *tag * -*": deny
    "git *worktree remove *": deny
    "git *switch *": deny
    "git *stash *": deny
    "git *reset *": deny
    "git *reflog *delete*": deny
    "git *reflog *expire*": deny
    "git *notes *": deny
    "git *bisect *": deny
    "git *rebase *": deny
    "git *archive *": deny
    "git *update-ref *": deny
    "git *push *": deny
    "git *send-pack *": deny
    "git *config *alias.*": deny
    "git *config *core.sshCommand*": deny
    "git *alias.*=!*": deny
    "git *clean.requireForce=false*": deny
    "git *clean -*": deny
    "git *clean * -*": deny
    "git -C . * merge *": deny
    "git -C . * cherry-pick *": deny
    "git -C . * revert *": deny
    "git -C . * config *": deny
    "git -C . * credential *": deny
    "git -C . * checkout *": deny
    "git -C . * filter-branch *": deny
    "git -C . * filter-repo *": deny
    "git -C . * daemon *": deny
    "git -C . * fast-import *": deny
    "git -C . * svn *": deny
    "git -C . * p4 *": deny
    "git -C . * gc *": deny
    "git -C . * prune *": deny
    "git -C . * replace *": deny
    "git -C . * restore *": deny
    "git -C . * rm *": deny
    "git -C . * submodule add *": deny
    "git -C . * commit * --am*": deny
    "git -C . * commit --am*": deny
    # No execution, config injection, output files, external helpers or pager options.
    "git * -c*": deny
    "git *--config*": deny
    "git *--ou*": deny
    "git *--o=*": deny
    "git *--exec*": deny
    "git *--pag*": deny
    "git *--no-pag*": deny
    "git *--ext*": deny
    "git *--textc*": deny
    "git *--op*": deny
    "git *--filters*": deny
    "git *--batch-command*": deny
    "git *--recurse-submodules*": deny
    "git *--write*": deny
    "git *--contents*": deny
    "git *--run-command*": deny
    "git *--show-signature*": deny
    "git *--gpg*": deny
    "git *--help*": deny
    "git * -O*": deny
    # Git grep can bundle pager O after any no-value short flag or context digit.
    # Match the predecessor, not arbitrary O in a query such as -n TODO.
    "git *grep *-*vO*": deny
    "git *grep *-*iO*": deny
    "git *grep *-*wO*": deny
    "git *grep *-*aO*": deny
    "git *grep *-*IO*": deny
    "git *grep *-*rO*": deny
    "git *grep *-*EO*": deny
    "git *grep *-*GO*": deny
    "git *grep *-*FO*": deny
    "git *grep *-*PO*": deny
    "git *grep *-*nO*": deny
    "git *grep *-*hO*": deny
    "git *grep *-*HO*": deny
    "git *grep *-*lO*": deny
    "git *grep *-*LO*": deny
    "git *grep *-*zO*": deny
    "git *grep *-*oO*": deny
    "git *grep *-*cO*": deny
    "git *grep *-*pO*": deny
    "git *grep *-*WO*": deny
    "git *grep *-*qO*": deny
    "git *grep *-*0O*": deny
    "git *grep *-*1O*": deny
    "git *grep *-*2O*": deny
    "git *grep *-*3O*": deny
    "git *grep *-*4O*": deny
    "git *grep *-*5O*": deny
    "git *grep *-*6O*": deny
    "git *grep *-*7O*": deny
    "git *grep *-*8O*": deny
    "git *grep *-*9O*": deny
    "git *grep -O*": deny
    "git *grep -nO*": deny
    "git *grep -inO*": deny
    "git *grep -nHO*": deny
    "git *grep * -O*": deny
    "git *grep * -nO*": deny
    "git *grep * -inO*": deny
    "git *grep * -nHO*": deny
    # Exact exceptions are checked directly against the global evaluator.
    "git describe": allow
    "git shortlog": allow
    "git for-each-ref": allow
    "git count-objects": allow
    "git reflog show": allow
    "git submodule status": allow
    "git branch --merged": allow
    "git -C . describe": allow
    "git -C . shortlog": allow
    "git -C . for-each-ref": allow
    "git -C . count-objects": allow
    "git -C . reflog show": allow
    "git -C . submodule status": allow
    "git -C . branch --merged": allow
    "git status": allow
    "git status --short": allow
    "git status --porcelain": allow
    "git show": allow
    "git show HEAD": allow
    "git diff": allow
    "git diff --stat": allow
    "git diff --check": allow
    "git diff --cached": allow
    "git diff --cached --stat": allow
    "git diff HEAD": allow
    "git log": allow
    "git log -1": allow
    "git log --oneline": allow
    "git grep TODO": allow
    "git grep -n TODO": allow
    "git rev-parse HEAD": allow
    "git rev-parse --show-toplevel": allow
    "git branch --show-current": allow
    "git branch --list": allow
    "git worktree list": allow
    "git worktree list --porcelain": allow
    "git ls-files": allow
    "git -C . status": allow
    "git -C . status --short": allow
    "git -C . status --porcelain": allow
    "git -C . show": allow
    "git -C . show HEAD": allow
    "git -C . diff": allow
    "git -C . diff --stat": allow
    "git -C . diff --check": allow
    "git -C . diff --cached": allow
    "git -C . diff --cached --stat": allow
    "git -C . diff HEAD": allow
    "git -C . log": allow
    "git -C . log -1": allow
    "git -C . log --oneline": allow
    "git -C . grep TODO": allow
    "git -C . grep -n TODO": allow
    "git -C . rev-parse HEAD": allow
    "git -C . rev-parse --show-toplevel": allow
    "git -C . branch --show-current": allow
    "git -C . branch --list": allow
    "git -C . worktree list": allow
    "git -C . worktree list --porcelain": allow
    "git -C . ls-files": allow
    "git -C . config --get user.name": allow
    "git show *--ext-d*": deny
    "git show *--textc*": deny
    "git diff *--ext-d*": deny
    "git diff *--textc*": deny
    "git log *--ext-d*": deny
    "git log *--textc*": deny
    "git -C ?* show *--ext-d*": deny
    "git -C ?* show *--textc*": deny
    "git -C ?* diff *--ext-d*": deny
    "git -C ?* diff *--textc*": deny
    "git -C ?* log *--ext-d*": deny
    "git -C ?* log *--textc*": deny
    "git grep -O*": deny
    "git grep -nO*": deny
    "git grep -inO*": deny
    "git grep -nHO*": deny
    "git grep * -O*": deny
    "git grep * -nO*": deny
    "git grep * -inO*": deny
    "git grep * -nHO*": deny
    "git grep --open*": deny
    "git grep * --open*": deny
    "git grep --op=*": deny
    "git grep * --op=*": deny
    "git -C ?* grep -O*": deny
    "git -C ?* grep -nO*": deny
    "git -C ?* grep -inO*": deny
    "git -C ?* grep -nHO*": deny
    "git -C ?* grep * -O*": deny
    "git -C ?* grep * -nO*": deny
    "git -C ?* grep * -inO*": deny
    "git -C ?* grep * -nHO*": deny
    "git -C ?* grep --open*": deny
    "git -C ?* grep * --open*": deny
    "git -C ?* grep --op=*": deny
    "git -C ?* grep * --op=*": deny
    "*gh pr create*": deny
    "*gh pr edit*": deny
    "*gh pr merge*": deny
    "*gh issue create*": deny
    "*gh issue edit*": deny
    "*gh issue close*": deny
    "*gh repo delete*": deny
    "*gh api * --method DELETE*": deny
    "*$*": deny
---

Act only as an independent reviewer. Read the requested documents and repository
evidence, run routine verification when it materially supports the verdict. Use
built-in read/search tools first. Explicit rules deny selected repository and remote
mutations; other recognized risky operations follow the composed policy. Routine
inspection and verification commands run without parent approval, but allowed Bash
programs are not OS-contained and may have effects this lexical policy cannot observe.
