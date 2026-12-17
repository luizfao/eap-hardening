#!/bin/bash

ACAO="${1:-}"
LOTE="${2:-}"
YAML="yaml/${3:-}"
CONFIRMA=false

for arg in "$@"; do
    [[ "$arg" == "--confirma" ]] && CONFIRMA=true
done

if [[ "$ACAO" != "ativa" && "$ACAO" != "desativa" ]]; then
    echo "Uso:"
    echo "  $0 ativa <lote> <yaml> --confirma"
    echo "  $0 desativa <lote> --confirma"
    exit 1
fi

if [[ ! -f "$LOTE" ]]; then
    echo "Arquivo de lote não encontrado: $LOTE"
    exit 1
fi

if [[ "$ACAO" == "ativa" && ! -f "$YAML" ]]; then
    echo "Arquivo YAML não encontrado: $YAML"
    exit 1
fi

if [[ "$ACAO" == "desativa" && -z "${NETWORK_POLICY_NAME:-}" ]]; then
    echo "Variável NETWORK_POLICY_NAME não definida."
    exit 1
fi

echo "Cluster: $(oc whoami --show-server)"
echo "Acao: $ACAO"
echo "Lote: $LOTE"
echo "Namespaces: $(wc -l < "$LOTE")"

if [[ "$CONFIRMA" == false ]]; then
    echo "ATENCAO: Simulacao. Nenhuma alteracao sera realizada."
fi

while read -r ns; do

    [[ -z "$ns" ]] && continue

    case "$ACAO" in
        ativa)
            CMD=(oc apply -f "$YAML" -n "$ns")
            ;;
        desativa)
            CMD=(oc delete networkpolicy "$NETWORK_POLICY_NAME"
                 -n "$ns" --ignore-not-found)
            ;;
    esac

    echo "${CMD[@]}"

    if [[ "$CONFIRMA" == true ]]; then
        "${CMD[@]}"
    fi

done < "$LOTE"