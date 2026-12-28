function kjx --wraps kubectl --description 'kubectl output in fx'
    kubectl $argv -o json | fx
end
