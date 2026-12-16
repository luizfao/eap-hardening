#!/usr/bin/env bash
# Testa a NetworkPolicy do eap-hardening no cluster do contexto atual do oc.
# Descobre os IPs no cluster, portanto serve para SNO e MNO. Exige cluster-admin.
# Cria os recursos de network-policy-test.yaml e os remove ao terminar.
# Saída: 0 se tudo ocorreu como esperado; 1 se houve divergência.
set -uo pipefail

NS=eap-hardening
#NETPOL=eaphard-ingress-egress
NETPOL=isolate-namespace-egress
APP_LABEL=app.kubernetes.io/name=eap-hardening
CTL=eap-hardening-np-test
EXTERNAL=${EXTERNAL:-registry.redhat.io:443}

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
manifest="$here/network-policy-test.yaml"
failures=0

echo "Cluster: $(oc whoami --show-server)"

# Evita testar com a policy de outro cluster: o except precisa conter a rede de pods daqui.
pod_cidr=$(oc get network.config/cluster -o jsonpath='{.spec.clusterNetwork[0].cidr}')
except=$(oc -n $NS get networkpolicy $NETPOL -o jsonpath='{.spec.egress[*].to[*].ipBlock.except[*]}')
[[ -n $pod_cidr && " $except " == *" $pod_cidr "* ]] || {
    echo "A policy aplicada não é deste cluster ou não existe (rede de pods: ${pod_cidr:-desconhecida}; except: ${except:-vazio})." >&2
    exit 1
}
app_pod=$(oc -n $NS get pod -l $APP_LABEL --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
[[ -n $app_pod ]] || { echo "Nenhum pod do EAP em execução em $NS." >&2; exit 1; }

trap 'oc delete -f "$manifest" --ignore-not-found' EXIT
oc apply -f "$manifest" || exit 1
for ns in "$NS" "$CTL"; do
    oc -n "$ns" wait --for=condition=Ready pod/np-client --timeout=120s || exit 1
done

eap_ip=$(oc -n $NS get pod "$app_pod" -o jsonpath='{.status.podIP}')
eap_node=$(oc -n $NS get pod "$app_pod" -o jsonpath='{.spec.nodeName}')
svc_ip=$(oc -n $NS get svc eaphard -o jsonpath='{.spec.clusterIP}')
reg_ip=$(oc -n openshift-image-registry get svc image-registry -o jsonpath='{.spec.clusterIP}')
con_ip=$(oc -n openshift-console get pod -l component=ui -o jsonpath='{.items[0].status.podIP}')
api_svc=$(oc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
api_url=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}'); api_host=${api_url#https://}
route_host=$(oc -n $NS get route eaphard -o jsonpath='{.spec.host}')
nodes=$(oc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
masters=$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
# VIPs internos da API: existem no MNO BareMetal e ficam vazios no SNO.
api_vips=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.baremetal.apiServerInternalIPs[*]}')
# IP da API visto desta máquina. Só interessa quando é diferente dos IPs internos.
api_public=$(getent ahostsv4 "${api_host%:*}" | awk 'NR==1 {print $1}')
[[ " $(echo $nodes $api_vips) " == *" $api_public "* ]] && api_public=
oc get pods -A -l app=np-client -o wide; oc -n $NS get pod -l $APP_LABEL -o wide

# check <esperado> <descrição> <host:porta> <namespace> <pod> [container]
check() {
    local expected=$1 desc=$2 target=$3 ns=$4 pod=$5 out result=BLOQUEADO mark=OK
    out=$(oc -n "$ns" exec "$pod" ${6:+-c "$6"} -- bash -c \
        "timeout 5 bash -c '</dev/tcp/${target%:*}/${target##*:}' 2>/dev/null && echo ABERTO || echo BLOQUEADO" 2>/dev/null)
    [[ -n $out ]] && result=$out || result=ERRO_EXEC
    if [[ $expected == INFO ]]; then mark=INFO
    elif [[ $result != "$expected" ]]; then mark=FALHA; failures=$((failures + 1)); fi
    printf '%-6s %-10s %-40s %s\n' "$mark" "$result" "$desc" "$target"
}

for ns in "$NS" "$CTL"; do
    # No controle tudo deve estar aberto: prova que o bloqueio vem da policy.
    [[ $ns == "$NS" ]] && deny=BLOQUEADO || deny=ABERTO
    echo; echo "== Saída a partir de $ns"
    check $deny "API pelo Service" "$api_svc:443" "$ns" np-client
    check $deny "API pelo nome/VIP" "$api_host" "$ns" np-client
    for ip in $masters; do check $deny "API no master" "$ip:6443" "$ns" np-client; done
    for ip in $api_vips; do check $deny "API no VIP interno" "$ip:6443" "$ns" np-client; done
    if [[ -n $api_public ]]; then
        # No controle é só informativo: a rede externa pode não aceitar a volta pelo IP público.
        [[ $ns == "$NS" ]] && public=BLOQUEADO || public=INFO
        check $public "API no IP público" "$api_public:6443" "$ns" np-client
    fi
    for ip in $nodes; do
        check $deny "SSH do nó" "$ip:22" "$ns" np-client
        check $deny "kubelet do nó" "$ip:10250" "$ns" np-client
    done
    check $deny "namespace não liberado (registry)" "$reg_ip:5000" "$ns" np-client
    check ABERTO "namespace liberado (console)" "$con_ip:8443" "$ns" np-client
    check ABERTO "Route por nome (testa DNS)" "$route_host:443" "$ns" np-client
    check ABERTO "destino externo" "$EXTERNAL" "$ns" np-client
done

echo; echo "== Entrada no EAP"
check ABERTO "mesmo namespace, Service" "$svc_ip:8080" $NS np-client
check ABERTO "mesmo namespace, pod" "$eap_ip:8080" $NS np-client
check ABERTO "mesmo namespace, Jolokia" "$eap_ip:8778" $NS np-client
check BLOQUEADO "outro namespace, Service" "$svc_ip:8080" $CTL np-client
check BLOQUEADO "outro namespace, Jolokia" "$eap_ip:8778" $CTL np-client
check ABERTO "monitoramento, HTTP" "$eap_ip:8080" openshift-monitoring prometheus-k8s-0 prometheus
check ABERTO "monitoramento, Jolokia" "$eap_ip:8778" openshift-monitoring prometheus-k8s-0 prometheus
# O OVN-Kubernetes sempre aceita tráfego vindo do próprio nó do pod. Por isso o router no
# mesmo nó do EAP é só informativo; os dos outros nós devem alcançar apenas a 8080.
while read -r pod node; do
    [[ -n $pod ]] || continue
    if [[ $node == "$eap_node" ]]; then jolokia=INFO; where="mesmo nó"; else jolokia=BLOQUEADO; where="outro nó"; fi
    </dev/null check ABERTO "router em $where, HTTP" "$eap_ip:8080" openshift-ingress "$pod"
    </dev/null check $jolokia "router em $where, Jolokia" "$eap_ip:8778" openshift-ingress "$pod"
done < <(oc -n openshift-ingress get pods -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}')
code=$(curl -ksS -m 15 -o /dev/null -w '%{http_code}' "https://$route_host/")
[[ $code == 200 ]] && mark=OK || { mark=FALHA; failures=$((failures + 1)); }
printf '%-6s %-10s %s\n' "$mark" "$code" "Route a partir desta máquina"

echo; echo "Divergências: $failures"
(( failures == 0 ))
