function ggf --wraps 'git checkout' --description 'Force-push a branch to origin, by default the current one'
    test (count $argv) -gt 0; or set argv (git_current_branch)
    git push --force origin $argv
end
