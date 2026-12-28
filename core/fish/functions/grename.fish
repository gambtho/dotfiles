function grename --description 'Rename a branch here and on origin'
    if test (count $argv) -ne 2
        echo 'Usage: grename old_branch new_branch' >&2
        return 1
    end
    git branch -m $argv[1] $argv[2]; or return
    git push origin :$argv[1]; and git push --set-upstream origin $argv[2]
end
