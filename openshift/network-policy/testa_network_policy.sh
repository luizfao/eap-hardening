#!/bin/bash
# Testa as NetworkPolicies de yaml/ (isolate-namespace e isolate-namespace-egress) em um
# namespace já protegido por elas, no cluster do contexto atual do oc.
# Feito para rodar no bastion. Descobre os IPs no cluster, portanto serve para SNO e MNO.
# Exige cluster-admin.
#
# Cria dois pods np-client (um no namespace testado e outro num namespace de controle, sem
# policy) e os remove ao terminar, junto com o namespace de controle.
# Saída: 0 se tudo ocorreu como esperado; 1 se houve divergência.
#
# Uso:
#   ./testa_network_policy.sh
#   NS=meu-namespace APP_LABEL=app=minha-app ./testa_network_policy.sh
#
# Resultados: ABERTO (conectou), BLOQUEADO (não conectou em 5 s ou conexão recusada),
# ERRO_EXEC (o oc exec falhou). INFO não conta como divergência.
# Compatível com bash 4.2 (RHEL 7). Sem "set -u", como em descobre_ips.sh.
#
# Cópia de caixa/novo/testa_network_policy.sh com três ajustes para os laboratórios do
# eap-hardening, cuja regra 3 libera openshift-gitops e openshift-console (8080/8443):
#   - REDIS_NS e DATAGRID_NS vazios por padrão (os laboratórios não liberam bancos);
#   - a lista de namespaces liberados também lê matchExpressions (operator In);
#   - o console é esperado ABERTO quando a policy o libera, e o registry interno passa a
#     ser o teste de "namespace não liberado".
set -o pipefail

# ---------------------------------------------------------------------------
# Variáveis (todas podem ser passadas pelo ambiente)
# ---------------------------------------------------------------------------
# Namespace testado: precisa ter as duas policies aplicadas e a aplicação rodando.
NS=${NS:-eap-hardening}
# Namespace de controle, criado e removido pelo script. Não pode ter NetworkPolicy.
CTL=${CTL:-np-test-controle}

# Nomes das NetworkPolicies (metadata.name dos YAMLs de yaml/).
NETPOL_INGRESS=${NETPOL_INGRESS:-isolate-namespace}
NETPOL_EGRESS=${NETPOL_EGRESS:-isolate-namespace-egress}

# Aplicação do namespace testado (alvo dos testes de entrada).
APP_LABEL=${APP_LABEL:-app.kubernetes.io/name=eap-hardening}   # chave=valor
APP_PORT=${APP_PORT:-8080}
APP_SVC=${APP_SVC:-}          # Service da aplicação; vazio pula os testes pelo Service
APP_ROUTE=${APP_ROUTE:-}      # host da Route da aplicação; vazio usa a primeira Route do namespace

# Bancos liberados na regra 3 da policy de saída. Namespace vazio pula o teste.
REDIS_NS=${REDIS_NS:-}            # ex.: redis
REDIS_LABEL=${REDIS_LABEL:-app=redis}                          # chave=valor
REDIS_PORT=${REDIS_PORT:-6379}
DATAGRID_NS=${DATAGRID_NS:-}      # ex.: datagrid
DATAGRID_LABEL=${DATAGRID_LABEL:-app=infinispan-pod}           # chave=valor
DATAGRID_PORT=${DATAGRID_PORT:-11222}

# Destino fora do cluster que deve estar acessível (host:porta).
EXTERNAL=${EXTERNAL:-registry.redhat.io:443}
# Imagem do pod cliente (precisa de bash e timeout). Em cluster desconectado, use o mirror.
CLIENT_IMAGE=${CLIENT_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal:latest}
# Tempo máximo para os pods cliente ficarem prontos.
WAIT_TIMEOUT=${WAIT_TIMEOUT:-180s}

# ---------------------------------------------------------------------------
# Pré-condições
# ---------------------------------------------------------------------------
[[ ${BASH_VERSINFO[0]} -ge 4 ]] || { echo "Requer bash 4 ou superior." >&2; exit 1; }
oc whoami >/dev/null 2>&1 || { echo "oc não está logado em um cluster." >&2; exit 1; }
failures=0

echo "Cluster:    $(oc whoami --show-server)"
echo "Namespace:  $NS (controle: $CTL)"
echo "Policies:   $NETPOL_INGRESS, $NETPOL_EGRESS"

oc get namespace "$NS" >/dev/null 2>&1 || { echo "Namespace $NS não existe." >&2; exit 1; }
oc -n "$NS" get networkpolicy "$NETPOL_INGRESS" >/dev/null 2>&1 ||
    { echo "NetworkPolicy $NETPOL_INGRESS não existe em $NS." >&2; exit 1; }
oc -n "$NS" get networkpolicy "$NETPOL_EGRESS" >/dev/null 2>&1 ||
    { echo "NetworkPolicy $NETPOL_EGRESS não existe em $NS." >&2; exit 1; }

# Evita testar com a policy de outro cluster: o except precisa conter a rede de pods daqui.
pod_cidr=$(oc get network.config/cluster -o jsonpath='{.spec.clusterNetwork[0].cidr}')
except=$(oc -n "$NS" get networkpolicy "$NETPOL_EGRESS" -o jsonpath='{.spec.egress[*].to[*].ipBlock.except[*]}')
[[ -n $pod_cidr && " $except " == *" $pod_cidr "* ]] || {
    echo "A policy $NETPOL_EGRESS não é deste cluster (rede de pods: ${pod_cidr:-desconhecida}; except: ${except:-vazio})." >&2
    exit 1
}

# Os placeholders da regra 3 precisam ter sido trocados pelos namespaces dos bancos.
# Namespaces liberados: por matchLabels (Redis, Data Grid) ou por matchExpressions In (laboratório).
allowed_ns=" $(oc -n "$NS" get networkpolicy "$NETPOL_EGRESS" \
    -o jsonpath='{.spec.egress[*].to[*].namespaceSelector.matchLabels.kubernetes\.io/metadata\.name}') $(oc -n "$NS" get networkpolicy "$NETPOL_EGRESS" \
    -o jsonpath='{.spec.egress[*].to[*].namespaceSelector.matchExpressions[?(@.operator=="In")].values[*]}') "
allowed_ns=" $(echo $allowed_ns) "
for db in "$REDIS_NS" "$DATAGRID_NS"; do
    [[ -z $db || $allowed_ns == *" $db "* ]] && continue
    echo "A policy $NETPOL_EGRESS não libera o namespace $db (libera:$allowed_ns)." >&2
    exit 1
done

app_pod=$(oc -n "$NS" get pod -l "$APP_LABEL" --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
[[ -n $app_pod ]] || { echo "Nenhum pod com $APP_LABEL em execução em $NS." >&2; exit 1; }
oc get namespace "$CTL" >/dev/null 2>&1 &&
    { echo "Namespace de controle $CTL já existe; escolha outro em CTL." >&2; exit 1; }

# ---------------------------------------------------------------------------
# Pods cliente
# ---------------------------------------------------------------------------
# Cliente no namespace testado: não usa a label da aplicação, para não virar endpoint do
# Service. Prefere um nó diferente da aplicação quando houver mais de um.
manifest() {
    cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $CTL
EOF
    for ns in "$NS" "$CTL"; do
        cat <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: np-client
  namespace: $ns
  labels:
    app: np-client
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  affinity:
    podAntiAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          podAffinityTerm:
            topologyKey: kubernetes.io/hostname
            namespaces: ["$NS"]
            labelSelector:
              matchLabels:
                "${APP_LABEL%%=*}": "${APP_LABEL#*=}"
  containers:
    - name: client
      image: $CLIENT_IMAGE
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {cpu: 100m, memory: 64Mi}
EOF
    done
}

cleanup() {
    oc -n "$NS" delete pod np-client --ignore-not-found --wait=false
    oc delete namespace "$CTL" --ignore-not-found --wait=false
}
trap cleanup EXIT
manifest | oc apply -f - || exit 1
for ns in "$NS" "$CTL"; do
    oc -n "$ns" wait --for=condition=Ready pod/np-client --timeout="$WAIT_TIMEOUT" || exit 1
done

# ---------------------------------------------------------------------------
# Descoberta
# ---------------------------------------------------------------------------
first_pod_ip() {   # <namespace> <label>
    oc -n "$1" get pod -l "$2" --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null
}

app_ip=$(oc -n "$NS" get pod "$app_pod" -o jsonpath='{.status.podIP}')
svc_ip=
[[ -n $APP_SVC ]] && svc_ip=$(oc -n "$NS" get svc "$APP_SVC" -o jsonpath='{.spec.clusterIP}')
route_host=$APP_ROUTE
[[ -z $route_host ]] && route_host=$(oc -n "$NS" get route -o jsonpath='{.items[0].spec.host}' 2>/dev/null)
console_host=$(oc -n openshift-console get route console -o jsonpath='{.spec.host}' 2>/dev/null)
[[ -z $route_host ]] && route_host=$console_host

redis_ip=; datagrid_ip=
[[ -n $REDIS_NS ]] && redis_ip=$(first_pod_ip "$REDIS_NS" "$REDIS_LABEL")
[[ -n $DATAGRID_NS ]] && datagrid_ip=$(first_pod_ip "$DATAGRID_NS" "$DATAGRID_LABEL")

dns_ip=$(oc -n openshift-dns get svc dns-default -o jsonpath='{.spec.clusterIP}')
con_ip=$(first_pod_ip openshift-console component=ui)
reg_ip=$(first_pod_ip openshift-image-registry docker-registry=default)
api_svc=$(oc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
api_url=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}')
api_host=${api_url#https://}
nodes=$(oc get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
masters=$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
# VIPs internos: existem no MNO bare metal / vSphere e ficam vazios no SNO.
api_vips=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.apiServerInternalIPs[*]}')
ingress_vips=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.ingressIPs[*]}')
# IP da API visto pelo bastion. Só interessa quando é diferente dos IPs internos.
api_public=$(getent ahostsv4 "${api_host%:*}" 2>/dev/null | awk 'NR==1 {print $1}')
[[ " $(echo $nodes $api_vips) " == *" $api_public "* ]] && api_public=
uwm_pod=$(oc -n openshift-user-workload-monitoring get pod prometheus-user-workload-0 \
    -o jsonpath='{.metadata.name}' 2>/dev/null)

oc get pods -A -l app=np-client -o wide
oc -n "$NS" get pod -l "$APP_LABEL" -o wide

# ---------------------------------------------------------------------------
# Testes
# ---------------------------------------------------------------------------
# check <esperado> <descrição> <host:porta> <namespace> <pod> [container]
check() {
    local expected=$1 desc=$2 target=$3 ns=$4 pod=$5 out result mark=OK
    out=$(oc -n "$ns" exec "$pod" ${6:+-c "$6"} -- bash -c \
        "timeout 5 bash -c '</dev/tcp/${target%:*}/${target##*:}' 2>/dev/null && echo ABERTO || echo BLOQUEADO" \
        </dev/null 2>/dev/null)
    [[ -n $out ]] && result=$out || result=ERRO_EXEC
    if [[ $expected == INFO ]]; then mark=INFO
    elif [[ $result != "$expected" ]]; then mark=FALHA; failures=$((failures + 1)); fi
    printf '%-6s %-10s %-42s %s\n' "$mark" "$result" "$desc" "$target"
}

skip() { printf '%-6s %-10s %s\n' PULADO - "$*"; }

for ns in "$NS" "$CTL"; do
    # No controle tudo deve estar aberto: prova que o bloqueio vem da policy.
    if [[ $ns == "$NS" ]]; then deny=BLOQUEADO; db=ABERTO; else deny=ABERTO; db=INFO; fi
    echo; echo "== Saída a partir de $ns"

    # Regra 1: DNS do cluster.
    check ABERTO "DNS do cluster (TCP)" "$dns_ip:53" "$ns" np-client

    # Regra 3: bancos. No controle é só informativo: o banco pode ter policy de entrada.
    if [[ -n $redis_ip ]]; then check $db "Redis ($REDIS_NS)" "$redis_ip:$REDIS_PORT" "$ns" np-client
    else skip "Redis: nenhum pod com $REDIS_LABEL em ${REDIS_NS:-(REDIS_NS vazio)}"; fi
    if [[ -n $datagrid_ip ]]; then check $db "Data Grid ($DATAGRID_NS)" "$datagrid_ip:$DATAGRID_PORT" "$ns" np-client
    else skip "Data Grid: nenhum pod com $DATAGRID_LABEL em ${DATAGRID_NS:-(DATAGRID_NS vazio)}"; fi
    # O console é liberado pela regra 3 dos laboratórios; o registry interno nunca é.
    if [[ -n $con_ip ]]; then
        if [[ $allowed_ns == *" openshift-console "* ]]; then
            check ABERTO "namespace liberado (console)" "$con_ip:8443" "$ns" np-client
        else
            check $deny "namespace não liberado (console)" "$con_ip:8443" "$ns" np-client
        fi
    else skip "console: pod não encontrado"; fi
    if [[ -n $reg_ip ]]; then check $deny "namespace não liberado (registry)" "$reg_ip:5000" "$ns" np-client
    else skip "registry: pod não encontrado"; fi

    # Regra 4: API, nós e rede de pods bloqueados; o resto liberado.
    check $deny "API pelo Service" "$api_svc:443" "$ns" np-client
    check $deny "API pelo nome/VIP" "$api_host" "$ns" np-client
    for ip in $masters; do check $deny "API no master" "$ip:6443" "$ns" np-client; done
    for ip in $api_vips; do check $deny "API no VIP interno" "$ip:6443" "$ns" np-client; done
    if [[ -n $api_public ]]; then
        # No controle é só informativo: a rede externa pode não aceitar a volta pelo IP público.
        [[ $ns == "$NS" ]] && public=BLOQUEADO || public=INFO
        check $public "API no IP visto pelo bastion" "$api_public:6443" "$ns" np-client
    fi
    for ip in $nodes; do
        check $deny "SSH do nó" "$ip:22" "$ns" np-client
        check $deny "kubelet do nó" "$ip:10250" "$ns" np-client
    done
    check ABERTO "destino externo" "$EXTERNAL" "$ns" np-client

    # Regra 5: rotas só em 80/443.
    if [[ -n $console_host ]]; then
        check ABERTO "Route do console por nome, 443 (DNS)" "$console_host:443" "$ns" np-client
        check ABERTO "Route do console por nome, 80" "$console_host:80" "$ns" np-client
    fi
    for ip in $ingress_vips; do
        check ABERTO "VIP das rotas, 443" "$ip:443" "$ns" np-client
        check $deny "VIP das rotas, porta não liberada (22)" "$ip:22" "$ns" np-client
    done
done

echo; echo "== Entrada na aplicação ($app_pod, porta $APP_PORT)"
check ABERTO "mesmo namespace, pod" "$app_ip:$APP_PORT" "$NS" np-client
check BLOQUEADO "outro namespace, pod" "$app_ip:$APP_PORT" "$CTL" np-client
if [[ -n $svc_ip ]]; then
    check ABERTO "mesmo namespace, Service $APP_SVC" "$svc_ip:$APP_PORT" "$NS" np-client
    check BLOQUEADO "outro namespace, Service $APP_SVC" "$svc_ip:$APP_PORT" "$CTL" np-client
else
    skip "testes pelo Service: APP_SVC vazio"
fi
check ABERTO "monitoramento da plataforma" "$app_ip:$APP_PORT" openshift-monitoring prometheus-k8s-0 prometheus
if [[ -n $uwm_pod ]]; then
    check ABERTO "user workload monitoring" "$app_ip:$APP_PORT" openshift-user-workload-monitoring "$uwm_pod" prometheus
else
    skip "user workload monitoring: não habilitado no cluster"
fi
while read -r pod node; do
    [[ -n $pod ]] || continue
    check ABERTO "router em $node" "$app_ip:$APP_PORT" openshift-ingress "$pod" router
done < <(oc -n openshift-ingress get pods -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default \
    --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}')

# 503 indica que o router não alcançou o pod; 000, que o bastion não alcançou o router.
if [[ -n $route_host ]]; then
    code=$(curl -ksS -m 15 -o /dev/null -w '%{http_code}' "https://$route_host/" 2>/dev/null)
    [[ $code != 000 && $code != 503 ]] && mark=OK || { mark=FALHA; failures=$((failures + 1)); }
    printf '%-6s %-10s %-42s %s\n' "$mark" "HTTP $code" "Route a partir do bastion" "$route_host"
else
    skip "Route a partir do bastion: nenhuma Route encontrada"
fi

echo; echo "Divergências: $failures"
((failures == 0))
