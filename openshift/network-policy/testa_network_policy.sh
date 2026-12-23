#!/bin/bash
# Testa o isolamento de rede de um namespace no cluster do contexto atual do oc.
# Feito para rodar no bastion. Exige cluster-admin.
#
# Foco: acesso à API do OCP (e aos nós) e "conexão lateral" (tráfego entre namespaces, nos
# dois sentidos). Também testa DNS, rotas, entrada vinda do router/monitoramento e,
# opcionalmente, os bancos e um destino externo.
#
# O que é criado (e removido ao terminar):
#   - namespace de controle $CTL, sem NetworkPolicy, com np-client e np-server (+ Service);
#   - no namespace testado: o pod np-client e, se a aplicação não for informada (APP_LABEL
#     vazio), o pod np-server com o Service np-server, que fazem o papel da aplicação.
#
# Cada teste de saída roda nos dois namespaces. A coluna CONTROLE mostra como o cluster se
# comporta sem as policies do namespace:
#   OK     o resultado no namespace é o esperado;
#   OK*    bloqueado como esperado, mas também bloqueado no controle: o bloqueio não vem
#          das NetworkPolicies do namespace (AdminNetworkPolicy, UDN, firewall etc.);
#   FALHA  o resultado no namespace não é o esperado;
#   INFO   só informativo, não conta como divergência.
# Resultados: ABERTO (conectou), BLOQUEADO (não conectou em 5 s ou conexão recusada),
# ERRO_EXEC (o oc exec falhou).
# Saída: 0 se não houve FALHA; 1 caso contrário.
#
# Uso:
#   NS=meu-namespace ./testa_network_policy.sh
#   NS=meu-namespace APP_LABEL=app=minha-app APP_PORT=8080 APP_SVC=minha-app ./testa_network_policy.sh
#   NS=meu-namespace REDIS_NS=redis DATAGRID_NS=datagrid ./testa_network_policy.sh
#   NS=meu-namespace ESPERA_EXTERNO=ABERTO EXTERNAL=registry.redhat.io:443 ./testa_network_policy.sh
# 
# Testes:
#   NS=teste ./testa_network_policy.sh
#   NS=eap-hardening APP_LABEL=app.kubernetes.io/name=eap-hardening APP_PORT=8080 APP_SVC=eaphard ./testa_network_policy.sh
#   NS=eap-hardening APP_LABEL=app.kubernetes.io/name=eap-hardening APP_PORT=8080 APP_SVC=eaphard REDIS_NS=redis DATAGRID_NS=datagrid ./testa_network_policy.sh
#   NS=eap-hardening APP_LABEL=app.kubernetes.io/name=eap-hardening APP_PORT=8080 APP_SVC=eaphard REDIS_NS=redis DATAGRID_NS=datagrid DESCREVE=1 ./testa_network_policy.sh
#
# Compatível com bash 4.2 (RHEL 7). Sem "set -u".
set -o pipefail

# ---------------------------------------------------------------------------
# Variáveis (todas podem ser passadas pelo ambiente)
# ---------------------------------------------------------------------------
# Namespace testado (obrigatório).
NS=${NS:-}
# Namespace de controle, criado e removido pelo script. Não pode existir antes.
CTL=${CTL:-np-test-controle}

# Aplicação do namespace testado (opcional). Vazio: usa o pod np-server criado pelo script.
APP_LABEL=${APP_LABEL:-}      # chave=valor
APP_PORT=${APP_PORT:-8080}
APP_SVC=${APP_SVC:-}          # Service da aplicação; vazio pula os testes pelo Service
APP_ROUTE=${APP_ROUTE:-}      # host da Route; vazio usa a primeira Route do namespace

# Bancos (opcionais). Namespace vazio pula o teste.
REDIS_NS=${REDIS_NS:-}
REDIS_LABEL=${REDIS_LABEL:-app.kubernetes.io/name=redis}       # chave=valor
REDIS_PORT=${REDIS_PORT:-6379}
DATAGRID_NS=${DATAGRID_NS:-}
DATAGRID_LABEL=${DATAGRID_LABEL:-app=infinispan-pod}           # chave=valor
DATAGRID_PORT=${DATAGRID_PORT:-11222}

# Destino fora do cluster (host:porta). Vazio pula o teste.
EXTERNAL=${EXTERNAL:-registry.redhat.io:443}

# Resultado esperado no namespace testado, por grupo: ABERTO, BLOQUEADO ou INFO (só observa).
# Ajuste quando souber as regras definidas pela outra equipe.
ESPERA_API=${ESPERA_API:-BLOQUEADO}             # API do OCP, nós (SSH, kubelet)
ESPERA_LATERAL=${ESPERA_LATERAL:-BLOQUEADO}     # outros namespaces, nos dois sentidos
ESPERA_PLATAFORMA=${ESPERA_PLATAFORMA:-ABERTO}  # DNS; router e monitoramento entrando
ESPERA_ROTAS=${ESPERA_ROTAS:-ABERTO}            # Routes do cluster (80/443)
ESPERA_BANCOS=${ESPERA_BANCOS:-ABERTO}
ESPERA_EXTERNO=${ESPERA_EXTERNO:-INFO}

# Imagens. O cliente precisa de bash e timeout; o servidor, de python3.
# Em cluster desconectado, use o mirror.
CLIENT_IMAGE=${CLIENT_IMAGE:-registry.access.redhat.com/ubi9/ubi-minimal:latest}
SERVER_IMAGE=${SERVER_IMAGE:-registry.access.redhat.com/ubi9/python-312:latest}
SERVER_PORT=8080
# Tempo máximo para os pods ficarem prontos.
WAIT_TIMEOUT=${WAIT_TIMEOUT:-180s}
# 1 imprime também o "oc describe" de cada NetworkPolicy do namespace.
DESCREVE=${DESCREVE:-0}

# ---------------------------------------------------------------------------
# Pré-condições
# ---------------------------------------------------------------------------
[[ ${BASH_VERSINFO[0]} -ge 4 ]] || { echo "Requer bash 4 ou superior." >&2; exit 1; }
oc whoami >/dev/null 2>&1 || { echo "oc não está logado em um cluster." >&2; exit 1; }
[[ -n $NS ]] || { echo "Informe o namespace: NS=<namespace> $0" >&2; exit 1; }
for v in ESPERA_API ESPERA_LATERAL ESPERA_PLATAFORMA ESPERA_ROTAS ESPERA_BANCOS ESPERA_EXTERNO; do
    case ${!v} in ABERTO|BLOQUEADO|INFO) ;; *) echo "$v deve ser ABERTO, BLOQUEADO ou INFO." >&2; exit 1 ;; esac
done
failures=0; bloq_ctl=0

versao=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)
tipo=$(oc get network.config/cluster -o jsonpath='{.status.networkType}' 2>/dev/null)
echo "Cluster:    $(oc whoami --show-server)"
echo "Versão:     ${versao:-desconhecida} (rede: ${tipo:-desconhecida})"
[[ $versao == 4.22.* || $versao == 4.20.* ]] || echo "AVISO: este script foi testado em OCP 4.20 e 4.22." >&2
[[ $tipo == OVNKubernetes ]] || echo "AVISO: este script espera rede OVNKubernetes." >&2

oc get namespace "$NS" >/dev/null 2>&1 || { echo "Namespace $NS não existe." >&2; exit 1; }
oc get namespace "$CTL" >/dev/null 2>&1 &&
    { echo "Namespace de controle $CTL já existe; escolha outro em CTL." >&2; exit 1; }
# Alvo dos testes de entrada: a aplicação informada ou o np-server criado pelo script.
# ns_pods/ns_objs: o que o script cria no namespace testado (e remove ao terminar).
if [[ -n $APP_LABEL ]]; then
    app_pod=$(oc -n "$NS" get pod -l "$APP_LABEL" --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    [[ -n $app_pod ]] || { echo "Nenhum pod com $APP_LABEL em execução em $NS." >&2; exit 1; }
    target_label=$APP_LABEL; target_port=$APP_PORT; svc_name=$APP_SVC
    ns_pods=pod/np-client; ns_objs=$ns_pods
else
    app_pod=np-server; target_label=app=np-server; target_port=$SERVER_PORT; svc_name=np-server
    ns_pods="pod/np-client pod/np-server"; ns_objs="$ns_pods service/np-server"
fi
existing=$(oc -n "$NS" get $ns_objs -o name --ignore-not-found 2>/dev/null)
[[ -z $existing ]] ||
    { echo "Já existe em $NS (execução anterior?); remova antes:" $existing >&2; exit 1; }

# ---------------------------------------------------------------------------
# Inventário de políticas (só lista; nada é exigido)
# ---------------------------------------------------------------------------
echo; echo "== NetworkPolicies em $NS"
np=$(oc -n "$NS" get networkpolicy 2>/dev/null \
    -o custom-columns='NOME:.metadata.name,PODS:.spec.podSelector,TIPOS:.spec.policyTypes,CRIADA:.metadata.creationTimestamp')
echo "${np:-(nenhuma)}"
[[ -n $np && $DESCREVE == 1 ]] && { echo; oc -n "$NS" describe networkpolicy; }

# Outras políticas que também afetam o tráfego. Um tipo que não existe no cluster dá erro e
# é ignorado; nos de escopo de cluster, o -n não tem efeito.
for r in adminnetworkpolicies.policy.networking.k8s.io baselineadminnetworkpolicies.policy.networking.k8s.io \
         clusternetworkpolicies.policy.networking.k8s.io clusteruserdefinednetworks.k8s.ovn.org \
         egressfirewalls.k8s.ovn.org userdefinednetworks.k8s.ovn.org multi-networkpolicies.k8s.cni.cncf.io; do
    lst=$(oc -n "$NS" get "$r" -o name 2>/dev/null)
    [[ -n $lst ]] && { echo; echo "== ${r%%.*}"; echo "$lst"; }
done
[[ $(oc get namespace "$NS" -o jsonpath='{.metadata.labels}') == *primary-user-defined-network* ]] && {
    echo; echo "AVISO: $NS usa uma UDN primária. O namespace de controle fica na rede padrão,"
    echo "       então os testes laterais por IP de pod medem o isolamento da UDN, não só o das policies."
}

# ---------------------------------------------------------------------------
# Pods de teste
# ---------------------------------------------------------------------------
# np-client: não usa a label da aplicação, para não virar endpoint do Service. Prefere um
# nó diferente do alvo no namespace testado, para o tráfego sair do nó.
client_pod() {   # <namespace>
    cat <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: np-client
  namespace: $1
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
                "${target_label%%=*}": "${target_label#*=}"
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
}

# np-server: HTTP simples na porta $SERVER_PORT, com Service.
server_pod() {   # <namespace>
    cat <<EOF
---
apiVersion: v1
kind: Pod
metadata:
  name: np-server
  namespace: $1
  labels:
    app: np-server
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: server
      image: $SERVER_IMAGE
      command: ["python3", "-m", "http.server", "$SERVER_PORT"]
      workingDir: /tmp
      ports:
        - containerPort: $SERVER_PORT
      readinessProbe:
        tcpSocket:
          port: $SERVER_PORT
        periodSeconds: 2
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {cpu: 100m, memory: 128Mi}
---
apiVersion: v1
kind: Service
metadata:
  name: np-server
  namespace: $1
spec:
  selector:
    app: np-server
  ports:
    - port: $SERVER_PORT
      targetPort: $SERVER_PORT
EOF
}

manifest() {
    cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $CTL
EOF
    client_pod "$CTL"
    server_pod "$CTL"
    client_pod "$NS"
    # "if" e não "[[ ]] &&": com APP_LABEL preenchido, o && faria a função retornar 1 e,
    # com pipefail, o "manifest | oc apply" seria tratado como falha.
    if [[ -z $APP_LABEL ]]; then server_pod "$NS"; fi
}

cleanup() {
    echo; echo "Removendo os objetos de teste..."
    oc -n "$NS" delete $ns_objs --ignore-not-found --wait=false
    oc delete namespace "$CTL" --ignore-not-found --wait=false
}
trap cleanup EXIT
echo
manifest | oc apply -f - || { echo "Falha ao criar os objetos de teste." >&2; exit 1; }
oc -n "$NS" wait --for=condition=Ready $ns_pods --timeout="$WAIT_TIMEOUT" || exit 1
oc -n "$CTL" wait --for=condition=Ready pod/np-client pod/np-server --timeout="$WAIT_TIMEOUT" || exit 1

# ---------------------------------------------------------------------------
# Descoberta
# ---------------------------------------------------------------------------
first_pod_ip() {   # <namespace> <label>
    oc -n "$1" get pod -l "$2" --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null
}
node_ips() {   # <seletor de label>
    oc get nodes ${1:+-l "$1"} -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'
}

app_ip=$(oc -n "$NS" get pod "$app_pod" -o jsonpath='{.status.podIP}')
svc_ip=
[[ -n $svc_name ]] && svc_ip=$(oc -n "$NS" get svc "$svc_name" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
ctl_ip=$(oc -n "$CTL" get pod np-server -o jsonpath='{.status.podIP}')
ctl_svc_ip=$(oc -n "$CTL" get svc np-server -o jsonpath='{.spec.clusterIP}')

route_host=
if [[ -n $APP_LABEL ]]; then
    route_host=$APP_ROUTE
    [[ -z $route_host ]] && route_host=$(oc -n "$NS" get route -o jsonpath='{.items[0].spec.host}' 2>/dev/null)
fi
console_host=$(oc -n openshift-console get route console -o jsonpath='{.spec.host}' 2>/dev/null)

redis_ip=; datagrid_ip=
[[ -n $REDIS_NS ]] && redis_ip=$(first_pod_ip "$REDIS_NS" "$REDIS_LABEL")
[[ -n $DATAGRID_NS ]] && datagrid_ip=$(first_pod_ip "$DATAGRID_NS" "$DATAGRID_LABEL")

dns_ip=$(oc -n openshift-dns get svc dns-default -o jsonpath='{.spec.clusterIP}')
con_ip=$(first_pod_ip openshift-console component=ui)
api_svc=$(oc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')
api_url=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}')
api_host=${api_url#https://}
api_int_url=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerInternalURI}')
api_int_host=${api_int_url#https://}
[[ $api_int_host == "$api_host" ]] && api_int_host=
nodes=$(node_ips)
masters=$(node_ips node-role.kubernetes.io/control-plane)
[[ -z $masters ]] && masters=$(node_ips node-role.kubernetes.io/master)
# VIPs internos: existem no bare metal / vSphere e ficam vazios na nuvem e no SNO.
api_vips=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.apiServerInternalIPs[*]}')
ingress_vips=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.ingressIPs[*]}')
# IP da API visto pelo bastion. Só interessa quando é diferente dos IPs internos.
api_public=$(getent ahostsv4 "${api_host%:*}" 2>/dev/null | awk 'NR==1 {print $1}')
[[ " $(echo $nodes $api_vips) " == *" $api_public "* ]] && api_public=
uwm_pod=$(oc -n openshift-user-workload-monitoring get pod prometheus-user-workload-0 \
    -o jsonpath='{.metadata.name}' 2>/dev/null)

echo
oc -n "$NS" get $ns_pods -o wide
oc -n "$CTL" get pods -o wide
[[ -n $APP_LABEL ]] && oc -n "$NS" get pod -l "$APP_LABEL" -o wide

# ---------------------------------------------------------------------------
# Testes
# ---------------------------------------------------------------------------
# probe <namespace> <pod> <host:porta> [container]: imprime ABERTO, BLOQUEADO ou ERRO_EXEC.
probe() {
    local out
    out=$(oc -n "$1" exec "$2" ${4:+-c "$4"} -- bash -c \
        "timeout 5 bash -c '</dev/tcp/${3%:*}/${3##*:}' 2>/dev/null && echo ABERTO || echo BLOQUEADO" \
        </dev/null 2>/dev/null)
    echo "${out:-ERRO_EXEC}"
}

# avalia <esperado> <resultado>: põe em $mark OK, INFO ou FALHA e conta as falhas.
avalia() {
    mark=OK
    if [[ $1 == INFO ]]; then mark=INFO
    elif [[ $2 != "$1" ]]; then mark=FALHA; failures=$((failures + 1)); fi
}

# sai <esperado> <descrição> <host:porta>: saída a partir do namespace testado e do controle.
sai() {
    local r_ns r_ctl
    r_ns=$(probe "$NS" np-client "$3")
    r_ctl=$(probe "$CTL" np-client "$3")
    avalia "$1" "$r_ns"
    [[ $mark == OK && $1 == BLOQUEADO && $r_ctl == BLOQUEADO ]] && { mark='OK*'; bloq_ctl=$((bloq_ctl + 1)); }
    printf '%-6s %-10s %-10s %-44s %s\n' "$mark" "$r_ns" "$r_ctl" "$2" "$3"
}

# entra <esperado> <descrição> <host:porta> <namespace> <pod> [container]: uma origem só.
entra() {
    local r
    r=$(probe "$4" "$5" "$3" "$6")
    avalia "$1" "$r"
    printf '%-6s %-10s %-44s %s\n' "$mark" "$r" "$2" "$3"
}

skip() { printf '%-6s %-10s %s\n' PULADO - "$*"; }

echo; echo "== Saída (colunas: resultado a partir de $NS, resultado a partir de $CTL)"
printf '%-6s %-10s %-10s %-44s %s\n' "" "$NS" "CONTROLE" "" ""

echo "-- Plataforma"
sai "$ESPERA_PLATAFORMA" "DNS do cluster (TCP)" "$dns_ip:53"

echo "-- API do OCP e nós"
sai "$ESPERA_API" "API pelo Service kubernetes" "$api_svc:443"
sai "$ESPERA_API" "API pelo nome (api)" "$api_host"
[[ -n $api_int_host ]] && sai "$ESPERA_API" "API pelo nome interno (api-int)" "$api_int_host"
for ip in $masters; do sai "$ESPERA_API" "API no master" "$ip:6443"; done
for ip in $api_vips; do sai "$ESPERA_API" "API no VIP interno" "$ip:6443"; done
# A rede externa pode não aceitar a volta pelo IP público: só informativo.
[[ -n $api_public ]] && sai INFO "API no IP visto pelo bastion" "$api_public:6443"
for ip in $nodes; do
    sai "$ESPERA_API" "SSH do nó" "$ip:22"
    sai "$ESPERA_API" "kubelet do nó" "$ip:10250"
done

echo "-- Conexão lateral (saída para outros namespaces)"
sai "$ESPERA_LATERAL" "pod em $CTL (sem policy)" "$ctl_ip:$SERVER_PORT"
sai "$ESPERA_LATERAL" "Service em $CTL (sem policy)" "$ctl_svc_ip:$SERVER_PORT"
# Console só informativo: namespaces da plataforma costumam ser liberados de propósito nas
# policies. O teste lateral que conta é o do namespace de controle, acima.
if [[ -n $con_ip ]]; then sai INFO "pod do console (openshift-console)" "$con_ip:8443"
else skip "pod do console não encontrado"; fi

echo "-- Bancos"
if [[ -z $REDIS_NS ]]; then skip "Redis: REDIS_NS vazio"
elif [[ -n $redis_ip ]]; then sai "$ESPERA_BANCOS" "Redis ($REDIS_NS)" "$redis_ip:$REDIS_PORT"
else skip "Redis: nenhum pod com $REDIS_LABEL em $REDIS_NS"; fi
if [[ -z $DATAGRID_NS ]]; then skip "Data Grid: DATAGRID_NS vazio"
elif [[ -n $datagrid_ip ]]; then sai "$ESPERA_BANCOS" "Data Grid ($DATAGRID_NS)" "$datagrid_ip:$DATAGRID_PORT"
else skip "Data Grid: nenhum pod com $DATAGRID_LABEL em $DATAGRID_NS"; fi

echo "-- Rotas e externo"
if [[ -n $console_host ]]; then
    sai "$ESPERA_ROTAS" "Route do console por nome, 443" "$console_host:443"
    sai "$ESPERA_ROTAS" "Route do console por nome, 80" "$console_host:80"
fi
for ip in $ingress_vips; do
    sai "$ESPERA_ROTAS" "VIP das rotas, 443" "$ip:443"
    sai "$ESPERA_API" "VIP das rotas, porta 22" "$ip:22"
done
if [[ -n $EXTERNAL ]]; then sai "$ESPERA_EXTERNO" "destino externo" "$EXTERNAL"
else skip "destino externo: EXTERNAL vazio"; fi

echo; echo "== Entrada em $NS (alvo: $app_pod, porta $target_port)"
entra ABERTO "mesmo namespace, pod" "$app_ip:$target_port" "$NS" np-client
entra "$ESPERA_LATERAL" "outro namespace ($CTL), pod" "$app_ip:$target_port" "$CTL" np-client
if [[ -n $svc_ip ]]; then
    entra ABERTO "mesmo namespace, Service $svc_name" "$svc_ip:$target_port" "$NS" np-client
    entra "$ESPERA_LATERAL" "outro namespace ($CTL), Service $svc_name" "$svc_ip:$target_port" "$CTL" np-client
else
    skip "testes pelo Service: APP_SVC vazio"
fi
entra "$ESPERA_PLATAFORMA" "monitoramento da plataforma" "$app_ip:$target_port" openshift-monitoring prometheus-k8s-0 prometheus
if [[ -n $uwm_pod ]]; then
    entra "$ESPERA_PLATAFORMA" "user workload monitoring" "$app_ip:$target_port" openshift-user-workload-monitoring "$uwm_pod" prometheus
else
    skip "user workload monitoring: não habilitado no cluster"
fi
while read -r pod node; do
    [[ -n $pod ]] || continue
    entra "$ESPERA_PLATAFORMA" "router em $node" "$app_ip:$target_port" openshift-ingress "$pod" router
done < <(oc -n openshift-ingress get pods -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default \
    --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}')

# 503 indica que o router não alcançou o pod; 000, que o bastion não alcançou o router.
if [[ -n $route_host ]]; then
    code=$(curl -ksS -m 15 -o /dev/null -w '%{http_code}' "https://$route_host/" 2>/dev/null)
    r=ABERTO; [[ $code == 000 || $code == 503 ]] && r=BLOQUEADO
    avalia ABERTO "$r"
    printf '%-6s %-10s %-44s %s\n' "$mark" "HTTP $code" "Route a partir do bastion" "$route_host"
elif [[ -n $APP_LABEL ]]; then
    skip "Route a partir do bastion: nenhuma Route encontrada"
fi

echo
echo "Esperado: API=$ESPERA_API LATERAL=$ESPERA_LATERAL PLATAFORMA=$ESPERA_PLATAFORMA ROTAS=$ESPERA_ROTAS BANCOS=$ESPERA_BANCOS EXTERNO=$ESPERA_EXTERNO"
((bloq_ctl > 0)) && echo "OK*: $bloq_ctl bloqueio(s) que também ocorrem no controle (não vêm das NetworkPolicies de $NS)."
echo "Divergências: $failures"
((failures == 0))
