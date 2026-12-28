# Unmerged branches, the main branch and any branch checked out in a worktree
# are kept. Squash-merged branches look unmerged here; git-worktree-gc handles
# those. Keep in step with gclean in tools/git.plugin.zsh.
function gclean --description 'Prune stale remote branches and delete local branches already merged into main'
    set -l base (git_main_branch)
    test -n "$base"; or return 1
    if not git show-ref -q --verify refs/heads/$base
        set base origin/$base
        git rev-parse -q --verify "$base^{commit}" >/dev/null; or return 1
    end
    if git remote get-url origin &>/dev/null
        git remote prune origin; or return
    end
    set -l format '%(if)%(worktreepath)%(then)%(else)%(refname:short)%(end)'
    for branch in (git for-each-ref --merged=$base --format=$format refs/heads)
        test -z "$branch"; or test "$branch" = "$base"; or git branch -D -- $branch
    end
    git gc --quiet
end
