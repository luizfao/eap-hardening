#!/usr/bin/env bash
set -euo pipefail

# Testa a preparação real do XML com JDK, mas usa um lançador simulado em vez do EAP.
project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'chmod -R u+w "$work"; rm -rf -- "$work"' EXIT
export JBOSS_HOME="$work/eap"
mkdir -p "$JBOSS_HOME/bin" "$JBOSS_HOME/standalone/configuration" "$JBOSS_HOME/standalone/tmp"
fixture="$project/tests/fixtures/standalone-pipeline.xml"
cp "$fixture" "$JBOSS_HOME/standalone/configuration/standalone-full.xml"
cp "$fixture" "$JBOSS_HOME/standalone/configuration/alternate.xml"
printf 'usuario=valor-de-teste\n' > "$JBOSS_HOME/standalone/configuration/application-users.properties"
printf 'logger.level=INFO\n' > "$JBOSS_HOME/standalone/configuration/logging.properties"
export LAUNCH_RESULT="$work/launch"
export JBOSS_NODE_NAME=entrypoint-test-node
export EAP_JGROUPS_DNS_QUERY=eaphard-ping.eap-hardening.svc.cluster.local

cat > "$JBOSS_HOME/bin/standalone.sh" <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail
[[ ${LAUNCH_JBOSS_IN_BACKGROUND:-} == true ]]
[[ -f "$JBOSS_CONFIG_DIR/standalone-hardened.xml" ]]
[[ -f "$JBOSS_CONFIG_DIR/application-users.properties" ]]
[[ -f "$JBOSS_CONFIG_DIR/logging.properties" ]]
grep -q 'auto-deploy-zipped="false"' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
grep -q 'urn:wildfly:health:' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
grep -q 'http-interface' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
grep -q 'management-http' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
if grep -q 'handler="welcome-content"' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"; then exit 1; fi
grep -q 'application-filter' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
grep -q 'type="dns.DNS_PING"' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
grep -q '>eaphard-ping.eap-hardening.svc.cluster.local</property>' "$JBOSS_CONFIG_DIR/standalone-hardened.xml"
printf '%s\n' "$JBOSS_CONFIG_DIR" > "$LAUNCH_RESULT.dir"
printf '%s\n' "$@" > "$LAUNCH_RESULT.args"
cp "$JBOSS_CONFIG_DIR/standalone-hardened.xml" "$LAUNCH_RESULT.xml"
printf 'iniciado\n' > "$LAUNCH_RESULT.started"
LAUNCHER
chmod 0755 "$JBOSS_HOME/bin/standalone.sh"

assert_launch() {
    [[ -f "$LAUNCH_RESULT.started" ]]
    [[ $(cat "$JBOSS_HOME/standalone/tmp/hardening-config.path") == "$(cat "$LAUNCH_RESULT.dir")/standalone-hardened.xml" ]]
    grep -Fxq -- '--server-config=standalone-hardened.xml' "$LAUNCH_RESULT.args"
    grep -Fxq -- '-Djboss.node.name=entrypoint-test-node' "$LAUNCH_RESULT.args"
    [[ $(sha256sum "$JBOSS_HOME/standalone/configuration/standalone-full.xml") == "$original" ]]
}

original=$(sha256sum "$JBOSS_HOME/standalone/configuration/standalone-full.xml")
bash "$project/container/entrypoint.sh" '-Dapp.example=valor com espaço'
assert_launch
grep -Fxq -- '-Dapp.example=valor com espaço' "$LAUNCH_RESULT.args"
echo 'PASSOU: hardening depois da cópia final, antes do lançador, preservando argumentos e XML original.'

# O Dockerfile usa "--" como CMD neutro porque o builder do OpenShift converte
# uma lista vazia em /bin/sh -c null. O marcador não pode chegar ao EAP.
bash "$project/container/entrypoint.sh" --
assert_launch
if grep -Fxq -- '--' "$LAUNCH_RESULT.args"; then exit 1; fi
echo 'PASSOU: marcador neutro do CMD foi consumido antes do lançador.'

# Simula o standalone entregue pela esteira depois de uma configuração anterior.
printf '<arquivo-anterior/>' > "$JBOSS_HOME/standalone/configuration/standalone-full.xml"
cp "$fixture" "$JBOSS_HOME/standalone/configuration/standalone-full.xml"
bash "$project/container/entrypoint.sh" -c alternate.xml
assert_launch
if grep -Fxq -- alternate.xml "$LAUNCH_RESULT.args"; then exit 1; fi
echo 'PASSOU: seleção -c é endurecida e não sobrepõe a cópia final nos argumentos.'

# Um ConfigMap real fornece arquivos por links simbólicos e com acesso somente leitura.
mkdir -p "$work/configmap/data"
cp "$fixture" "$work/configmap/data/standalone.xml"
cp "$JBOSS_HOME/standalone/configuration/application-users.properties" "$work/configmap/data/"
cp "$JBOSS_HOME/standalone/configuration/logging.properties" "$work/configmap/data/"
ln -s data "$work/configmap/..data"
for file in standalone.xml application-users.properties logging.properties; do
    ln -s "..data/$file" "$work/configmap/$file"
done
chmod -R a-w "$work/configmap/data"
map_original=$(sha256sum "$work/configmap/data/standalone.xml")
EAP_CONFIG_SOURCE="$work/configmap/standalone.xml" bash "$project/container/entrypoint.sh"
assert_launch
[[ $(sha256sum "$work/configmap/data/standalone.xml") == "$map_original" ]]
echo 'PASSOU: XML externo somente leitura e com link é copiado antes do hardening.'

EAP_CONFIG_SOURCE="$fixture" bash "$project/container/entrypoint.sh"
assert_launch
echo 'PASSOU: XML externo no volume readonly de fixtures é copiado e aplicado na área gravável.'

JBOSS_CONFIG_DIR="$work/configmap" EAP_SERVER_CONFIG=standalone.xml bash "$project/container/entrypoint.sh"
assert_launch
effective_dir=$(cat "$LAUNCH_RESULT.dir")
[[ ! -L "$effective_dir/application-users.properties" ]]
echo 'PASSOU: diretório inteiro de ConfigMap e arquivos relativos são copiados sem links pendentes.'

# Em caso de falha no XML ou na seleção, o servidor não deve ser iniciado.
rm -f -- "$LAUNCH_RESULT.started"
printf '<server' > "$work/invalid.xml"
if EAP_CONFIG_SOURCE="$work/invalid.xml" bash "$project/container/entrypoint.sh"; then exit 1; fi
[[ ! -e "$LAUNCH_RESULT.started" ]]
if EAP_CONFIG_SOURCE="$work/absent.xml" bash "$project/container/entrypoint.sh"; then exit 1; fi
[[ ! -e "$LAUNCH_RESULT.started" ]]
if EAP_CONFIG_SOURCE="$fixture" bash "$project/container/entrypoint.sh" -c alternate.xml; then exit 1; fi
[[ ! -e "$LAUNCH_RESULT.started" ]]
if bash "$project/container/entrypoint.sh" -Djboss.server.config.dir=/config; then exit 1; fi
[[ ! -e "$LAUNCH_RESULT.started" ]]
echo 'PASSOU: configuração inválida, ausente ou conflitante impede o início do servidor.'
echo 'Esta validação usa um lançador simulado; o boot do EAP e os WAR/EAR reais precisam de teste de integração.'
