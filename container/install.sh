#!/usr/bin/env bash
set -euo pipefail

# Prepara o EAP já instalado na imagem oficial e confirma a versão do Java.
java -version 2>&1 | tee /tmp/java-version.txt
grep -Eq 'version "1\.8\.' /tmp/java-version.txt || {
    echo 'Esta imagem exige Java 8 (1.8). Confira EAP_IMAGE.' >&2; exit 1;
}
if [[ -n ${JAVA_HOME:-} ]]; then
    [[ -x "$JAVA_HOME/bin/javac" ]] || { echo 'A inicialização exige JDK completo; javac não está disponível em JAVA_HOME.' >&2; exit 1; }
else
    command -v javac >/dev/null || { echo 'A inicialização exige JDK completo com javac.' >&2; exit 1; }
fi

[[ ${EAP_VERSION} =~ ^7\.4\.[0-9]+$ ]] || { echo 'EAP_VERSION must be 7.4.N' >&2; exit 1; }
[[ -f "$JBOSS_HOME/jboss-modules.jar" && -x "$JBOSS_HOME/bin/standalone.sh" && -d "$JBOSS_HOME/standalone/configuration" ]] || {
    echo 'A base precisa fornecer a instalação completa do EAP em /opt/eap.' >&2; exit 1;
}

"$JBOSS_HOME/bin/standalone.sh" --version 2>&1 | tee /tmp/eap-version.txt
grep -Fq 'JBoss EAP' /tmp/eap-version.txt
grep -Eq "(^|[[:space:]])${EAP_VERSION//./\\.}([[:space:]]|\\.|$)" /tmp/eap-version.txt || {
    echo "A versão efetiva do EAP não corresponde a ${EAP_VERSION}. Confira EAP_IMAGE." >&2; exit 1;
}
# O XML final pode chegar depois do build. O entrypoint aplica o perfil light offline.
# Não inicia servidor embedded, não limpa usuários e não altera o XML da aplicação aqui.
for directory in data log tmp; do
    mkdir -p "$JBOSS_HOME/standalone/$directory"
done
mkdir -p "$JBOSS_HOME/standalone/deployments"
