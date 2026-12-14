#!/usr/bin/env bash
set -euo pipefail
# Verifica o HTTP da aplicação sem depender das interfaces administrativas.
# Esta imagem contém uma aplicação ROOT; 4xx indica que ela ainda não está disponível.
# Sinaliza também erros de deploy conhecidos antes de consultar o HTTP.
base_dir=${JBOSS_BASE_DIR:-${JBOSS_HOME:-/opt/eap}/standalone}
for marker in "$base_dir"/deployments/*.failed; do
    if [[ -f "$marker" ]]; then
        echo "Deployment failed: ${marker##*/}; inspect the EAP logs." >&2
        exit 1
    fi
done

# Permite ajustar a porta e o caminho HTTP da sonda sem alterar a configuração da aplicação.
port=${EAP_HEALTHCHECK_PORT:-8080}
path=${EAP_HEALTHCHECK_PATH:-/index.html}
if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$port > 65535 )); then
    echo 'Invalid EAP_HEALTHCHECK_PORT.' >&2; exit 1
fi
if [[ $path != /* || $path =~ [[:space:]] ]]; then
    echo 'EAP_HEALTHCHECK_PATH must start with / and contain no whitespace.' >&2; exit 1
fi
# A sonda exige que um recurso da aplicação responda com sucesso ou redirecionamento.
exec 3<>/dev/tcp/127.0.0.1/"$port"
printf 'GET %s HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n' "$path" >&3
IFS= read -r status <&3
exec 3<&-
exec 3>&-
case "$status" in
    HTTP/1.[01]\ [23][0-9][0-9]\ *) exit 0 ;;
    *) exit 1 ;;
esac
