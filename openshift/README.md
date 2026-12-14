# Deploy no OpenShift 4.20

Estes manifestos criam o projeto `eap-hardening`, um build binário deste diretório,
uma `ImageStream`, o `Deployment`, o `Service` e uma `Route` com TLS edge. Nenhuma
credencial é armazenada no repositório.

O pod usa UID arbitrário definido pela SCC do OpenShift, remove todas as capabilities,
desabilita privilege escalation e usa `RuntimeDefault` como perfil seccomp. Não fixe
`runAsUser: 185`: a imagem foi preparada para o UID atribuído ao projeto.

A `NetworkPolicy` aceita somente a porta 8080 a partir do router do OpenShift ou de
pods do mesmo namespace. Isso impede acesso direto às portas administrativas do EAP
pelo IP do pod. Se consumidores de outros namespaces precisarem acessar o `Service`,
adicione explicitamente os respectivos `namespaceSelector` e `podSelector`.

## 1. Login e conferência do contexto

Os comandos abaixo alteram o cluster somente a partir da etapa `oc apply`.

```bash
oc whoami --show-server
oc version
```

Confirme que o servidor exibido é exatamente `https://api.ocp.luiz.lf:6443` antes
de continuar.

## 2. Validar e aplicar os manifestos

Renderização local, sem acessar nem alterar o cluster:

```bash
oc kustomize openshift/
```

Depois do login no cluster correto, o comando abaixo consulta a descoberta de APIs,
mas não persiste recursos:

```bash
oc apply --dry-run=client --validate=false -k openshift/
```

Aplicação efetiva:

```bash
oc apply -k openshift/
```

## 3. Acesso à imagem base Red Hat

O build usa a imagem EAP 7.4 ELS do `registry.redhat.io`. A assinatura associada às
credenciais precisa ter acesso ELS. Se o pull secret global do cluster já possuir
esse acesso, não é preciso criar outro secret.

Se o build reportar falha de autenticação, crie um pull secret no projeto e associe-o
à service account `builder`. Execute os comandos interativamente; não grave senha ou
token em YAML, `.env` ou histórico compartilhado:

```bash
oc -n eap-hardening create secret docker-registry redhat-registry \
  --docker-server=registry.redhat.io \
  --docker-username='<usuario-red-hat>' \
  --docker-password='<senha-ou-token>'
oc -n eap-hardening secrets link builder redhat-registry --for=pull
```

## 4. Enviar o projeto e construir a imagem

A aplicação `eap7-getting-started` já está em `applications/`. O primeiro estágio do
`Dockerfile` usa a imagem UBI OpenJDK 8 com Maven, executa o perfil `openshift` e gera
`ROOT.war`. O WAR é copiado para a imagem final e publicado na raiz da Route. Maven,
cache e fontes não são levados para a imagem final.

O `.dockerignore` envia somente o Dockerfile, scripts, aplicação e conteúdo de
`deployments/`; arquivos locais sensíveis e artefatos `target/` ficam de fora.

```bash
oc -n eap-hardening start-build eaphard --from-dir=. --follow --wait
oc -n eap-hardening get builds
oc -n eap-hardening get istag eaphard:7.4.26
```

O `BuildConfig` usa a tag ELS `latest`, mas o `Dockerfile` valida que a versão efetiva
é `7.4.26` e falha se houver divergência. Para máxima reprodutibilidade, substitua o
valor de `EAP_IMAGE` em `build.yaml` por um digest `@sha256:` aprovado pela sua equipe.

## 5. Acompanhar o deploy

Quando a `ImageStreamTag` for atualizada, a anotação de trigger do `Deployment` inicia
o rollout automaticamente.

```bash
oc -n eap-hardening rollout status deployment/eaphard --timeout=10m
oc -n eap-hardening get pods,service,route
oc -n eap-hardening logs deployment/eaphard --all-containers=true --tail=200
oc -n eap-hardening get route eaphard -o jsonpath='https://{.spec.host}{"\n"}'
```

Com a aplicação incluída, o caminho `/` deve responder `200`. A sonda também verifica
marcadores `.failed` do deployment scanner. Para uma aplicação real, prefira trocar
`EAP_HEALTHCHECK_PATH` por um endpoint funcional próprio.

Verificação da aplicação:

```bash
APP_URL=$(oc -n eap-hardening get route eaphard -o jsonpath='https://{.spec.host}')
curl --fail --show-error --location "$APP_URL/"
curl --fail --show-error "$APP_URL/services/javadetails"
curl --fail --show-error "$APP_URL/services/openshiftconfig"
```

O endpoint demonstrativo `/services/serverconfig` expõe propriedades da JVM. Não o
utilize como padrão para aplicações reais ou ambientes com dados sensíveis.

### Diagnóstico de `configuration/null`

O `Dockerfile` usa `CMD ["--"]`, consumido pelo entrypoint. Não troque por `CMD []`:
o builder Docker do OpenShift 4.20 serializa a lista vazia como `/bin/sh -c null`.
Como `-c` também seleciona o XML do EAP, isso faria o processo procurar
`configuration/null`, mesmo com `EAP_SERVER_CONFIG=standalone-full.xml` no pod.

## Configuração e persistência

Por padrão, o EAP usa o `standalone-full.xml` presente na imagem. Para fornecer o XML
da esteira, crie um `ConfigMap` ou `Secret`, monte-o como somente leitura e defina
`EAP_CONFIG_SOURCE`. O entrypoint copia e endurece o XML, sem alterar a origem.

Não foram declarados PVCs. Reinícios podem perder JMS, timers EJB e arquivos gravados
pela aplicação. Antes de usar esses recursos, defina quais diretórios precisam ser
persistidos e qual StorageClass será usada no SNO.

O TLS termina na Route. O tráfego Route → pod permanece HTTP dentro do cluster. Se
esse trecho também precisar ser cifrado, use uma Route `reencrypt` e configure TLS
real no EAP.

