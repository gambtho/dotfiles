function docker-empty --description 'Remove every container, running or not'
    set -l ids (docker ps -aq); or return
    test (count $ids) -eq 0; or docker rm -f $ids
end
