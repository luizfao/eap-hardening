#!/usr/bin/env bash
set -euo pipefail
# Permite acesso pelo grupo aos novos arquivos, sem acesso para os demais usuários.
# Isso mantém a escrita compatível com o UID atribuído pelo OpenShift.
umask 0007

# A esteira deve concluir a entrega dos arquivos antes de executar este entrypoint.
: "${JBOSS_HOME:=/opt/eap}"
base_dir=${JBOSS_BASE_DIR:-$JBOSS_HOME/standalone}
source_dir=${JBOSS_CONFIG_DIR:-$base_dir/configuration}
server_config=${EAP_SERVER_CONFIG:-standalone-full.xml}
# O standalone-openshift.xml usa esta propriedade no subsistema de transacoes.
# O launcher S2I oficial a define; como esta imagem possui entrypoint proprio,
# usamos o nome do pod/container quando a esteira nao fornecer um valor estavel.
node_name=${JBOSS_NODE_NAME:-${HOSTNAME:-}}
[[ -n $node_name ]] || {
    echo 'Defina JBOSS_NODE_NAME (ou HOSTNAME) para identificar o no do EAP.' >&2
    exit 1
}
selected_by_argument=false
server_args=()
while (( $# > 0 )); do
    case "$1" in
        -c|--server-config)
            (( $# >= 2 )) || { echo 'Informe o arquivo depois de --server-config/-c.' >&2; exit 1; }
            server_config=$2; selected_by_argument=true; shift 2 ;;
        --server-config=*|-c=*)
            server_config=${1#*=}; selected_by_argument=true; shift ;;
        --read-only-server-config*|-Djboss.server.config.dir=*|-Djboss.server.config.file=*|-Djboss.server.base.dir=*)
            echo 'Use EAP_CONFIG_SOURCE, JBOSS_CONFIG_DIR ou JBOSS_BASE_DIR para selecionar a configuração.' >&2
            exit 1 ;;
        # Marcador neutro usado pelo CMD da imagem. Argumentos posteriores, se houver,
        # continuam sendo repassados ao standalone.sh.
        --)
            shift
            server_args+=("$@")
            break ;;
        *) server_args+=("$1"); shift ;;
    esac
done
if [[ -n ${EAP_CONFIG_SOURCE:-} && $selected_by_argument == true ]]; then
    echo 'Use EAP_CONFIG_SOURCE ou --server-config/-c, sem combinar as duas seleções.' >&2
    exit 1
fi
if [[ -n ${EAP_CONFIG_SOURCE:-} ]]; then
    source_xml=$EAP_CONFIG_SOURCE
elif [[ $server_config == /* ]]; then
    source_xml=$server_config
else
    source_xml="$source_dir/$server_config"
fi
[[ -r "$source_xml" && -f "$source_xml" ]] || {
    echo "XML final ausente ou sem leitura: $source_xml" >&2; exit 1;
}
[[ -d "$source_dir" && -r "$source_dir" ]] || {
    echo "Diretório de configuração ausente ou sem leitura: $source_dir" >&2; exit 1;
}

# Copia também properties, keystores e demais recursos relativos ao diretório de configuração.
# Desreferencia links de ConfigMap e não tenta editar o volume somente leitura.
mkdir -p "$base_dir/tmp"
runtime_dir=$(mktemp -d "$base_dir/tmp/hardening-config.XXXXXXXX")
cp -RL -- "$source_dir/." "$runtime_dir/"
chmod -R u+rwX "$runtime_dir"
cp -L -- "$source_xml" "$runtime_dir/standalone-hardened.xml"
chgrp -R 0 "$runtime_dir"
chmod -R u+rwX,g+rwX,o-rwx "$runtime_dir"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
echo "Aplicando hardening light à cópia do XML final: $source_xml"
bash "$script_dir/apply-hardening-xml-light.sh" "$runtime_dir/standalone-hardened.xml"

# O ponteiro permite consultar a configuração efetiva por docker/oc exec.
pointer=$(mktemp "$base_dir/tmp/.hardening-path.XXXXXXXX")
printf '%s\n' "$runtime_dir/standalone-hardened.xml" > "$pointer"
chmod 0660 "$pointer"
mv -f -- "$pointer" "$base_dir/tmp/hardening-config.path"
export JBOSS_HOME
export JBOSS_CONFIG_DIR="$runtime_dir"
# Ativa o tratamento de sinais do standalone.sh para repassar SIGTERM à JVM e aguardar o fechamento.
export LAUNCH_JBOSS_IN_BACKGROUND=true
echo "XML efetivo do EAP: $runtime_dir/standalone-hardened.xml"
exec "$JBOSS_HOME/bin/standalone.sh" \
    "-Djboss.server.config.dir=$runtime_dir" \
    "-Djboss.node.name=$node_name" \
    --server-config=standalone-hardened.xml -b=0.0.0.0 "${server_args[@]}"
