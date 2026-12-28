function ky --wraps kubectl --description 'kubectl output as YAML'
    kubectl $argv -o yaml | yh
end
