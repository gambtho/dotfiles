# Used only where the kubectl package ships no fish completions.
type -q kubectl; and kubectl completion fish 2>/dev/null | source
