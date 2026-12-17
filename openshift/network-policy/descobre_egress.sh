#!/bin/bash
# Descobre para quais IPs e portas cada namespace abre conexões de saída, para trocar a
# regra 4 de yaml/np-isolate-namespace-egress.yaml (0.0.0.0/0 com except) por uma lista de
# destinos liberados sem quebrar as aplicações. As policies são individuais: mesmo quando
# recebe um lote, o script gera um relatório e uma proposta de regra 4 por namespace.
#
# Duas fontes, que se completam:
#   1. Log de ACL do OVN-Kubernetes: a anotação k8s.ovn.org/acl-logging no namespace faz o
#      OVN registrar, em cada nó, o tráfego liberado ou negado pelas NetworkPolicies do
#      namespace (src, dst, protocolo, porta). O OVN registra pacotes, não conexões (uma
#      conexão pode gerar várias linhas: syn, ack, fin, retransmissões), por isso o relatório
#      não conta conexões: só lista destino, porta e situação. Exige que a policy de saída já
#      esteja aplicada: namespace sem policy de saída não gera log. A anotação não altera o tráfego.
#   2. Foto das conexões abertas (/proc/net/tcp e udp de cada pod, via oc exec): pega as
#      conexões antigas que o log não vê, como pools de conexão com bancos abertos antes do
#      log ser ligado. SYN_SENT parado costuma ser uma conexão que a policy está bloqueando.
#
# Os dados se acumulam em $SAIDA a cada coleta (os logs dos nós giram), então rode a coleta
# várias vezes durante a observação. Cubra um ciclo de negócio completo: lotes noturnos,
# fechamento de mês, rotinas semanais. Os relatórios ficam em $SAIDA/<namespace>/.
#
# Uso:
#   ./descobre_egress.sh liga      <lote|namespace> [--confirma]   # anota os namespaces (log ligado)
#   ./descobre_egress.sh coleta    <lote|namespace>                # lê logs e conexões, gera os relatórios
#   ./descobre_egress.sh relatorio <lote|namespace>                # só refaz os relatórios com o que já coletou
#   ./descobre_egress.sh desliga   <lote|namespace> [--confirma]   # remove a anotação
#
# <lote> é um arquivo com um namespace por linha; se não existir arquivo com esse nome, o
# argumento é tratado como o nome de um namespace.
# Sem --confirma, liga e desliga só mostram o que fariam, como em aplica_yaml.sh.
# coleta e relatorio só leem o cluster. Exige cluster-admin (oc adm node-logs e oc exec).
# Compatível com bash 4.2 (RHEL 7). Sem "set -u", como em descobre_ips.sh.
set -o pipefail
[[ ${BASH_VERSINFO[0]} -ge 4 ]] || { echo "Requer bash 4 ou superior." >&2; exit 1; }

# ---------------------------------------------------------------------------
# Variáveis (todas podem ser passadas pelo ambiente)
# ---------------------------------------------------------------------------
ANOTACAO=k8s.ovn.org/acl-logging
# info nas duas: "allow" mostra o que a aplicação usa; "deny" mostra o que ela já tenta e não consegue.
VALOR=${VALOR:-'{"deny":"info","allow":"info"}'}
SNAPSHOT=${SNAPSHOT:-1}      # 0 pula a foto das conexões abertas (oc exec nos pods)
RDNS=${RDNS:-1}              # 0 não faz DNS reverso dos destinos externos (feito por esta máquina)

ACAO=${1:-}
LOTE=${2:-}
CONFIRMA=false
for arg in "$@"; do [[ $arg == --confirma ]] && CONFIRMA=true; done

uso() { sed -n '/^# Uso:/,/^# Compat/p' "$0" | sed 's/^# \{0,1\}//' | grep -v '^Compat'; exit 1; }
[[ $ACAO == liga || $ACAO == desliga || $ACAO == coleta || $ACAO == relatorio ]] || uso
[[ -n $LOTE ]] || uso
if [[ -f $LOTE ]]; then
    mapfile -t NAMESPACES < <(awk 'NF && $1 !~ /^#/ && !v[$1]++ {print $1}' "$LOTE")
    [[ ${#NAMESPACES[@]} -gt 0 ]] || { echo "Lote vazio: $LOTE" >&2; exit 1; }
    ORIGEM="lote $LOTE"
elif [[ $LOTE =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ && ${#LOTE} -le 63 ]]; then
    NAMESPACES=("$LOTE")
    ORIGEM="namespace"
else
    echo "Não é arquivo de lote nem nome de namespace válido: $LOTE" >&2; exit 1
fi
oc whoami >/dev/null 2>&1 || { echo "oc não está logado em um cluster." >&2; exit 1; }

SERVIDOR=$(oc whoami --show-server)
CLUSTER=$(sed -E 's#^[a-z]+://##; s#[:/].*$##; s#^api\.##' <<<"$SERVIDOR")
SAIDA=${SAIDA:-egress-$CLUSTER}

echo "Cluster:    $SERVIDOR"
echo "Ação:       $ACAO"
echo "Namespaces: ${#NAMESPACES[@]} ($ORIGEM)"

anotacao_de() {
    oc get namespace "$1" -o jsonpath="{.metadata.annotations.${ANOTACAO//./\\.}}" 2>/dev/null
}
tem_egress() {   # alguma NetworkPolicy do namespace com policyTypes Egress
    oc -n "$1" get networkpolicy -o jsonpath='{.items[*].spec.policyTypes[*]}' 2>/dev/null | grep -qw Egress
}

# ---------------------------------------------------------------------------
# liga / desliga
# ---------------------------------------------------------------------------
if [[ $ACAO == liga || $ACAO == desliga ]]; then
    [[ $CONFIRMA == false ]] && echo "ATENCAO: Simulacao. Nenhuma alteracao sera realizada."
    for ns in "${NAMESPACES[@]}"; do
        if ! oc get namespace "$ns" >/dev/null 2>&1; then
            echo "PULADO   $ns: namespace não existe"; continue
        fi
        atual=$(anotacao_de "$ns")
        if [[ $ACAO == liga ]]; then
            if [[ -n $atual && $atual != "$VALOR" ]]; then
                echo "PULADO   $ns: já tem $ANOTACAO=$atual (configurado por outra pessoa; não sobrescrevo)"
                continue
            fi
            tem_egress "$ns" || echo "AVISO    $ns: sem NetworkPolicy de saída; o log não registrará a saída deste namespace"
            CMD=(oc annotate namespace "$ns" --overwrite "$ANOTACAO=$VALOR")
        else
            if [[ -z $atual ]]; then echo "PULADO   $ns: sem a anotação"; continue; fi
            if [[ $atual != "$VALOR" ]]; then
                echo "PULADO   $ns: $ANOTACAO=$atual não foi colocada por este script"; continue
            fi
            CMD=(oc annotate namespace "$ns" "$ANOTACAO-")
        fi
        printf '%q ' "${CMD[@]}"; echo
        [[ $CONFIRMA == true ]] && "${CMD[@]}"
    done
    [[ $ACAO == liga ]] && cat <<'EOF'

Se os namespaces forem gerenciados por GitOps (Argo CD etc.), a anotação pode ser removida na
próxima sincronização ou aparecer como divergência: inclua-a no repositório durante a observação.
EOF
    exit 0
fi

# ---------------------------------------------------------------------------
# coleta / relatorio
# ---------------------------------------------------------------------------
mkdir -p "$SAIDA" || exit 1
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
AGORA=$(date -u +%Y-%m-%dT%H:%M:%S)
AVISOS=()                    # gerais: valem para todos os relatórios
declare -A AVISOS_NS         # por namespace: uma mensagem por linha
aviso() { AVISOS+=("$*"); }
aviso_ns() { local ns=$1; shift; AVISOS_NS[$ns]+="$*"$'\n'; }

printf '%s\n' "${NAMESPACES[@]}" >"$TMP/namespaces"

# Referência para identificar os IPs: "ip<TAB>tipo<TAB>identificação". Fica acumulada em
# $SAIDA/ips.tsv para identificar pods que já não existem; o valor mais recente prevalece.
{
    oc get pods -A -o jsonpath='{range .items[?(@.status.podIP)]}{.spec.hostNetwork}{"\t"}{.status.podIP}{"\t"}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' |
        awk -F'\t' '$1 != "true" {print $2 "\tpod\t" $3}'
    oc get svc -A -o jsonpath='{range .items[*]}{.spec.clusterIP}{"\t"}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' |
        awk -F'\t' '$1 ~ /^[0-9a-f.:]+$/ {print $1 "\tsvc\t" $2}'
    # Endpoints de Services sem seletor (ex.: Service apontando para um banco fora do cluster).
    oc get endpointslices -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.labels.kubernetes\.io/service-name}{"\t"}{.endpoints[*].addresses[*]}{"\n"}{end}' |
        awk -F'\t' '{n = split($2, a, " "); for (i = 1; i <= n; i++) print a[i] "\tep\t" $1}'
    oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' |
        awk -F'\t' '{n = split($2, a, " "); for (i = 1; i <= n; i++) print a[i] "\tno\t" $1}'
    for ip in $(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.apiServerInternalIPs[*]}' 2>/dev/null); do
        printf '%s\tvip\tVIP da API\n' "$ip"; done
    for ip in $(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.ingressIPs[*]}' 2>/dev/null); do
        printf '%s\tvip\tVIP das rotas\n' "$ip"; done
} >"$TMP/ips.novos"
# O tipo "ep" só vale quando o IP não é de pod (endpoints de Services comuns são pods).
touch "$SAIDA/ips.tsv"
cat "$SAIDA/ips.tsv" "$TMP/ips.novos" |
    awk -F'\t' '{ if ($2 == "ep" && t[$1] == "pod") next; t[$1] = $2; v[$1] = $0 } END {for (i in v) print v[i]}' |
    sort >"$TMP/ips.tsv" && cp "$TMP/ips.tsv" "$SAIDA/ips.tsv"

{
    for c in $(oc get network.config/cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}'); do printf '%s\tpods\n' "$c"; done
    for c in $(oc get network.config/cluster -o jsonpath='{.spec.serviceNetwork[*]}'); do printf '%s\tservices\n' "$c"; done
    m=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.*.machineNetworks[*]}' 2>/dev/null)
    [[ -z $m ]] && m=$(oc -n kube-system get cm cluster-config-v1 -o jsonpath='{.data.install-config}' 2>/dev/null |
        awk '/machineNetwork:/ {f=1; next} f && /cidr:/ {print $NF; next} f && /^ *[a-zA-Z]+:/ {f=0}')
    for c in $m; do printf '%s\tnos\n' "$c"; done
} >"$TMP/redes.tsv"
grep -q $'\tpods$' "$TMP/redes.tsv" || aviso "clusterNetwork não encontrada: a classificação dos destinos fica incompleta."

# Funções de IPv4 compartilhadas pelos awk.
AWK_IP='
function ip2int(ip,   p) { if (split(ip, p, ".") != 4) return -1; return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
function na_rede(ip, cidr,   r, b, n, base, t) {
    n = ip2int(ip); if (n < 0 || cidr !~ /^[0-9.]+\/[0-9]+$/) return 0
    split(cidr, r, "/"); b = r[2] + 0; base = ip2int(r[1]); t = 2 ^ (32 - b)
    return int(n / t) == int(base / t)
}
function rede_de(ip,   c) { for (c in REDE) if (na_rede(ip, c)) return REDE[c]; return "" }
function carrega_ref(   l, f) {
    while ((getline l < IPS) > 0) { split(l, f, "\t"); TIPO[f[1]] = f[2]; IDENT[f[1]] = f[3] }
    while ((getline l < REDES) > 0) { split(l, f, "\t"); REDE[f[1]] = f[2] }
}
'

if [[ $ACAO == coleta ]]; then
    tipo_rede=$(oc get network.config/cluster -o jsonpath='{.status.networkType}')
    [[ $tipo_rede == OVNKubernetes ]] || aviso "networkType=$tipo_rede: o log de ACL só existe no OVNKubernetes."
    audit=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.policyAuditConfig}' 2>/dev/null)
    destino=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.policyAuditConfig.destination}' 2>/dev/null)
    limite=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.policyAuditConfig.rateLimit}' 2>/dev/null)
    echo "Audit OVN:  ${audit:-padrão (arquivo /var/log/ovn/acl-audit-log.log, 20 msg/s por nó)}"
    [[ -n $destino && $destino != null ]] &&
        aviso "policyAuditConfig.destination=$destino: o log não fica no arquivo do nó e esta coleta não o lê. Busque em $destino."
    aviso "O OVN limita o log a ${limite:-20} mensagens/s por nó; acima disso, linhas são descartadas. Um destino raro pode sumir num pico: repita a coleta em horários diferentes."

    for ns in "${NAMESPACES[@]}"; do
        oc get namespace "$ns" >/dev/null 2>&1 || { aviso_ns "$ns" "namespace não existe."; continue; }
        [[ $(anotacao_de "$ns") == *allow* ]] || aviso_ns "$ns" "log de ACL desligado (rode 'liga'); só a foto das conexões foi coletada."
        tem_egress "$ns" || aviso_ns "$ns" "sem NetworkPolicy de saída; o OVN não registra a saída deste namespace."
    done

    # --- Fonte 1: log de ACL dos nós ------------------------------------------------------
    # Formatos de nome conhecidos (o OVN corta o nome em 63 caracteres):
    #   OCP 4.14+: NP:<ns>:<policy>:Egress:<n>   e   NP:<ns>:Egress (negação padrão)
    #   anteriores: <ns>_<policy>_<n>           e   <ns>_egressDefaultDeny
    echo; echo "== Lendo o log de ACL dos nós"
    for no in $(oc get nodes -o jsonpath='{.items[*].metadata.name}'); do
        arquivos=$(oc adm node-logs "$no" --path=ovn/ 2>/dev/null | grep -oE 'acl-audit-log[^"<> ]*' | sort -u)
        [[ -z $arquivos ]] && { aviso "nó $no: nenhum acl-audit-log em /var/log/ovn."; continue; }
        for arq in $arquivos; do
            printf '  %-40s %s\n' "$no" "$arq"
            if [[ $arq == *.gz ]]; then oc adm node-logs "$no" --path="ovn/$arq" 2>/dev/null | gzip -dc
            else oc adm node-logs "$no" --path="ovn/$arq" 2>/dev/null; fi
        done
    done | grep -F 'acl_log' | grep -F -f "$TMP/namespaces" >"$TMP/acl.log"

    awk -v IPS="$TMP/ips.tsv" -v REDES="$TMP/redes.tsv" -v NSL="$TMP/namespaces" -v DESC="$TMP/indeterminado" "$AWK_IP"'
    BEGIN { carrega_ref(); while ((getline l < NSL) > 0) NS[l] = 1 }
    function campo(k,   r) { if (match($0, "[,: ]" k "=[^, ]+")) { r = substr($0, RSTART + 1, RLENGTH - 1); sub(/^[^=]+=/, "", r); return r } return "" }
    function ns_do_nome(n,   r, x, p) {
        r = (n ~ /^NP:/) ? substr(n, 4) : n
        for (x in NS) {
            p = (n ~ /^NP:/) ? x ":" : x "_"
            if (index(r, p) == 1) return x
            if (length(n) >= 60 && index(p, r) == 1) return x   # nome cortado pelo OVN
        }
        return ""
    }
    {
        if (!match($0, /name="[^"]*"/)) next
        nome = substr($0, RSTART + 6, RLENGTH - 7)
        ns = ns_do_nome(nome); if (ns == "") next
        verd = campo("verdict"); verd = (verd == "allow") ? "allow" : "drop"
        proto = $0; sub(/.*direction=[^:]*: */, "", proto); sub(/,.*/, "", proto)
        src = campo("nw_src"); if (src == "") src = campo("ipv6_src")
        dst = campo("nw_dst"); if (dst == "") dst = campo("ipv6_dst")
        dport = campo("tp_dst"); if (dport == "") dport = (proto ~ /icmp/) ? "tipo" campo("icmp_type") : "-"
        if (nome ~ /:Ingress(:|$)/ || nome ~ /ingressDefaultDeny/) next
        if (nome ~ /:Egress(:|$)/ || nome ~ /egressDefaultDeny/) dir = "e"
        else if (TIPO[src] == "pod" && index(IDENT[src], ns "/") == 1) dir = "e"
        else if (TIPO[dst] == "pod" && index(IDENT[dst], ns "/") == 1) next
        else if (rede_de(dst) != "pods") dir = "e"      # entrada sempre tem um pod como destino
        else { print > DESC; next }
        print substr($0, 1, 19) "\t" ns "\t" verd "\t" proto "\t" src "\t" dst "\t" dport
    }' "$TMP/acl.log" >"$TMP/eventos.novos"
    sort -u "$SAIDA/eventos.tsv" "$TMP/eventos.novos" -o "$SAIDA/eventos.tsv" 2>/dev/null ||
        sort -u "$TMP/eventos.novos" -o "$SAIDA/eventos.tsv"
    if [[ -s $TMP/indeterminado ]]; then
        cat "$TMP/indeterminado" >>"$SAIDA/acl-indeterminado.log"
        aviso "$(wc -l <"$TMP/indeterminado") linhas do log sem direção identificada (pod de origem já removido); veja $SAIDA/acl-indeterminado.log."
    fi
    echo "  $(cut -f3,4,6,7 "$TMP/eventos.novos" | sort -u | wc -l) combinações de situação, protocolo, destino e porta nesta leitura."

    # --- Fonte 2: foto das conexões abertas -----------------------------------------------
    if [[ $SNAPSHOT == 1 ]]; then
        echo; echo "== Lendo as conexões abertas dos pods"
        for ns in "${NAMESPACES[@]}"; do
            while read -r pod cont hostnet; do
                [[ -z $pod || $hostnet == true ]] && continue
                saida=$(oc -n "$ns" exec "$pod" -c "$cont" -- sh -c \
                    'for f in tcp tcp6 udp udp6; do echo "# $f"; cat /proc/net/$f 2>/dev/null; done' </dev/null 2>/dev/null)
                if [[ -z $saida ]]; then   # imagem sem sh
                    saida=$(for f in tcp tcp6 udp udp6; do echo "# $f"
                        oc -n "$ns" exec "$pod" -c "$cont" -- cat /proc/net/$f </dev/null 2>/dev/null; done)
                fi
                if ! grep -q ':' <<<"$saida"; then aviso_ns "$ns" "pod $pod: oc exec falhou (sem cat na imagem?); conexões abertas não lidas."; continue; fi
                awk -v TS="$AGORA" -v NS="$ns" -v POD="$pod" '
                function hx(h,   i, v) { v = 0; h = toupper(h); for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789ABCDEF", substr(h, i, 1)) - 1; return v }
                function v4(w) { return hx(substr(w, 7, 2)) "." hx(substr(w, 5, 2)) "." hx(substr(w, 3, 2)) "." hx(substr(w, 1, 2)) }
                function ip(h,   i, w, s) {
                    if (length(h) == 8) return v4(h)
                    if (substr(h, 1, 16) == "0000000000000000" && toupper(substr(h, 17, 8)) == "FFFF0000") return v4(substr(h, 25, 8))
                    s = ""
                    for (i = 0; i < 4; i++) { w = substr(h, i * 8 + 1, 8)
                        s = s (i ? ":" : "") tolower(substr(w, 7, 2) substr(w, 5, 2) ":" substr(w, 3, 2) substr(w, 1, 2)) }
                    return s
                }
                /^# / { arq = $2; next }
                $1 ~ /^[0-9]+:$/ {
                    split($2, l, ":"); split($3, r, ":"); st = $4; proto = (arq ~ /tcp/) ? "tcp" : "udp"
                    if ((proto == "tcp" && st == "0A") || (proto == "udp" && st == "07")) { OUVE[proto, hx(l[2])] = 1; next }
                    if (!((proto == "tcp" && (st == "01" || st == "02")) || (proto == "udp" && st == "01"))) next
                    n++; P[n] = proto; LP[n] = hx(l[2]); D[n] = ip(r[1]); DP[n] = hx(r[2])
                    E[n] = (proto == "udp") ? "UDP" : (st == "02" ? "SYN_SENT" : "ESTAB")
                }
                END { for (i = 1; i <= n; i++) {
                    if (OUVE[P[i], LP[i]] || D[i] ~ /^(127\.|0\.0\.0\.0$|0000:0000:0000:0000:0000:0000:0000:0001$)/) continue
                    print TS "\t" NS "\t" POD "\t" P[i] "\t" D[i] "\t" DP[i] "\t" E[i] } }' <<<"$saida"
            done < <(oc -n "$ns" get pods --field-selector=status.phase=Running \
                -o jsonpath='{range .items[*]}{.metadata.name} {.spec.containers[0].name} {.spec.hostNetwork}{"\n"}{end}' 2>/dev/null)
        done >"$TMP/fotos.novas"
        sort -u "$SAIDA/fotos.tsv" "$TMP/fotos.novas" -o "$SAIDA/fotos.tsv" 2>/dev/null ||
            sort -u "$TMP/fotos.novas" -o "$SAIDA/fotos.tsv"
        echo "  $(wc -l <"$TMP/fotos.novas") conexões abertas lidas."
    fi
fi

[[ -s $SAIDA/eventos.tsv || -s $SAIDA/fotos.tsv ]] || { echo "Nada coletado ainda em $SAIDA." >&2; exit 1; }
touch "$SAIDA/eventos.tsv" "$SAIDA/fotos.tsv"

# ---------------------------------------------------------------------------
# Consolidação: ns proto destino porta -> situação (marcas 0/1) e classe
# Colunas de destinos.tsv: ns proto destino porta liberada negada aberta syn_sent
#                          primeira última classe identificação
# ---------------------------------------------------------------------------
awk -F'\t' -v IPS="$TMP/ips.tsv" -v REDES="$TMP/redes.tsv" -v NSL="$TMP/namespaces" "$AWK_IP"'
BEGIN { OFS = "\t"; carrega_ref(); while ((getline l < NSL) > 0) NS[l] = 1 }
function visto(k, ts) { if (!(k in PRI) || ts < PRI[k]) PRI[k] = ts; if (ts > ULT[k]) ULT[k] = ts }
FILENAME == ARGV[1] && ($2 in NS) { k = $2 SUBSEP $4 SUBSEP $6 SUBSEP $7; if ($3 == "allow") OK[k] = 1; else NEG[k] = 1; visto(k, $1) }
FILENAME == ARGV[2] && ($2 in NS) { k = $2 SUBSEP $4 SUBSEP $5 SUBSEP $6; if ($7 == "SYN_SENT") SYN[k] = 1; else ATV[k] = 1; visto(k, $1) }
END {
    for (k in PRI) {
        split(k, c, SUBSEP); ns = c[1]; dst = c[3]; t = TIPO[dst]; id = IDENT[dst]
        if (t == "pod" && index(id, ns "/") == 1)       classe = "mesmo-ns"
        else if (t == "pod" && id ~ /^openshift-dns\//) classe = "dns"
        else if (t == "pod")                            classe = "cluster"
        else if (t == "svc")                            classe = "service"
        else if (t == "no" || t == "vip")               classe = "no"
        else { r = rede_de(dst)
            if (r == "pods") { classe = "cluster"; id = "pod já removido" }
            else if (r == "services") { classe = "service"; id = "Service removido" }
            else if (r == "nos") { classe = "no"; id = "rede dos nós" }
            else { classe = "externo"; if (t == "ep") id = "endpoint do Service " id } }
        print ns, c[2], dst, c[4], OK[k] + 0, NEG[k] + 0, ATV[k] + 0, SYN[k] + 0, PRI[k], ULT[k], classe, id
    }
}' "$SAIDA/eventos.tsv" "$SAIDA/fotos.tsv" | sort -t$'\t' -k1,1 -k11,11 -k3,3V -k4,4n >"$TMP/agregado.tsv"

# DNS reverso dos destinos externos sem identificação.
if [[ $RDNS == 1 ]] && command -v getent >/dev/null; then
    for ip in $(awk -F'\t' '$11 == "externo" && $12 == "" {print $3}' "$TMP/agregado.tsv" | sort -u); do
        nome=$(timeout 3 getent hosts "$ip" 2>/dev/null | awk '{print $2; exit}')
        [[ -n $nome ]] && printf '%s\t%s\n' "$ip" "$nome"
    done >"$TMP/rdns.tsv"
fi
touch "$TMP/rdns.tsv"
awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] {n[$1] = $2; next} $11 == "externo" && $12 == "" && ($3 in n) {$12 = n[$3] " (DNS reverso)"} 1' \
    "$TMP/rdns.tsv" "$TMP/agregado.tsv" >"$TMP/destinos.tsv"

# ---------------------------------------------------------------------------
# Relatórios: um por namespace, em $SAIDA/<namespace>/ (as policies são individuais)
# ---------------------------------------------------------------------------
CARIMBO=$(date +%Y%m%d-%H%M%S)
GERADO=$(date '+%Y-%m-%d %H:%M:%S')

relatorio_ns() {
    local ns=$1 dir="$SAIDA/$1" periodo a
    awk -F'\t' -v n="$ns" '$1 == n' "$TMP/destinos.tsv" >"$dir/destinos.tsv"
    periodo=$(awk -F'\t' -v n="$ns" '$2 == n {print $1}' "$SAIDA/eventos.tsv" "$SAIDA/fotos.tsv" |
        sort | sed -n '1p;$p' | paste -sd' ' | sed 's/ / até /')
    cat <<EOF
======================================================================
Namespace: $ns
Cluster:   $SERVIDOR
Gerado:    $GERADO
Período:   ${periodo:-nada coletado} (UTC)
Dados:     $dir/
======================================================================
Situação: liberada = permitida pela policy (log), negada = bloqueada pela policy (log),
          aberta = conexão estabelecida na foto, SYN_SENT = conexão presa na foto (bloqueio).
EOF
    awk -F'\t' '
    function cab(t) { printf "\n  -- %s\n  %-6s %-39s %-6s %-24s  %-19s  %s\n", t, "PROTO", "DESTINO", "PORTA", "SITUAÇÃO", "ÚLTIMA VEZ", "IDENTIFICAÇÃO" }
    function sit(   s) { s = ""; if ($5) s = s ",liberada"; if ($6) s = s ",negada"; if ($7) s = s ",aberta"; if ($8) s = s ",SYN_SENT"; return substr(s, 2) }
    BEGIN { T["externo"] = "Fora do cluster (candidatos à nova regra 4)"; T["cluster"] = "Pods de outros namespaces (regra 3)"
            T["service"] = "IP de Service visto na foto (a policy avalia o endpoint, que aparece no log)"
            T["no"] = "Nós, VIPs e rede dos nós (bloqueados pela regra 4; liberados só 80/443 nas rotas)" }
    $11 == "mesmo-ns" || $11 == "dns" { OCULTO[$11]++; next }
    {
        if ($11 != cl) { cl = $11; cab(T[cl]) }
        printf "  %-6s %-39s %-6s %-24s  %-19s  %s\n", $2, $3, $4, sit(), $10, $12
        n++; if ($6 || $8) alerta = 1
    }
    END {
        if (!n) print "\n  (nenhuma conexão de saída observada fora do próprio namespace e do DNS)"
        printf "\n  (omitidos: %d destinos no próprio namespace, %d no DNS do cluster)\n", OCULTO["mesmo-ns"], OCULTO["dns"]
        if (alerta) print "  ATENÇÃO: há conexões negadas ou presas em SYN_SENT: algo já está sendo bloqueado. Confira com a aplicação."
    }' "$dir/destinos.tsv"

    echo
    echo "== Proposta de regra 4 para $ns (só destinos externos com conexão concluída)"
    echo "   Substitui o 0.0.0.0/0 com except: tudo que não estiver listado passa a ser negado."
    echo "   Revise com os responsáveis pela aplicação antes de aplicar. Troque /32 por redes quando fizer sentido."
    echo
    awk -F'\t' '
    $11 == "externo" && ($5 || $7) && $2 ~ /^(tcp|udp)$/ && $3 ~ /^[0-9.]+$/ {
        p = toupper($2) ":" $4; if (!(($3, p) in V)) { V[$3, p] = 1; PORTAS[$3] = PORTAS[$3] " " p }
        if ($12 != "") ID[$3] = $12
    }
    function ordena(s,   a, n, i, j, t, r) { n = split(s, a, " ")
        for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t }
        r = ""; for (i = 1; i <= n; i++) r = r (i > 1 ? " " : "") a[i]; return r }
    END {
        for (ip in PORTAS) { k = ordena(PORTAS[ip]); G[k] = G[k] (G[k] ? " " : "") ip }
        for (k in G) {
            print "    - to:"
            n = split(G[k], ips, " ")
            for (i = 1; i <= n; i++) printf "        - ipBlock:\n            cidr: %s/32%s\n", ips[i], (ID[ips[i]] != "" ? "    # " ID[ips[i]] : "")
            print "      ports:"
            m = split(k, ps, " ")
            for (i = 1; i <= m; i++) { split(ps[i], pp, ":"); printf "        - protocol: %s\n          port: %s\n", pp[1], pp[2] }
            c++
        }
        if (!c) print "    (nenhum destino externo observado)"
    }' "$dir/destinos.tsv"

    echo
    if [[ ${#AVISOS[@]} -gt 0 || -n ${AVISOS_NS[$ns]} ]]; then
        echo "== Avisos"
        while IFS= read -r a; do [[ -n $a ]] && echo "  - $a"; done <<<"${AVISOS_NS[$ns]}"
        for a in "${AVISOS[@]}"; do echo "  - $a"; done
    else
        echo "== Avisos: nenhum"
    fi
    cat <<'EOF'

Limitações:
  - Só aparece o que foi usado durante a observação. Rotinas raras (mensais, contingência,
    DR) ficam de fora se não rodaram no período.
  - Destinos por nome (APIs na internet, CDNs) podem mudar de IP; esses não cabem em /32.
  - ICMP e IPv6 aparecem na tabela, mas não entram na proposta.
EOF
}

echo
echo "== Relatórios por namespace"
for ns in "${NAMESPACES[@]}"; do
    arq="$SAIDA/$ns/relatorio-$CARIMBO.txt"
    mkdir -p "$SAIDA/$ns" &&
    relatorio_ns "$ns" >"$arq.tmp" && mv "$arq.tmp" "$arq" || { echo "  $ns: falha ao gravar $arq" >&2; continue; }
    if [[ ${#NAMESPACES[@]} -eq 1 ]]; then
        echo; cat "$arq"; echo
    fi
    resumo=$(awk -F'\t' '
        $11 == "externo" && ($5 || $7) { e[$2 $3 $4] = 1 }
        $11 != "mesmo-ns" && $11 != "dns" && ($6 || $8) { b = 1 }
        END { n = 0; for (k in e) n++; printf "%d destinos externos%s", n, (b ? ", ATENÇÃO: há bloqueios" : "") }' "$SAIDA/$ns/destinos.tsv")
    n_avisos=$(grep -c . <<<"${AVISOS_NS[$ns]}")
    [[ $n_avisos -gt 0 ]] && resumo+=", $n_avisos aviso(s) do namespace: $(head -1 <<<"${AVISOS_NS[$ns]}")"
    printf '  %-40s %s\n      %s\n' "$ns" "$resumo" "$arq"
done
