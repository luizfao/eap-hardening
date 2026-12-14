#!/usr/bin/env bash
# Testa a NetworkPolicy do eap-hardening no cluster do contexto atual do oc.
# Descobre os IPs no cluster, portanto serve para SNO e multi-node. Exige cluster-admin.
# Cria os recursos de network-policy-test.yaml e os remove ao terminar.
# Saída: 0 se tudo ocorreu como esperado; 1 se houve divergência.
set -uo pipefail
NS=eap-hardening
CTL=eap-hardening-np-test
EXTERNAL=${EXTERNAL:-registry.redhat.io:443}
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
manifest="$here/network-policy-test.yaml"
failures=0

echo "Cluster: $(oc whoami --show-server)"
trap 'oc delete -f "$manifest" --ignore-not-found' EXIT
oc apply -f "$manifest" || exit 1
for ns in "$NS" "$CTL"; do
    oc -n "$ns" wait --for=condition=Ready pod/np-client --timeout=120s || exit 1
done

eap_ip=$(oc -n $NS get pod -l app.kubernetes.io/name=eap-hardening --field-selector=status.phase=Running -o jsonpath='{.items[0].status.podIP}')
svc_ip=$(oc -n $NS get svc eaphard -o jsonpath='{.spec.clusterIP}')
reg_ip=$(oc -n openshift-image-registry get svc image-registry -o jsonpath='{.spec.clusterIP}')
con_ip=$(oc -n openshift-console get pod -l component=ui -o jsonpath='{.items[0].status.podIP}')
api_svc=$(oc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
api_url=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}'); api_host=${api_url#https://}
route_host=$(oc -n $NS get route eaphard -o jsonpath='{.spec.host}')
nodes=$(oc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
masters=$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
oc get pods -A -l app=np-client -o wide; oc -n $NS get pod -l app.kubernetes.io/name=eap-hardening -o wide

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
# INFO: o OVN-Kubernetes sempre aceita tráfego vindo do próprio nó do pod, por isso um
# router HostNetwork no mesmo nó do EAP alcança todas as portas.
while read -r pod node; do
    [[ -n $pod ]] || continue
    </dev/null check INFO "router em $node, Jolokia" "$eap_ip:8778" openshift-ingress "$pod"
done < <(oc -n openshift-ingress get pods -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}')
code=$(curl -ksS -m 15 -o /dev/null -w '%{http_code}' "https://$route_host/")
[[ $code == 200 ]] && mark=OK || { mark=FALHA; failures=$((failures + 1)); }
printf '%-6s %-10s %s\n' "$mark" "$code" "Route a partir desta máquina"

echo; echo "Divergências: $failures"
(( failures == 0 ))
