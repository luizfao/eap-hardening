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

Os manifestos são aplicados diretamente, sem Kustomize. Só as policies de saída
`isolate-namespace-egress` precisam ser preenchidas antes, com os IPs do seu cluster: veja
[Preencher os IPs do cluster](#preencher-os-ips-do-cluster).

| Caminho | Conteúdo | Onde aplicar |
|---|---|---|
| `00-namespace.yaml` | Projeto `eap-hardening` | SNO e MNO |
| `10-build.yaml` | `ImageStream` e `BuildConfig` | SNO e MNO |
| `20-application.yaml` | `ServiceAccount`, `Deployment`, `Services` e `Route` | SNO e MNO |
| `30-network-policy-build.yaml` | Policy de saída dos pods de build | SNO e MNO |
| `network-policy/yaml/np-isolate-namespace.yaml` | Policy de entrada `isolate-namespace` | SNO e MNO |
| `network-policy/yaml/sno/np-isolate-namespace-egress.yaml` | Policy de saída `isolate-namespace-egress`, modelo para SNO | Somente SNO |
| `network-policy/yaml/mno/np-isolate-namespace-egress.yaml` | Policy de saída `isolate-namespace-egress`, modelo para MNO | Somente MNO |
| `network-policy/lote.txt` | Namespaces em que as policies são ligadas e desligadas | — |
| `network-policy/aplica_yaml.sh` | Liga (`ativa`) e desliga (`desativa`) uma policy em um lote | — |
| `network-policy/descobre_ips.sh` | Gera as regras de saída 4 e 5 do cluster conectado | — |
| `network-policy/descobre_egress.sh` | Observa a saída real dos namespaces, para restringir a regra 4 | Somente OVN-Kubernetes |
| `network-policy/testa_network_policy.sh` | Teste das duas policies | SNO e MNO, depois de ligá-las |

Os números definem a ordem em que o `oc apply -f openshift/` aplica os arquivos. O comando
não entra nas subpastas, e as policies de `network-policy/` não têm `namespace`: elas são
ligadas e desligadas à parte, por namespace, com o `aplica_yaml.sh`. Não use `-R`.

A estratégia de policies, os scripts e o modelo de lote são os mesmos de `caixa/novo/`.
`aplica_yaml.sh`, `descobre_ips.sh`, `descobre_egress.sh` e `np-isolate-namespace.yaml` são
cópias idênticas; ao alterar um lado, copie para o outro. As diferenças são intencionais:

- a policy de saída tem um modelo por tipo de cluster (`yaml/sno/`, `yaml/mno/`), com marcas
  `TROCAR` nos IPs a preencher;
- a regra de saída 3 libera `openshift-gitops` e `openshift-console` (8080/8443), só para
  testes, em vez do modelo de Redis e Data Grid;
- o `testa_network_policy.sh` aceita essa regra 3 (os ajustes estão no cabeçalho do script).

Os nomes e IPs deste guia são exemplos, com domínios e faixas reservados para documentação
(`example.com` e RFC 5737) e as redes de pods e de Services padrão do OpenShift:

| | SNO | MNO |
|---|---|---|
| API | `api.sno.example.com` | `api.mno.example.com` |
| Nós | 1 | 3 masters e 2 workers (os masters também recebem aplicações) |
| Rede de pods | `10.128.0.0/14` | `10.128.0.0/14` |
| Rede de Services | `172.30.0.0/16` | `172.30.0.0/16` |
| Rede dos nós | `192.0.2.10` | `198.51.100.0/24` |
| VIP da API / das rotas | Não há; usa o IP do nó | `198.51.100.100` / `198.51.100.101` |
| IP público | Não há | `203.0.113.10`, para a API e as rotas |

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

Consulta o cluster, mas não persiste recursos:

```bash
oc apply --dry-run=client -f openshift/
```

Aplicação efetiva:

```bash
oc apply -f openshift/
```

As policies de entrada e saída são ligadas depois, em [Ligar e
desligar](#ligar-e-desligar).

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
| `isolate-namespace` | `network-policy/yaml/np-isolate-namespace.yaml` | Todos do namespace | Bloqueia a entrada, exceto o que está listado abaixo |
| `isolate-namespace-egress` | `network-policy/yaml/<cluster>/np-isolate-namespace-egress.yaml` | Todos do namespace | Bloqueia a saída, exceto o que está listado abaixo |
| `eaphard-build-egress` | `30-network-policy-build.yaml` | Somente pods de build | Libera toda a saída, para o build acessar o registry interno e a API |

As policies são aditivas: se outra `NetworkPolicy` do namespace liberar um tráfego, ele
fica liberado, mesmo que estas não o permitam. Por isso as duas primeiras podem ser ligadas
e desligadas de forma independente: sem a de saída, a saída fica livre; sem a de entrada, a
entrada fica livre.

### Entrada

| Origem | Acesso aos pods |
|---|---|
| Pods do mesmo namespace | Todas as portas |
| Router do OpenShift e host network | Todas as portas |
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
  de outros namespaces, exceto os de monitoramento, o router e os componentes host network.
- **Novos pods no namespace:** já nascem com as mesmas restrições, inclusive `Jobs` e pods
  de diagnóstico.

A imagem da aplicação é baixada pelo nó, não pelo pod; por isso o rollout funciona mesmo
com o registry interno bloqueado.

### Redis e Data Grid em outro namespace

A regra de saída 3 da `isolate-namespace-egress` é o modelo para esse cenário, mas, **nos
laboratórios, não libera Redis nem Data Grid**: ela só inclui os namespaces
`openshift-gitops` e `openshift-console`, nas portas 8080 e 8443. Nos clusters das
aplicações, substitua-a por uma regra para cada serviço, como em
`caixa/novo/yaml/np-isolate-namespace-egress.yaml`:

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
  impede o envio de dados para a internet. Para restringi-la, veja [Descobrir a saída
  real](#descobrir-a-saída-real).
- Quem puder criar pods neste namespace pode usar a label `openshift.io/build.name` e obter
  saída irrestrita. Restrinja essa permissão ou remova a policy de build se a imagem for
  construída fora do projeto.
- O router, os componentes host network e o monitoramento alcançam todas as portas dos
  pods, inclusive Jolokia (8778) e recuperação de transações (4712).
- A saída para `openshift-gitops` e `openshift-console` existe somente para testes. Não a
  leve para os clusters das aplicações.
- O tráfego vindo do próprio nó do pod não é filtrado.
- No MNO, toda a rede dos nós está bloqueada, exceto as rotas. Um banco ou outro serviço
  nessa rede precisa de uma regra própria.
- As policies e os scripts foram feitos e testados em OpenShift 4.20 com OVN-Kubernetes.
  Em OpenShift SDN (por exemplo, OKD 4.12), não foi validado que as regras 1 (DNS na 5353)
  e 4 funcionem igual, pois ambas assumem a avaliação depois do DNAT feita pelo OVN, e o
  `descobre_egress.sh` só consegue a foto das conexões abertas. Confira o tipo de rede antes:
  `oc get network.config/cluster -o jsonpath='{.status.networkType}{"\n"}'`.

### Ligar e desligar

O `aplica_yaml.sh` aplica ou remove uma policy em todos os namespaces de um lote (um por
linha; `lote.txt` contém só `eap-hardening`). Antes, [preencha os IPs do
cluster](#preencher-os-ips-do-cluster) na policy de saída. Sem `--confirma`, o script só
mostra os comandos. Ele lê os arquivos de `yaml/` relativos à pasta atual, por isso rode-o de
`network-policy/`:

```bash
cd openshift/network-policy
oc whoami --show-server
CLUSTER=meu-cluster   # a pasta de yaml/ com a variante preenchida

# Validação no servidor, sem persistir
oc apply --dry-run=server -n eap-hardening -f yaml/np-isolate-namespace.yaml \
  -f yaml/$CLUSTER/np-isolate-namespace-egress.yaml

# Ligar (sem --confirma é só simulação)
./aplica_yaml.sh ativa lote.txt np-isolate-namespace.yaml --confirma
./aplica_yaml.sh ativa lote.txt $CLUSTER/np-isolate-namespace-egress.yaml --confirma
```

Para desligar, informe o nome da policy em `NETWORK_POLICY_NAME`. Desligue a de saída
primeiro quando o objetivo for liberar rapidamente uma aplicação que parou:

```bash
NETWORK_POLICY_NAME=isolate-namespace-egress ./aplica_yaml.sh desativa lote.txt --confirma
NETWORK_POLICY_NAME=isolate-namespace ./aplica_yaml.sh desativa lote.txt --confirma
```

A `eaphard-build-egress` faz parte do deploy e pode continuar aplicada: ela só libera.

### Preencher os IPs do cluster

As regras de saída 4 e 5 dependem dos IPs de cada cluster. Os arquivos de `yaml/sno/` e
`yaml/mno/` são modelos: enquanto houver um `<...>` por preencher, a API do cluster os recusa
por CIDR inválido. **Com os IPs de outro cluster, a aplicação pode funcionar normalmente, mas
a API e os nós ficam acessíveis aos pods.** Refaça este levantamento também se um cluster de testes for recriado.

**1. Confira o cluster, a versão e o tipo de rede** (veja a última limitação acima):

```bash
oc whoami --show-server
oc get clusterversion
oc get network.config/cluster -o jsonpath='{.status.networkType}{"\n"}'
```

**2. Crie a variante do novo cluster e gere as regras 4 e 5.** O `descobre_ips.sh` só
consulta o cluster e exige `cluster-admin`. Ele imprime as regras prontas para colar,
mencionando `yaml/np-isolate-namespace-egress.yaml` (o nome usado em `caixa/novo`); aqui,
cole em `yaml/<cluster>/np-isolate-namespace-egress.yaml`:

```bash
cd openshift/network-policy
mkdir yaml/<cluster>
cp yaml/mno/np-isolate-namespace-egress.yaml yaml/<cluster>/   # ou yaml/sno/
./descobre_ips.sh            # bloqueia a rede dos nós inteira
MODO=nos ./descobre_ips.sh   # bloqueia só os IPs dos nós, um a um
```

Substitua também o cabeçalho do arquivo pelo nome do cluster, e não envie a variante
preenchida a um repositório público. O script preenche (valores de exemplo):

| Regra | O que informar | SNO | MNO |
|---|---|---|---|
| 4, `except` | Rede de pods | `10.128.0.0/14` | `10.128.0.0/14` |
| 4, `except` | Rede de Services | `172.30.0.0/16` | `172.30.0.0/16` |
| 4, `except` | Rede dos nós, ou o IP de cada nó | `192.0.2.10/32` | `198.51.100.0/24` |
| 4, `except` | IPs da API que não estejam na rede dos nós | Nenhum | `203.0.113.10/32` |
| 5, `cidr` | IPs das rotas bloqueados pela regra 4 | `192.0.2.10/32` | `198.51.100.101/32` e `203.0.113.10/32` |

- **Rede de Services:** bloqueá-la não protege a API, porque o OVN-Kubernetes avalia a saída
  depois de traduzir o `Service` para o IP do master. Os IPs dos nós e da API são
  indispensáveis no `except`.
- **Rede dos nós inteira:** inclui automaticamente os nós criados depois, mas também bloqueia
  bancos e outros serviços nessa rede. Nesse caso, use `MODO=nos` ou crie uma regra para eles.
- **Regra 5:** se nenhum IP das rotas estiver bloqueado pela regra 4, remova a regra 5.
- **Router `LoadBalancerService`:** o tráfego para as rotas pode ser traduzido para o IP do pod
  do router, e a regra 5 não o liberaria. O script avisa; se o teste da Route falhar, inclua
  uma regra de saída para o namespace `openshift-ingress`, nas portas 80 e 443.

**3. Confira os IPs, ligue e teste.** Nenhuma marca `TROCAR` deve restar no arquivo, e todos
os IPs devem ser do cluster de destino:

```bash
grep -n TROCAR yaml/<cluster>/np-isolate-namespace-egress.yaml   # não deve mostrar nada
grep -nE '([0-9]{1,3}\.){3}[0-9]{1,3}' yaml/<cluster>/np-isolate-namespace-egress.yaml
```

Depois, siga [Ligar e desligar](#ligar-e-desligar) com `CLUSTER=<cluster>` e [Testar](#testar).

### Descobrir a saída real

A regra 4 libera qualquer destino fora do cluster. Para trocá-la por uma lista de destinos
liberados sem quebrar a aplicação, observe antes o que cada namespace realmente acessa com o
`descobre_egress.sh`. Ele combina o log de ACL do OVN-Kubernetes (ligado por uma anotação no
namespace, que não altera o tráfego) com fotos das conexões abertas nos pods, e gera um
relatório e uma proposta de regra 4 por namespace. Exige `cluster-admin`, OVN-Kubernetes e a
`isolate-namespace-egress` já ligada: sem policy de saída, o OVN não registra nada.

```bash
cd openshift/network-policy
./descobre_egress.sh liga lote.txt --confirma   # anota os namespaces (sem --confirma, só simula)
./descobre_egress.sh coleta lote.txt            # repita durante a observação
./descobre_egress.sh relatorio lote.txt         # refaz os relatórios com o que já coletou
./descobre_egress.sh desliga lote.txt --confirma
```

Os dados se acumulam em `egress-<cluster>/` (ignorado pelo git, pois contém IPs do cluster)
e os relatórios ficam em `egress-<cluster>/<namespace>/`. Os logs dos nós giram, então rode a
coleta várias vezes e cubra um ciclo de negócio completo (lotes noturnos, fechamento de mês).
A proposta só traz o que foi usado no período: revise-a com os responsáveis pela aplicação
antes de aplicar. Se o namespace for gerenciado por GitOps, inclua a anotação no repositório
durante a observação.

### Testar

Com as duas policies ligadas, a aplicação em execução e um usuário `cluster-admin`:

```bash
cd openshift/network-policy
./testa_network_policy.sh
```

O script descobre os IPs no cluster atual e cria dois pods temporários: um neste projeto e
outro no namespace `np-test-controle`, sem policy, que comprova que os bloqueios vêm das
policies. Os recursos são removidos ao final, e o script retorna erro se houver divergência.
Ele não inicia se a policy de saída não contiver a rede de pods do cluster atual.

As variáveis do cabeçalho permitem testar outro namespace e aplicação (`NS`, `APP_LABEL`,
`APP_PORT`, `APP_SVC`), Redis e Data Grid (`REDIS_NS`, `DATAGRID_NS`, vazios por padrão) e
outro destino externo (`EXTERNAL`). As linhas `INFO` não contam como divergência.

| Cluster | Situação em 17/12/2026 |
|---|---|
| SNO (4.20.32) | Policies em duas partes ainda não testadas |
| MNO (4.20.49) | Policies em duas partes ainda não testadas com esta regra 3 |

Os testes de 14/12/2026 (sem divergências nos dois clusters, build concluído no MNO) valem
para a policy única `eaphard-ingress-egress`, que restringia a entrada do router à 8080.

### Reverter

Desligue as duas policies como em [Ligar e desligar](#ligar-e-desligar). Para remover também
a policy de build:

```bash
oc delete -f openshift/30-network-policy-build.yaml
```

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

