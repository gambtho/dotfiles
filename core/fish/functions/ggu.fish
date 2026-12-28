function ggu --wraps 'git checkout' --description 'Pull and rebase a branch from origin, by default the current one'
    test (count $argv) -gt 0; or set argv (git_current_branch)
    git pull --rebase origin $argv
end
