function ggl --wraps 'git checkout' --description 'Pull a branch from origin, by default the current one'
    test (count $argv) -gt 0; or set argv (git_current_branch)
    git pull origin $argv
end
