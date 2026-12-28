# Work-only settings; core/fish/config.fish loads work/*.fish on the work
# profile. Machine-local values belong in work/*.local.fish (gitignored).
status is-interactive; or return

abbr -a -- kneg 'kubectl -n eventgrid'
abbr -a -- kncs 'kubectl -n containerservice'
abbr -a -- kncsa 'kubectl -n containerservicei-async'
abbr -a -- ktx 'kubectl ctx'
abbr -a -- kns 'kubectl ns'
abbr -a -- aks 'aks-prod-tools'
abbr -a -- as 'aks-prod-tools ssh'
abbr -a -- ak 'aks-prod-tools kubectl'
abbr -a -- akg 'aks-prod-tools kubectl -c $c && kubectl cluster-info && kubectl get nodes'
abbr -a -- akge 'aks-prod-tools kubectl -c $c -p env && kubectl cluster-info && kubectl get nodes'
abbr -a -- klies 'kubectl get po --all-namespaces -o json | jq -r \'.items[] | select(.status.phase != "Running" or ([ .status.conditions[] | select(.type == "Ready" and .status == "False") ] | length ) == 1 ) | "k -n " + .metadata.namespace + " delete po " + .metadata.name\''
abbr -a -- kexec 'aks-prod-tools ssh -c $c --exec'
abbr -a -- hcp 'hcpdebug debug -e prod -p bash'
abbr -a -- ksn0 'kubectl scale --replicas=0 -n infra deployment/underlay-nanny'
abbr -a -- ksn3 'kubectl scale --replicas=3 -n infra deployment/underlay-nanny'
abbr -a -- keml 'aks-prod-tools ssh -c $c -i 0 --exec "sudo etcdctl member list"'
abbr -a -- aa 'aks-prod-tools kubectl -c $c && kubectl cluster-info'
abbr -a -- fixit 'rm -rf ~/.azure/* && az login -o none'

# Split an ICM title into $incident, $c/$cluster, $component and $n/$node.
function icm --description 'Set incident, cluster and node variables from an ICM title'
    set -l title "$argv"
    if test -z "$title"
        read -P 'Enter full ICM title string: ' title; or return
    end
    set -e -g incident cluster component node n c
    for word in (string split -n ' ' -- $title)
        if string match -qr '^[0-9]+$' -- $word
            set -g incident $word
        else if string match -q '*/*' -- $word
            set -l parts (string split -m 1 / -- $word)
            set -g cluster $parts[1]
            set -g c $parts[1]
            if string match -q 'k8s-*' -- $parts[2]
                set -g node $parts[2]
                set -g n $parts[2]
            else
                set -g component $parts[2]
            end
        end
    end
    for name in incident cluster component node
        set -q $name; and echo $name=$$name
    end
    set -q cluster; and aks-prod-tools kubectl -c $cluster
end
