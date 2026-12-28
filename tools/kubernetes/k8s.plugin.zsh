(( $+commands[kubectl] )) || return 0

alias k=kubectl
function kj() { kubectl "$@" -o json | jq; }
function kjx() { kubectl "$@" -o json | fx; }
function ky() { kubectl "$@" -o yaml | yh; }

# Generating completions takes about 50 ms, so wait for the first Tab.
if (( $+functions[compdef] )); then
  function _kubectl() {
    unfunction _kubectl
    source <(kubectl completion zsh)
    _kubectl "$@"
  }
  compdef _kubectl kubectl kj kjx ky
fi
