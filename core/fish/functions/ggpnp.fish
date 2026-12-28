function ggpnp --wraps 'git checkout' --description 'Pull from origin, then push'
    ggl $argv; and ggp $argv
end
