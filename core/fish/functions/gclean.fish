# Unmerged branches, the main branch and any branch checked out in a worktree
# are kept. Squash-merged branches look unmerged here; git-worktree-gc handles
# those. Keep in step with gclean in tools/git.plugin.zsh.
function gclean --description 'Prune stale remote branches and delete local branches already merged into main'
    set -l main (git_main_branch)
    test -n "$main"; or return 1
    # Use full ref names: a tag called "main" would otherwise win over the branch.
    set -l base
    for ref in refs/heads/$main refs/remotes/{origin,upstream}/$main
        if git show-ref -q --verify $ref
            set base $ref
            break
        end
    end
    if test -z "$base"
        echo "gclean: no $main branch to compare with" >&2
        return 1
    end
    if git remote get-url origin &>/dev/null
        git remote prune origin; or return
    end
    set -l format '%(if)%(worktreepath)%(then)%(else)%(objectname) %(refname)%(end)'
    for line in (git for-each-ref --merged=$base --format=$format refs/heads)
        test -n "$line"; or continue
        set -l parts (string split ' ' -- $line)
        test "$parts[2]" != refs/heads/$main; or continue
        # Skip a branch that moved since the check. Deleting with `git branch` keeps
        # Git's own refusal to drop one that a worktree is rebasing or bisecting.
        test "$(git rev-parse -q --verify $parts[2])" = "$parts[1]"; or continue
        git branch -D -- (string replace refs/heads/ '' -- $parts[2])
    end
    git gc --quiet
end
