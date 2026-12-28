function git_current_branch --description 'Name of the current branch, or a short hash when detached'
    env GIT_OPTIONAL_LOCKS=0 git symbolic-ref --quiet --short HEAD 2>/dev/null
    or env GIT_OPTIONAL_LOCKS=0 git rev-parse --short HEAD 2>/dev/null
end
