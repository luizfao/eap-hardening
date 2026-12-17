#!/bin/bash
# Descobre os IPs do cluster do contexto atual do oc e imprime as regras de saída 4 e 5
# de yaml/np-isolate-namespace-egress.yaml já preenchidas, prontas para colar.
#
# Somente consulta o cluster (get e um getent dentro do pod do router); não altera nada.
# Exige um usuário cluster-admin.
#
# Uso:
#   ./descobre_ips.sh            # bloqueia a rede dos nós inteira (machineNetwork)
#   MODO=nos ./descobre_ips.sh   # bloqueia só os IPs dos nós, um a um (/32)
#
# Use MODO=nos quando a machineNetwork contiver bancos ou outros serviços que as
# aplicações precisam acessar: a rede inteira no except também bloqueia esses destinos.
# Compatível com bash 4.0+ (RHEL 7 tem 4.2). Sem "set -u": no bash < 4.4 ele trata
# arrays vazios como variáveis não definidas.
set -o pipefail
[[ ${BASH_VERSINFO[0]} -ge 4 ]] || { echo "Requer bash 4 ou superior." >&2; exit 1; }

MODO=${MODO:-rede}
[[ $MODO == rede || $MODO == nos ]] || { echo "MODO deve ser 'rede' ou 'nos'." >&2; exit 1; }

oc whoami >/dev/null 2>&1 || { echo "oc não está logado em um cluster." >&2; exit 1; }

AVISOS=()
aviso() { AVISOS+=("$*"); }

# ---------------------------------------------------------------------------
# Funções de IPv4
# ---------------------------------------------------------------------------
eh_ipv4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
eh_cidr4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; }

ip2int() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    echo $(((a << 24) | (b << 16) | (c << 8) | d))
}

mascara() { (($1 == 0)) && echo 0 || echo $(((0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF)); }

# ip_na_rede <ip> <cidr>
ip_na_rede() {
    local m
    m=$(mascara "${2#*/}")
    (((($(ip2int "$1") & m)) == (($(ip2int "${2%/*}") & m))))
}

# rede_na_rede <cidr-interno> <cidr-externo>
rede_na_rede() {
    ((${1#*/} >= ${2#*/})) && ip_na_rede "${1%/*}" "$2"
}

# filtra_v4 <array-destino> <origem> <valores...>
# Guarda só os IPv4 no array e avisa sobre o que for ignorado (sem subshell, para não perder o aviso).
filtra_v4() {
    local destino=$1 origem=$2 v
    local -a v4=()
    shift 2
    for v in "$@"; do
        if eh_ipv4 "$v" || eh_cidr4 "$v"; then
            v4+=("$v")
        elif [[ -n $v ]]; then
            aviso "$origem: valor não IPv4 ignorado ($v). A regra 4 cobre só 0.0.0.0/0; em dual-stack, o IPv6 fica sem regra."
        fi
    done
    eval "$destino=(\"\${v4[@]}\")"
}

unicos() { awk 'NF && !visto[$0]++'; }

# ---------------------------------------------------------------------------
# Coleta
# ---------------------------------------------------------------------------
jp() { oc get "$@" 2>/dev/null; }

SERVIDOR=$(oc whoami --show-server)

filtra_v4 POD_NETS "clusterNetwork" $(jp network.config/cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}')
filtra_v4 SVC_NETS "serviceNetwork" $(jp network.config/cluster -o jsonpath='{.spec.serviceNetwork[*]}')

# Rede dos nós: platformStatus (bare metal, vSphere etc.); senão, o install-config.
MACHINE_RAW=$(jp infrastructure cluster -o jsonpath='{.status.platformStatus.*.machineNetworks[*]}')
ORIGEM_MACHINE="infrastructure/cluster"
if [[ -z $MACHINE_RAW ]]; then
    MACHINE_RAW=$(oc -n kube-system get cm cluster-config-v1 -o jsonpath='{.data.install-config}' 2>/dev/null |
        awk '/machineNetwork:/ {f=1; next}
             f && /cidr:/ {print $NF; next}
             f && /^ *[a-zA-Z]+:/ {f=0}')
    ORIGEM_MACHINE="install-config (kube-system/cluster-config-v1)"
fi
filtra_v4 MACHINE_NETS "machineNetwork" $MACHINE_RAW

# Nós: "nome ip" (somente o primeiro InternalIP IPv4 de cada nó).
mapfile -t NOS < <(jp nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' |
    while read -r nome ips; do
        for ip in $ips; do eh_ipv4 "$ip" && { echo "$nome $ip"; break; }; done
    done)
MASTERS=$(jp nodes -l node-role.kubernetes.io/master -o jsonpath='{.items[*].metadata.name}')

filtra_v4 API_VIPS "VIP da API" $(jp infrastructure cluster -o jsonpath='{.status.platformStatus.*.apiServerInternalIPs[*]}')
filtra_v4 INGRESS_VIPS "VIP das rotas" $(jp infrastructure cluster -o jsonpath='{.status.platformStatus.*.ingressIPs[*]}')
filtra_v4 API_EPS "endpoints da API" $(oc -n default get endpointslices -l kubernetes.io/service-name=kubernetes \
    -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null)

host_de() { sed -E 's#^[a-z]+://##; s#[:/].*$##' <<<"$1"; }
API_HOST=$(host_de "$(jp infrastructure cluster -o jsonpath='{.status.apiServerURL}')")
API_INT_HOST=$(host_de "$(jp infrastructure cluster -o jsonpath='{.status.apiServerInternalURI}')")
APPS_HOST=$(oc -n openshift-console get route console -o jsonpath='{.spec.host}' 2>/dev/null)
[[ -z $APPS_HOST ]] && APPS_HOST="teste.$(jp ingress.config/cluster -o jsonpath='{.spec.domain}')"

PUBLICACAO=$(oc -n openshift-ingress-operator get ingresscontroller default \
    -o jsonpath='{.status.endpointPublishingStrategy.type}' 2>/dev/null)
ROUTER=$(oc -n openshift-ingress get pod -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

# Resolução de nomes dentro do cluster (pelo pod do router, que usa o DNS do cluster)
# e fora (por esta máquina).
resolve_dentro() {
    [[ -n $ROUTER && -n $1 ]] || return
    oc -n openshift-ingress exec "$ROUTER" -c router -- getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | unicos
}
resolve_fora() {
    [[ -n $1 ]] && command -v getent >/dev/null || return
    getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | unicos
}
[[ -z $ROUTER ]] && aviso "Pod do router não encontrado: a resolução de nomes dentro do cluster foi pulada."
command -v getent >/dev/null || aviso "getent não existe nesta máquina: a resolução de nomes fora do cluster foi pulada."

declare -A RES
for h in "$API_HOST" "$API_INT_HOST" "$APPS_HOST"; do
    [[ -z $h ]] && continue
    RES["$h dentro"]=$(resolve_dentro "$h" | xargs)
    RES["$h fora"]=$(resolve_fora "$h" | xargs)
done

API_RESOLVIDOS=$(for h in "$API_HOST" "$API_INT_HOST"; do
    [[ -n $h ]] && echo ${RES["$h dentro"]} ${RES["$h fora"]}
done | tr ' ' '\n' | unicos)
APPS_RESOLVIDOS=$(echo ${RES["$APPS_HOST dentro"]} ${RES["$APPS_HOST fora"]} | tr ' ' '\n' | unicos)

# ---------------------------------------------------------------------------
# Cálculo das regras 4 e 5
# ---------------------------------------------------------------------------
EXCEPT=()        # "cidr|comentário"
coberto() {
    local e
    for e in "${EXCEPT[@]}"; do
        if [[ $1 == */* ]]; then rede_na_rede "$1" "${e%%|*}" && return 0
        else ip_na_rede "$1" "${e%%|*}" && return 0; fi
    done
    return 1
}
adiciona() { coberto "$1" || EXCEPT+=("$1|$2"); }

[[ ${#POD_NETS[@]} -eq 0 ]] && aviso "clusterNetwork não encontrada: a regra 4 ficaria sem a rede de pods. Não use o resultado."
for n in "${POD_NETS[@]}"; do adiciona "$n" "clusterNetwork (rede de pods)"; done
for n in "${SVC_NETS[@]}"; do adiciona "$n" "serviceNetwork (sozinha não bloqueia a API)"; done

MODO_EFETIVO=$MODO
if [[ $MODO == rede && ${#MACHINE_NETS[@]} -eq 0 ]]; then
    MODO_EFETIVO=nos
    aviso "machineNetwork não encontrada: usei os IPs dos nós, um a um (como MODO=nos)."
fi

if [[ $MODO_EFETIVO == rede ]]; then
    for n in "${MACHINE_NETS[@]}"; do
        adiciona "$n" "machineNetwork (rede dos nós)"
        ((${n#*/} < 24)) && aviso "machineNetwork $n é grande: bloqueia qualquer banco ou serviço nessa rede. Confira, ou use MODO=nos."
    done
fi
# Os nós ficam sempre cobertos: fora da machineNetwork ou no MODO=nos, entram um a um.
for l in "${NOS[@]}"; do adiciona "${l#* }/32" "nó ${l%% *}"; done
for ip in "${API_VIPS[@]}"; do adiciona "$ip/32" "VIP da API"; done
for ip in "${INGRESS_VIPS[@]}"; do adiciona "$ip/32" "VIP das rotas (liberado em 80/443 na regra 5)"; done
for ip in "${API_EPS[@]}"; do adiciona "$ip/32" "endpoint da API (Service kubernetes)"; done
for ip in $API_RESOLVIDOS; do adiciona "$ip/32" "IP resolvido de $API_HOST / $API_INT_HOST"; done

# Regra 5: IPs das rotas que a regra 4 bloqueou.
ROTAS=()
for ip in $(printf '%s\n' "${INGRESS_VIPS[@]}" $APPS_RESOLVIDOS | unicos); do
    eh_ipv4 "$ip" && coberto "$ip" && ROTAS+=("$ip")
done

case $PUBLICACAO in
    HostNetwork) ;;
    LoadBalancerService)
        aviso "Router publicado como LoadBalancerService: o tráfego para as rotas pode ser traduzido para o IP do pod do router, e a regra 5 não o liberaria. Se a Route falhar, crie uma regra de saída para o namespace openshift-ingress nas portas 80 e 443." ;;
    "") aviso "Não foi possível ler a publicação do router (ingresscontroller default)." ;;
    *) aviso "Router publicado como $PUBLICACAO: teste o acesso às rotas a partir de um pod após aplicar." ;;
esac
[[ -z $APPS_RESOLVIDOS && ${#INGRESS_VIPS[@]} -eq 0 ]] && aviso "Nenhum IP das rotas foi descoberto: confira a regra 5 manualmente."

# ---------------------------------------------------------------------------
# Relatório
# ---------------------------------------------------------------------------
lista() { [[ $# -gt 0 && -n ${1:-} ]] && echo "$*" || echo "(nenhum)"; }

cat <<EOF
======================================================================
Cluster: $SERVIDOR
Modo:    $MODO_EFETIVO
======================================================================

== Valores descobertos
Rede de pods (clusterNetwork):  $(lista "${POD_NETS[@]}")
Rede de Services:               $(lista "${SVC_NETS[@]}")
Rede dos nós (machineNetwork):  $(lista "${MACHINE_NETS[@]}")   [origem: $ORIGEM_MACHINE]
VIP da API:                     $(lista "${API_VIPS[@]}")
VIP das rotas:                  $(lista "${INGRESS_VIPS[@]}")
Endpoints da API:               $(lista "${API_EPS[@]}")
Publicação do router:           ${PUBLICACAO:-desconhecida}

Nós (InternalIP):
EOF
for l in "${NOS[@]}"; do
    nome=${l%% *}; papel=worker
    [[ " $MASTERS " == *" $nome "* ]] && papel=master
    printf '  %-15s %-7s %s\n' "${l#* }" "$papel" "$nome"
done

echo
echo "Resolução de nomes (dentro = DNS do cluster; fora = esta máquina):"
for h in "$API_HOST" "$API_INT_HOST" "$APPS_HOST"; do
    [[ -z $h ]] && continue
    printf '  %s\n    dentro: %s\n    fora:   %s\n' "$h" "${RES["$h dentro"]:-(nada)}" "${RES["$h fora"]:-(nada)}"
done

echo
echo "== Trecho para colar em yaml/np-isolate-namespace-egress.yaml (substitui as regras 4 e 5)"
echo
cat <<'EOF'
    # 4. Saída para redes externas (Bancos, APIs, Internet), BLOQUEANDO SDN e Control Plane
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
EOF
for e in "${EXCEPT[@]}"; do printf '              - %-20s # %s\n' "${e%%|*}" "${e#*|}"; done
if [[ ${#ROTAS[@]} -gt 0 ]]; then
    cat <<'EOF'

    # 5. Libera APENAS HTTP/HTTPS (80/443) para o Router (Rotas *.apps)
    # Obrigatória: os IPs abaixo estão bloqueados na regra 4.
    - to:
EOF
    for ip in "${ROTAS[@]}"; do printf '        - ipBlock:\n            cidr: %s/32\n' "$ip"; done
    cat <<'EOF'
      ports:
        - protocol: TCP
          port: 80
        - protocol: TCP
          port: 443
EOF
else
    echo
    echo "    # Regra 5: nenhum IP das rotas está bloqueado pela regra 4. Remova a regra 5."
fi

echo
if [[ ${#AVISOS[@]} -gt 0 ]]; then
    echo "== Avisos"
    for a in "${AVISOS[@]}"; do echo "  - $a"; done
else
    echo "== Avisos: nenhum"
fi
cat <<'EOF'

Antes de aplicar, confira que nenhum IP do laboratório restou no arquivo:
  grep -n TROCAR yaml/np-isolate-namespace-egress.yaml
EOF
