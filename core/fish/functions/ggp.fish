function ggp --wraps 'git checkout' --description 'Push a branch to origin, by default the current one'
    test (count $argv) -gt 0; or set argv (git_current_branch)
    git push origin $argv
end
