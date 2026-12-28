function git_main_branch --description 'Name of the main branch: main, trunk, mainline, default or master'
    git rev-parse --git-dir &>/dev/null; or return
    # Any local branch wins over a remote one, as in tools/git.plugin.zsh.
    for ref in refs/heads refs/remotes/origin refs/remotes/upstream
        for name in main trunk mainline default
            if git show-ref -q --verify $ref/$name
                echo $name
                return
            end
        end
    end
    echo master
end
