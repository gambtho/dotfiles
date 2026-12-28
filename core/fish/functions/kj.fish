function kj --wraps kubectl --description 'kubectl output as JSON'
    kubectl $argv -o json | jq
end
