function git_current_branch --description 'Name of the current branch, or a short hash when detached'
    # Not --short: it prints heads/main when a tag is also called main.
    set -l ref (env GIT_OPTIONAL_LOCKS=0 git symbolic-ref --quiet HEAD 2>/dev/null)
    and string replace -r '^refs/heads/' '' -- $ref
    or env GIT_OPTIONAL_LOCKS=0 git rev-parse --short HEAD 2>/dev/null
end
