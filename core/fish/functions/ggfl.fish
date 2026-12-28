function ggfl --wraps 'git checkout' --description 'Force-push with lease to origin, by default the current branch'
    test (count $argv) -gt 0; or set argv (git_current_branch)
    git push --force-with-lease origin $argv
end
