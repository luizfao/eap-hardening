# Deploy no OpenShift 4.20

Estes manifestos criam o projeto `eap-hardening`, um build binário deste diretório,
uma `ImageStream`, o `Deployment`, o `Service` e uma `Route` com TLS edge. Nenhuma
credencial é armazenada no repositório.

O pod usa UID arbitrário definido pela SCC do OpenShift, remove todas as capabilities,
desabilita privilege escalation e usa `RuntimeDefault` como perfil seccomp. Não fixe
`runAsUser: 185`: a imagem foi preparada para o UID atribuído ao projeto.

As `NetworkPolicy` restringem a entrada e a saída de todos os pods do projeto. Antes de
aplicar, leia [Impactos da NetworkPolicy](#impactos-da-networkpolicy).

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

## Impactos da NetworkPolicy

| Policy | Arquivo | Pods afetados | Efeito |
|---|---|---|---|
| `eaphard-ingress-egress` | `network-policy.yaml` | Todos do namespace | Bloqueia entrada e saída, exceto o que está listado abaixo |
| `eaphard-build-egress` | `network-policy-build.yaml` | Somente pods de build | Libera toda a saída, para o build acessar o registry interno e a API |

As policies são aditivas: se outra `NetworkPolicy` do namespace liberar um tráfego, ele
fica liberado, mesmo que estas não o permitam.

### Entrada

| Origem | Acesso aos pods |
|---|---|
| Pods do mesmo namespace | Todas as portas |
| Router do OpenShift e host network | Somente 8080 |
| `openshift-monitoring` e `openshift-user-workload-monitoring` | Todas as portas |
| Qualquer outro namespace | Bloqueado, inclusive pelo `Service` |

### Saída

| Destino | Situação |
|---|---|
| DNS do cluster e pods do mesmo namespace | Liberado |
| Redes externas (bancos, APIs, internet) | Liberado em todas as portas |
| Rotas `*.apps` (80/443) | Liberado |
| API do OpenShift, inclusive por `kubernetes.default.svc` | Bloqueado |
| Portas do nó, como SSH (22) e kubelet (10250) | Bloqueado |
| `openshift-gitops` e `openshift-console` (pods nas portas 8080 e 8443) | Liberado, somente para testes |
| Pods e Services dos demais namespaces, inclusive o registry interno | Bloqueado |

### O que muda para as aplicações

- **Chamadas entre namespaces:** o acesso por `Service` deixa de funcionar nos dois
  sentidos, exceto para os namespaces liberados. Use a Route ou libere o outro namespace
  explicitamente na policy.
- **Redis, Data Grid, banco ou fila dentro do cluster, em outro namespace:** ficam
  inacessíveis até serem liberados. Veja [Redis e Data Grid em outro
  namespace](#redis-e-data-grid-em-outro-namespace).
- **Aplicações que consultam a API do OpenShift:** falham. Isso inclui a descoberta
  JGroups por `KUBE_PING`; este projeto usa `DNS_PING`, que não depende da API.
- **Métricas:** continuam acessíveis ao monitoramento do OpenShift em qualquer porta.
- **Jolokia (8778) e recuperação de transações (4712):** deixam de ser acessíveis a partir
  de outros namespaces, exceto os de monitoramento.
- **Novos pods no namespace:** já nascem com as mesmas restrições, inclusive `Jobs` e pods
  de diagnóstico.

A imagem da aplicação é baixada pelo nó, não pelo pod; por isso o rollout funciona mesmo
com o registry interno bloqueado.

### Redis e Data Grid em outro namespace

A regra de saída 3 de `network-policy.yaml` é o modelo para esse cenário, mas, **como está,
não libera Redis nem Data Grid**: ela só inclui os namespaces `openshift-gitops` e
`openshift-console`, nas portas 8080 e 8443. Nos clusters das aplicações, substitua-a por
uma regra para cada serviço:

```yaml
    # Redis
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: <namespace-redis>
          podSelector:
            matchLabels:
              <label-dos-pods-redis>: <valor>
      ports:
        - protocol: TCP
          port: 6379

    # Data Grid (Hot Rod e REST)
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: <namespace-datagrid>
          podSelector:
            matchLabels:
              <label-dos-pods-datagrid>: <valor>
      ports:
        - protocol: TCP
          port: 11222
```

- **Regras separadas:** em uma única regra com os dois namespaces e as duas portas, cada
  porta ficaria liberada nos dois namespaces.
- **`podSelector`:** mantenha-o no mesmo item do `namespaceSelector`, sem outro `-`. Com
  outro `-`, a regra liberaria o namespace inteiro e também os pods do próprio projeto que
  tivessem a label. O `podSelector` é opcional; sem ele, todos os pods do namespace ficam
  acessíveis na porta indicada.
- **Porta do pod:** use a porta em que o pod escuta, não a do `Service`, pois a policy é
  avaliada depois da tradução. 6379 e 11222 são os valores padrão; com Redis Sentinel,
  inclua também a 26379.

Para obter labels, portas e policies do destino:

```bash
oc -n <namespace> get pods --show-labels
oc -n <namespace> get endpointslices
oc -n <namespace> get networkpolicy
```

**O namespace de destino também precisa aceitar a entrada.** Se os pods do Redis ou do Data
Grid forem selecionados por uma policy de `Ingress`, a regra de saída acima não basta. Crie
a liberação no namespace de destino, uma para cada serviço:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-from-eap
  namespace: <namespace-redis-ou-datagrid>
spec:
  podSelector:
    matchLabels:
      <label-dos-pods>: <valor>
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: <namespace-da-aplicacao>
      ports:
        - protocol: TCP
          port: <6379-ou-11222>
```

As respostas não precisam de regra própria, porque pertencem à conexão já autorizada. O
namespace da aplicação não precisa liberar a entrada vinda do Redis ou do Data Grid.

### Limitações

- A saída para redes externas não é filtrada por destino nem por porta. A policy não
  impede o envio de dados para a internet.
- Quem puder criar pods neste namespace pode usar a label `openshift.io/build.name` e obter
  saída irrestrita. Restrinja essa permissão ou remova a policy de build se a imagem for
  construída fora do projeto.
- O monitoramento alcança todas as portas dos pods, inclusive Jolokia (8778) e recuperação
  de transações (4712).
- A saída para `openshift-gitops` e `openshift-console` existe somente para testes. Não a
  leve para os clusters das aplicações.
- O tráfego vindo do próprio nó do pod não é filtrado. No SNO, onde o router está sempre no
  mesmo nó, ele ainda alcança a 8778. A restrição do router à 8080 só pode ser comprovada
  em um cluster com mais de um nó.

### Antes de aplicar em outro cluster

Os IPs de `network-policy.yaml` são do SNO (`192.168.122.251`). **Sem ajustá-los, a
aplicação pode funcionar normalmente, mas a API e os nós ficam acessíveis aos pods.**

Bloquear a rede de Services (`172.30.0.0/16`) não protege a API: o OVN-Kubernetes avalia
a saída depois de traduzir o `Service` para o IP do master. Inclua no `except` o VIP da
API e o IP de cada master; inclua também os workers para bloquear SSH e kubelet. Depois
revise a regra de saída 5 conforme os IPs das rotas `*.apps`.

```bash
oc get network.config/cluster -o jsonpath='{.spec}{"\n"}'
oc get nodes -o wide
oc get infrastructure cluster -o jsonpath='{.status.platformStatus}{"\n"}'
oc -n openshift-ingress-operator get ingresscontroller default \
  -o jsonpath='{.status.endpointPublishingStrategy}{"\n"}'
```

### Testar

Com a aplicação em execução e um usuário `cluster-admin`:

```bash
./openshift/tests/test-network-policy.sh
```

O script descobre os IPs no cluster atual e cria pods temporários, definidos em
`tests/network-policy-test.yaml`: um neste projeto e outro no namespace
`eap-hardening-np-test`, sem policy. O segundo comprova que os bloqueios vêm da policy. Os
recursos são removidos ao final, e o script retorna erro se houver divergência.

O script confere as regras atuais, inclusive a saída para o console. Ele não testa Redis nem
Data Grid. Ao alterar a policy, atualize também os resultados esperados no script.

Em 14/12/2026, no SNO (OpenShift 4.20.32), a versão anterior da policy passou sem
divergências e permitiu um build completo. Ela limitava o monitoramento à 8080 e não
liberava `openshift-gitops` nem `openshift-console`. A versão atual ainda não foi testada.

### Reverter

Para remover as restrições sem afetar a aplicação:

```bash
oc -n eap-hardening delete -f openshift/network-policy.yaml \
  -f openshift/network-policy-build.yaml
```

Um novo `oc apply -k openshift/` recria as policies.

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

