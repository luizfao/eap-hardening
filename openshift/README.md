# Deploy no OpenShift 4.20

Estes manifestos criam o projeto `eap-hardening`, um build binário deste diretório,
uma `ImageStream`, o `Deployment`, o `Service` e uma `Route` com TLS edge. Nenhuma
credencial é armazenada no repositório.

O pod usa UID arbitrário definido pela SCC do OpenShift, remove todas as capabilities,
desabilita privilege escalation e usa `RuntimeDefault` como perfil seccomp. Não fixe
`runAsUser: 185`: a imagem foi preparada para o UID atribuído ao projeto.

As `NetworkPolicy` restringem a entrada e a saída de todos os pods do projeto. Antes de
aplicar, leia [Impactos da NetworkPolicy](#impactos-da-networkpolicy).

## Organização

Os manifestos são completos e podem ser aplicados diretamente, sem Kustomize.

| Caminho | Conteúdo | Onde aplicar |
|---|---|---|
| `00-namespace.yaml` | Projeto `eap-hardening` | SNO e MNO |
| `10-build.yaml` | `ImageStream` e `BuildConfig` | SNO e MNO |
| `20-application.yaml` | `ServiceAccount`, `Deployment`, `Services` e `Route` | SNO e MNO |
| `30-network-policy-build.yaml` | Policy de saída dos pods de build | SNO e MNO |
| `sno/network-policy.yaml` | Policy principal, com os IPs do SNO | Somente SNO |
| `mno/network-policy.yaml` | Policy principal, com os IPs do MNO | Somente MNO |
| `tests/` | Teste das policies | SNO e MNO, depois do deploy |

Os números definem a ordem em que o `oc apply -f openshift/` aplica os arquivos. O comando
não entra nas subpastas: a policy de cada cluster é sempre aplicada à parte. Não use `-R`,
que aplicaria as policies dos dois clusters e os pods de teste.

| | SNO | MNO |
|---|---|---|
| API | `api.ocp.luiz.lf` | `api.cluster-29cgn.dyn.redhatworkshops.io` |
| Nós | 1 | 3 masters e 2 workers (os masters também recebem aplicações) |
| Rede de pods | `10.128.0.0/14` | `10.232.0.0/14` |
| Rede de Services | `172.30.0.0/16` | `172.231.0.0/16` |
| Rede dos nós | `192.168.122.251` | `10.10.10.0/24` |
| VIP da API / das rotas | Não há; usa o IP do nó | `10.10.10.100` / `10.10.10.101` |
| IP público | Não há | `150.238.17.106`, para a API e as rotas |

## 1. Login e conferência do contexto

Os comandos abaixo alteram o cluster somente a partir da etapa `oc apply`.

```bash
oc config get-contexts
oc whoami --show-server
oc version
```

O mesmo kubeconfig pode conter os dois clusters. **Confira o servidor antes de cada
`oc apply`**; para trocar, use `oc config use-context <contexto>`.

## 2. Validar e aplicar os manifestos

Defina a pasta do cluster em que você está conectado:

```bash
CLUSTER=mno   # ou sno
```

Consulta o cluster, mas não persiste recursos:

```bash
oc apply --dry-run=client -f openshift/ -f openshift/$CLUSTER/
```

Aplicação efetiva:

```bash
oc apply -f openshift/ -f openshift/$CLUSTER/
```

No primeiro deploy, o pod fica em `ImagePullBackOff` ou `ErrImagePull` até o build da etapa
4 publicar a imagem. Reaplicar os arquivos com a aplicação em execução pode reiniciá-la, e
a estratégia `Recreate` a deixa indisponível por alguns instantes.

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
valor de `EAP_IMAGE` em `10-build.yaml` por um digest `@sha256:` aprovado pela sua equipe.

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
| `eaphard-ingress-egress` | `sno/` ou `mno/network-policy.yaml` | Todos do namespace | Bloqueia entrada e saída, exceto o que está listado abaixo |
| `eaphard-build-egress` | `30-network-policy-build.yaml` | Somente pods de build | Libera toda a saída, para o build acessar o registry interno e a API |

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
| Portas dos nós, como SSH (22) e kubelet (10250) | Bloqueado |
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

A regra de saída 3 da policy principal é o modelo para esse cenário, mas, **como está,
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
- O tráfego vindo do próprio nó do pod não é filtrado. O router que estiver no mesmo nó do
  EAP ainda alcança a 8778. No SNO isso acontece sempre; no MNO, o teste confirmou que os
  routers dos outros nós ficam restritos à 8080.
- No MNO, toda a rede `10.10.10.0/24` está bloqueada, exceto as rotas. Um banco ou outro
  serviço nessa rede precisa de uma regra própria.

### Antes de aplicar em outro cluster

As regras de saída 4 e 5 contêm IPs de cada cluster. **Com os IPs de outro cluster, a
aplicação pode funcionar normalmente, mas a API e os nós ficam acessíveis aos pods.** Refaça
este levantamento também se um cluster de testes for recriado.

Os comandos abaixo só consultam o cluster e exigem um usuário `cluster-admin`. Execute-os no
mesmo terminal, pois o passo 3 usa variáveis.

**1. Crie o arquivo do novo cluster e confira o servidor conectado:**

```bash
mkdir openshift/<cluster>
cp openshift/mno/network-policy.yaml openshift/<cluster>/
oc whoami --show-server
```

**2. Obtenha as redes internas, os nós e os VIPs:**

```bash
# Redes de pods e de Services
oc get network.config/cluster \
  -o jsonpath='pods: {.spec.clusterNetwork[*].cidr}{"\n"}services: {.spec.serviceNetwork[*]}{"\n"}'

# IPs dos nós
oc get nodes -o custom-columns='NO:.metadata.name,IP:.status.addresses[?(@.type=="InternalIP")].address'

# Rede dos nós e VIPs (vazio em plataformas sem VIP gerenciado, como o SNO)
oc get infrastructure cluster \
  -o jsonpath='nós: {.status.platformStatus.*.machineNetworks[*]}{"\n"}VIP da API: {.status.platformStatus.*.apiServerInternalIPs[*]}{"\n"}VIP das rotas: {.status.platformStatus.*.ingressIPs[*]}{"\n"}'

# IPs que respondem pelo Service da API (normalmente, os masters)
oc -n default get endpointslices -l kubernetes.io/service-name=kubernetes
```

**3. Veja para quais IPs a API e as rotas resolvem, dentro e fora do cluster:**

```bash
API_HOST=$(oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}' | sed -E 's#https://([^:/]+).*#\1#')
APPS_HOST=$(oc -n openshift-console get route console -o jsonpath='{.spec.host}')
ROUTER=$(oc -n openshift-ingress get pod \
  -l ingresscontroller.operator.openshift.io/deployment-ingresscontroller=default \
  -o jsonpath='{.items[0].metadata.name}')

for h in "$API_HOST" "$APPS_HOST"; do
  echo "$h"
  echo "  dentro: $(oc -n openshift-ingress exec "$ROUTER" -c router -- getent ahostsv4 "$h" | awk '{print $1}' | sort -u | xargs)"
  echo "  fora:   $(getent ahostsv4 "$h" | awk '{print $1}' | sort -u | xargs)"
done
```

**4. Veja como o router é publicado:**

```bash
oc -n openshift-ingress-operator get ingresscontroller default \
  -o jsonpath='{.status.endpointPublishingStrategy.type}{"\n"}'
```

**5. Preencha o arquivo com os resultados.** Para um IP único, use `/32`:

| Regra | O que informar | Passo | SNO | MNO |
|---|---|---|---|---|
| 4, `except` | Rede de pods | 2 | `10.128.0.0/14` | `10.232.0.0/14` |
| 4, `except` | Rede de Services | 2 | `172.30.0.0/16` | `172.231.0.0/16` |
| 4, `except` | Rede dos nós, ou o IP de cada nó | 2 | `192.168.122.251/32` | `10.10.10.0/24` |
| 4, `except` | IPs da API que não estejam na rede dos nós | 2 e 3 | Nenhum | `150.238.17.106/32` |
| 5, `cidr` | IPs das rotas bloqueados pela regra 4 | 2 e 3 | `192.168.122.251/32` | `10.10.10.101/32` e `150.238.17.106/32` |

- **Rede de Services:** bloqueá-la não protege a API, porque o OVN-Kubernetes avalia a saída
  depois de traduzir o `Service` para o IP do master. Os IPs dos nós e da API são
  indispensáveis no `except`.
- **Rede dos nós inteira:** inclui automaticamente os nós criados depois, mas também bloqueia
  bancos e outros serviços nessa rede. Nesse caso, crie uma regra para eles ou informe os nós
  um a um.
- **Regra 5:** se nenhum IP das rotas estiver bloqueado pela regra 4, remova a regra 5.
- **Router `HostNetwork`:** é o caso dos dois clusters de teste, e a tabela acima se aplica.
- **Router `LoadBalancerService`:** o tráfego para as rotas pode ser traduzido para o IP do pod
  do router, e a regra 5 não o liberaria. Se o teste da Route falhar, inclua uma regra de saída
  para o namespace `openshift-ingress`, nas portas 80 e 443.

**6. Confira os IPs, aplique e teste.** Nenhum IP do cluster de origem deve restar no arquivo:

```bash
grep -nE '([0-9]{1,3}\.){3}[0-9]{1,3}' openshift/<cluster>/network-policy.yaml
oc apply --dry-run=client -f openshift/<cluster>/
```

Depois, siga a etapa 2 deste README com `CLUSTER=<cluster>` e execute o teste abaixo.

### Testar

Com a policy aplicada, a aplicação em execução e um usuário `cluster-admin`:

```bash
./openshift/tests/test-network-policy.sh
```

O script descobre os IPs no cluster atual e cria pods temporários, definidos em
`tests/network-policy-test.yaml`: um neste projeto e outro no namespace
`eap-hardening-np-test`, sem policy. O segundo comprova que os bloqueios vêm da policy. Os
recursos são removidos ao final, e o script retorna erro se houver divergência. Ele não
inicia se a policy aplicada não contiver a rede de pods do cluster atual.

As linhas `INFO` não contam como divergência. Elas aparecem para o router no mesmo nó do EAP
e, no pod sem policy, para o acesso à API pelo IP público.

O script confere as regras atuais, inclusive a saída para o console. Ele não testa Redis nem
Data Grid. Ao alterar a policy, atualize também os resultados esperados no script.

| Cluster | Situação em 14/12/2026 |
|---|---|
| SNO (4.20.32) | Policy testada sem divergências |
| MNO (4.20.49) | Policy testada sem divergências; build concluído com as policies ativas |

### Reverter

Para remover as restrições sem afetar a aplicação:

```bash
oc delete -f openshift/$CLUSTER/network-policy.yaml -f openshift/30-network-policy-build.yaml
```

Para recriá-las, repita o `oc apply` da etapa 2.

## Configuração e persistência

Por padrão, o EAP usa o `standalone-full.xml` presente na imagem. Para fornecer o XML
da esteira, crie um `ConfigMap` ou `Secret`, monte-o como somente leitura e defina
`EAP_CONFIG_SOURCE`. O entrypoint copia e endurece o XML, sem alterar a origem.

Não foram declarados PVCs. Reinícios podem perder JMS, timers EJB e arquivos gravados
pela aplicação. Antes de usar esses recursos, defina quais diretórios precisam ser
persistidos e qual StorageClass será usada em cada cluster.

O TLS termina na Route. O tráfego Route → pod permanece HTTP dentro do cluster. Se
esse trecho também precisar ser cifrado, use uma Route `reencrypt` e configure TLS
real no EAP.

