# JBoss EAP 7 com Java 8 e hardening leve

A imagem parte de um EAP oficial com Java 8. O hardening **light** agora é aplicado
na inicialização, depois da entrega do XML definitivo pela esteira e antes do EAP.
O build não executa o hardening completo nem apaga usuários da configuração recebida.

Skill utilizada: [.agents/skills/jboss-eap-hardening/SKILL.md](.agents/skills/jboss-eap-hardening/SKILL.md).

## Ordem da esteira

```text
Construir a imagem e entregar os WAR/EAR
    -> Copiar ou montar o standalone.xml final
    -> Executar /usr/local/bin/entrypoint.sh
    -> Copiar a configuração para uma área gravável
    -> Aplicar hardening light e, quando configurado, DNS_PING nessa cópia
    -> Iniciar o EAP apontando para o XML endurecido
```

O XML de origem não é alterado. Uma substituição feita pela esteira antes do
entrypoint é lida e endurecida; o hardening não depende mais de um XML preparado
anteriormente no build. A esteira deve concluir a entrega dos arquivos antes do
entrypoint. Não sobrescreva arquivos depois que o EAP começar a iniciar.

O processo que prepara o XML e inicia o EAP deve ser este entrypoint. Se o Deployment
sobrescrever `command` para executar `standalone.sh` diretamente, essa preparação
será ignorada. Atualizações de ConfigMap/Secret depois do início não alteram a
cópia em uso: faça um novo rollout para carregar e endurecer a nova configuração.
O entrypoint ativa o tratamento de sinais do `standalone.sh` para encaminhar
`SIGTERM` à JVM e aguardar o encerramento do servidor.

## Selecionar o XML final

### XML entregue na pasta de configuração da instalação

Por padrão, lê `$JBOSS_HOME/standalone/configuration/standalone-full.xml`.
Se a esteira fornecer outro nome, configure:

```text
EAP_SERVER_CONFIG=standalone.xml
```

Também aceita `-c standalone.xml` ou `--server-config=standalone.xml` nos argumentos.
Essas seleções são consumidas pelo entrypoint: o servidor recebe somente o nome
da cópia já endurecida. Argumentos como propriedades da aplicação continuam sendo
repassados. Não combine esses argumentos com `EAP_CONFIG_SOURCE`.

### XML externo em ConfigMap, Secret ou volume somente leitura

Monte o arquivo e indique o caminho **dentro do contêiner**:

```yaml
# Trecho para adaptar ao Deployment da sua esteira.
env:
  - name: EAP_CONFIG_SOURCE
    value: /config/standalone.xml
volumeMounts:
  - name: eap-config
    mountPath: /config
    readOnly: true
```

Defina o volume `eap-config` conforme o ConfigMap/Secret existente no seu projeto.
O entrypoint lê o XML externo, desreferencia o link do ConfigMap e aplica as regras
somente em uma cópia gravável. Não precisa modificar o ConfigMap.

Os outros arquivos relativos à configuração, como `application-users.properties`,
`logging.properties` e keystores, são copiados de `JBOSS_CONFIG_DIR` ou, por padrão,
de `$JBOSS_BASE_DIR/configuration` (`$JBOSS_HOME/standalone/configuration`).
Se toda a configuração estiver em um diretório externo, defina `JBOSS_CONFIG_DIR`
para esse diretório e forneça também os arquivos auxiliares necessários. O caminho
`jboss.server.config.dir` passa a apontar para a cópia, preservando referências
relativas. Caminhos absolutos nos seus XML/properties continuam exigindo os mounts
originais correspondentes.

A cópia fica em `$JBOSS_BASE_DIR/tmp/hardening-config.XXXXXXXX/`, com proprietário
do processo e grupo 0. O diretório tmp precisa ser gravável. Para encontrar o XML
que o EAP realmente está utilizando, consulte:

```bash
cat /opt/eap/standalone/tmp/hardening-config.path
```

Ajuste o caminho se usar outro `JBOSS_HOME` ou `JBOSS_BASE_DIR`. O ponteiro é
atualizado somente após o hardening terminar com sucesso. Uma falha de leitura,
validação, cópia ou edição impede que o entrypoint inicie o EAP.

## Regras do perfil light

- Desativa `auto-deploy-zipped`, `auto-deploy-exploded` e `auto-deploy-xml`.
  Mantém o scanner ativo para solicitações explícitas via `.dodeploy`.
- Remove os bindings `management-http` e `management-https` do grupo
  `standard-sockets` somente quando não houver referências no XML. Referências
  dinâmicas a bindings são preservadas de forma conservadora.
- Remove a localização `/` ligada ao handler `welcome-content` do host
  `default-host`, servidor `default-server`, do Undertow. Uma raiz ligada a um
  handler próprio da aplicação é preservada.
- Remove as referências `server-header` e `x-powered-by-header`, quando presentes.
- Quando `EAP_JGROUPS_DNS_QUERY` está definido, configura `dns.DNS_PING` na stack
  do canal JGroups default. Falha sem iniciar o EAP se já houver outro protocolo
  de descoberta, evitando duas estratégias concorrentes na mesma stack.

**Preserva** interfaces e usuários administrativos, console, JMX, health/metrics,
interface de rede management, datasources, EJB/JMS e autenticação da aplicação.
O perfil light não fecha nem restringe a rede administrativa: mantenha as
restrições de rede adequadas à configuração entregue pela esteira e não publique
essas portas inadvertidamente. O Compose publica somente HTTP em localhost.

A correção anterior de `WFLYCTL0362` tratava o perfil completo, que removia a
interface administrativa e seus dependentes health/metrics. O perfil light deixa
esses recursos conforme recebidos e não precisa removê-los. Ele não restaura
recursos que já tenham sido excluídos de um XML: use a configuração original ou
backup válido como entrada se precisar recuperá-los.

## Base, autenticação e build

```text
registry.redhat.io/jboss-eap-7/eap74-els-openjdk8-openshift-rhel8:latest
```

A base do FROM exige autenticação no registry da Red Hat e acesso ELS na conta.
Só fazer login não concede acesso ELS. Credenciais não são gravadas na imagem ou
no `.env`. Não há substituição automática por WildFly ou versão EAP anterior.

`EAP_IMAGE` pode ser fixada por digest aprovado (`imagem@sha256:...`). A versão
esperada é EAP 7.4.26; `EAP_VERSION` deve corresponder à base. O build verifica
Java 8, JDK completo com javac e versão efetiva do EAP. O entrypoint usa o parser
XML do Java e precisa do JDK completo; não escolha uma base apenas JRE/runtime.
Não são usados ZIPs ou instaladores locais.

```powershell
docker login registry.redhat.io
Copy-Item .env.example .env
# Confira a base e a versão; a aplicação de exemplo já está em applications/.
docker compose config --quiet
docker compose build --pull
docker compose up -d --wait --wait-timeout 300
docker compose logs -f eap
```

`EAP_CONFIG_SOURCE` do `.env` é um caminho no contêiner; monte o arquivo nesse
caminho por override do Compose se estiver fora da imagem. No OpenShift, configure
as variáveis e mounts do Deployment. O Compose serve somente à execução local.
A imagem base é destinada ao OpenShift, mas o entrypoint próprio não executa o
processo S2I. O manifesto deste projeto fornece explicitamente identidade do nó,
descoberta JGroups por DNS e os demais valores necessários ao runtime.

## Aplicações e persistência

O build compila `applications/eap7-getting-started` em um estágio Maven/Java 8
separado. O perfil `openshift` gera `ROOT.war`, e somente esse WAR é copiado para a
imagem final. A origem e as instruções específicas estão no README da aplicação.

Outros WAR/EAR podem ser incluídos em `deployments/`; configure drivers, módulos,
datasources e dependências na esteira. O Dockerfile cria `.dodeploy` para
WAR/EAR/JAR/RAR incluídos naquele build, respeitando `.skipdeploy`. Se sua esteira
adicionar aplicações depois, forneça os respectivos marcadores `.dodeploy` também.
Não são criados marcadores automaticamente na inicialização; copiar novos arquivos
para a pasta monitorada, sozinho, não deve disparar o deploy.

Marcadores antigos `.failed`, `.deployed`, `.undeployed`, `.isdeploying`,
`.isundeploying` e `.pending` são excluídos do contexto de build. Marcadores
intencionais `.skipdeploy` e `.dodeploy` são preservados. Prefira publicar uma nova
imagem em vez de alterar deployments em um contêiner ativo.

O processo usa UID 185 como padrão local sem root; o OpenShift atribui o UID de
acordo com a SCC. Diretórios graváveis permitem escrita pelo grupo 0. Binários e
módulos permanecem protegidos contra escrita. O Compose remove capabilities e
ativa no-new-privileges. Não é necessário fixar runAsUser no Deployment.

O Compose não cria volumes implicitamente. Recriar o contêiner perde dados locais,
incluindo JMS, timers EJB e arquivos da aplicação. Planeje volumes e backups para
`/opt/eap/standalone/data` e dados próprios antes de usar recursos persistentes.
As permissões de volumes montados precisam corresponder às políticas do cluster.
Mudanças feitas pelo EAP na cópia temporária da configuração não são propagadas
para o ConfigMap/XML original e não devem ser usadas como configuração persistente.

O manifesto OpenShift cria o Service headless `eaphard-ping` e usa `DNS_PING` para
descoberta JGroups. Isso permite que o canal inicialize sem acesso à API Kubernetes;
não substitui o planejamento de estado persistente, identidade transacional e HA.
O projeto não configura TLS próprio. Para acesso remoto, defina TLS no EAP ou no
proxy/Route e proteja o trecho HTTP em rede privada confiável.

## Healthcheck

A sonda verifica `http://127.0.0.1:8080/index.html` e falha se encontrar um marcador
`.failed` na pasta de deployments. Aceita apenas 2xx ou 3xx; 4xx, 5xx e falha de
conexão deixam o contêiner sem saúde. Ajuste `EAP_HEALTHCHECK_PATH` e
`EAP_HEALTHCHECK_PORT` conforme a aplicação. Essas variáveis não mudam o listener
nem a publicação das portas. O check valida a disponibilidade de um recurso HTTP,
mas não substitui uma verificação das regras de negócio.

## Ferramentas manuais

- `container/apply-hardening-xml-disable-auto-deploy.sh`: altera exclusivamente
  `auto-deploy-zipped=true`, `auto-deploy-exploded=false`, `auto-deploy-xml=false`,
  `scan-enabled=true` e `scan-interval=0` em todos os deployment scanners existentes.
  Permite o deploy dos pacotes compactados no boot, sem varreduras posteriores. Preserva
  portas, interfaces administrativas, JMX, health/metrics, Undertow e aplicações.
  Se não houver scanner, não cria um novo nem altera o arquivo. Não cria `.dodeploy`.
- `container/apply-hardening-xml-light.sh`: mesmas regras usadas pelo entrypoint.
- `container/apply-hardening-xml.sh`: perfil completo, removendo também interfaces
  administrativas, JMX remoto e health/metrics do servidor.
- `container/hardening.cli`: alternativa completa por CLI embedded, disponível
  para uso manual; não é executada pelo build ou entrypoint atuais.

No `hardening.cli`, o scanner default usa `auto-deploy-zipped=true`,
`auto-deploy-exploded=false`, `auto-deploy-xml=false`, `scan-enabled=true` e
`scan-interval=0`. Isso permite implantar WAR/EAR presentes na inicialização,
sem monitorar mudanças depois. Um pacote ou `.dodeploy` adicionado durante a
execução aguardará a próxima inicialização. A configuração não bloqueia outras
formas de deploy autorizadas; apenas elimina as varreduras periódicas do scanner.
Entregue os pacotes completos antes de iniciar o EAP.

Esse comportamento do arquivo CLI foi validado no EAP 7.4.0 do ZIP: o WAR inicial
subiu sem marcador; um WAR e um `.dodeploy` entregues depois do boot não foram
processados; o pacote pendente subiu após reiniciar. Resultado local em
`test-results/startup-scanner.json`.

O arquivo CLI e o editor exclusivo de scanner usam esse perfil de inicialização.
O entrypoint e os demais editores XML mantêm seus perfis, incluindo auto deploy
desativado no light.
O `hardening.cli` continua sendo offline (`embed-server`/`stop-embedded-server`)
e também aplica suas outras regras completas; não execute esse arquivo inteiro
contra um EAP já ligado. Para usar seu perfil de startup, ele precisa ser aplicado
ao XML final e não pode ser seguido por um editor light que reverta essas opções.

Os editores XML exigem EAP parado, aceitam `--dry-run`, criam backup e
preservam proprietário/grupo/permissões POSIX. Aplicações repetidas sem mudanças
não regravam o XML. O editor completo e o light são independentes e precisam ter
suas regras mantidas separadamente. Nenhum deles cria `.dodeploy` ou limpa usuários.
A validação XML não substitui a validação do modelo do EAP e a homologação real.

```bash
bash container/apply-hardening-xml-light.sh --dry-run /caminho/standalone.xml
bash container/apply-hardening-xml-light.sh /caminho/standalone.xml
```

Para aplicar **somente o deploy no boot, sem varreduras posteriores**, com o EAP parado:

```bash
bash container/apply-hardening-xml-disable-auto-deploy.sh --dry-run /caminho/standalone.xml
bash container/apply-hardening-xml-disable-auto-deploy.sh /caminho/standalone.xml
```

Essa ferramenta mantém backup, permissões e suporte a reaplicação sem mudanças,
com os mesmos requisitos de Bash/JDK completo e edição offline dos outros editores.
A serialização pode alterar a formatação do XML, mas somente os cinco atributos
de deployment são modificados no modelo. O entrypoint continua usando o perfil
light; a criação desta ferramenta não troca automaticamente o perfil da imagem.
Essa versão foi validada offline com JDK 8 e UID arbitrário, incluindo múltiplos
scanners, ausência de scanner, backup e reaplicação sem mudanças. A comparação
do modelo XML completo confirmou que somente os atributos de scanner foram alterados.
Os pacotes devem estar completos antes de iniciar o servidor. Pacotes e marcadores
adicionados depois aguardam a próxima inicialização; `scan-interval=0` não define
um timeout de deploy e não bloqueia outras formas de deploy autorizadas.

## Testes

### Teste local usando o ZIP de source

Para testar sem acesso ELS, coloque `jboss-eap-7.4.0.zip` em `source/` e execute:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ./tests/Test-FromZip.ps1
```

A liberação de scripts acima vale somente para esse processo PowerShell. O teste
constrói a base `eaphard-local-base:7.4.0` com `tests/Dockerfile.local`, usando o ZIP
e a base pública Java 8. Depois executa o **mesmo Dockerfile de entrega** com
`EAP_IMAGE=eaphard-local-base:7.4.0` e `EAP_VERSION=7.4.0` como argumentos locais,
produzindo `eaphard-local:7.4.0`. O arquivo Dockerfile e os padrões de produção
continuam usando o registry EAP ELS; nenhum ajuste é feito no `.env` do cliente.

O teste cobre o usuário padrão e UID arbitrário `1000789000:0`, com XML final
montado somente leitura no segundo cenário. Cria um WAR/JSP temporário, verifica
boot, versão Java/EAP, permissões, XML efetivo, deploy, cabeçalhos de identificação
do Undertow, healthcheck e encerramento ordenado confirmado por `WFLYSRV0050`.
Também copia um WAR sem marcador, confirma que não foi implantado e verifica
o deploy somente após criar `.dodeploy`. Um cabeçalho `X-Powered-By: JSP/2.3`
gerado pelo JSP pode permanecer: o perfil light remove referências aos filtros
padrão, sem reescrever os cabeçalhos da aplicação.

Os arquivos ZIP não entram no contexto de build de produção. O Dockerfile local
tem seu próprio `.dockerignore`. ZIPs e resultados locais não devem ser versionados.
Ao concluir ambos os cenários, o script grava `test-results/from-zip.json` com
o SHA-256 do ZIP e o resultado; esse hash identifica o arquivo fornecido e não
comprova sua origem oficial. As imagens locais são mantidas para novos testes.

O ZIP disponível é **EAP 7.4.0**, enquanto a produção está configurada para
**7.4.26**. O resultado local não homologa essa atualização nem as particularidades
da imagem OpenShift oficial. As aplicações reais e o cluster ainda precisam de
homologação própria.

### Preparação sem iniciar o EAP

Preparação do XML, sem iniciar EAP:

```bash
bash tests/Test-Entrypoint.sh
```

Esse teste exige Bash e JDK e usa diretórios temporários. Executa o editor real,
mas um lançador simulado, cobrindo seleção da configuração final, volume/link
somente leitura, arquivos auxiliares, passagem de argumentos, UID arbitrário e
recusa de XML inválido/ausente. Não valida boot ou deploy do EAP.

Depois de obter acesso à base e construir a imagem:

```powershell
./tests/Test-Image.ps1 -Image eaphard:7.4.26 -ExpectedVersion 7.4.26
```

O teste de integração cria uma imagem e contêiner temporários com WAR/JSP e
verifica Java 8, versão, UID, permissões, XML efetivo com perfil light, healthcheck
e encerramento. Preserva a imagem original e remove somente os recursos Docker
criados pela execução. Não homologa JDBC, EJB/JMS ou os fluxos das aplicações reais.

## Validação em 08/12/2026

Os testes de preparação passaram em contêiner Java 8 público com UID arbitrário
1000789000, sem capabilities e sem rede. XML inválido ou ausente impediu o lançador;
ConfigMap simulado e arquivos relativos foram copiados antes do hardening, sem
alterar a origem. Testes anteriores dos editores também verificaram backups,
idempotência, XML inválido/entidades externas e preservação dos recursos de aplicação.

O ZIP `source/jboss-eap-7.4.0.zip` permitiu construir uma base local e executar
o EAP real com Java 8, incluindo deploy do WAR/JSP de teste e XML externo somente
leitura. O fluxo de teste local está em `tests/Test-FromZip.ps1`.
Os dois cenários passaram: UID 185 e UID arbitrário 1000789000 com XML final
readonly. Foi confirmado que o WAR sem marcador não era implantado e passou a
responder após `.dodeploy`; healthcheck, preservação do XML original e parada
ordenada (`WFLYSRV0050`) também passaram. Resultado em `test-results/from-zip.json`.

A imagem EAP 7.4.26 ELS do FROM exige acesso que ainda não foi disponibilizado
neste ambiente. O teste com o ZIP 7.4.0 não homologa a imagem oficial 7.4.26,
as aplicações reais nem a execução no cluster OpenShift.

## Fontes

- [Imagens oficiais e requisitos ELS](https://access.redhat.com/kb/7134413)
- [Segurança do EAP 7.4](https://docs.redhat.com/en/documentation/red_hat_jboss_enterprise_application_platform/7.4/html-single/how_to_configure_server_security/index)
- [UID arbitrário no OpenShift](https://docs.redhat.com/en/documentation/openshift_container_platform/4.11/html/images/creating-images)
