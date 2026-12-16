# Aplicação de exemplo EAP 7

Cópia do projeto público
[`jboss-eap-up-and-running/eap7-getting-started`](https://github.com/jboss-eap-up-and-running/eap7-getting-started),
commit `af6c539b74d9a031fd1a85e8739fa29f878be31c` de 2023-03-01.

O código original está sob Apache License 2.0, preservada em `LICENSE`. O arquivo
`README.upstream.adoc` também foi preservado, mas suas instruções usam Helm e não
fazem parte do fluxo deste repositório.

## Build usado neste projeto

O `Dockerfile` raiz compila esta aplicação em um estágio separado, usando Java 8 e
Maven. O perfil Maven `openshift` gera `target/ROOT.war`; somente esse WAR é copiado
para a imagem final do JBoss EAP.

Não é necessário executar Maven localmente. O build binário do OpenShift recebe os
fontes junto com o restante do contexto:

```bash
oc -n eap-hardening start-build eaphard --from-dir=. --follow --wait
```

Depois do rollout, a página fica na raiz da Route e os endpoints de demonstração em:

```text
GET /services/javadetails
GET /services/openshiftconfig
GET /services/serverconfig
GET /services/serverconfig/{name}
```

`/services/serverconfig` retorna as propriedades da JVM e existe somente para fins
didáticos. Não use esta aplicação como referência de exposição de dados em produção.

## Conexões de saída de teste

Para testar o `caixa/novo/descobre_egress.sh`, a aplicação pode abrir conexões de saída
periodicamente (`EgressTeste.java`). Isso fica **desligado** enquanto a variável
`EGRESS_TEST_TARGETS` não estiver definida; a imagem continua a mesma.

| Variável | Padrão | Uso |
|---|---|---|
| `EGRESS_TEST_TARGETS` | vazia (desligado) | destinos separados por espaço ou vírgula |
| `EGRESS_TEST_INTERVAL` | `60` | segundos entre rodadas; `0` só executa sob demanda |
| `EGRESS_TEST_TIMEOUT` | `5` | timeout de conexão e leitura das rodadas (s) |
| `EGRESS_TEST_HOLD_TIMEOUT` | `120` | timeout de conexão dos `hold://` (s) |

Tipos de destino:

| Destino | O que faz | Onde aparece no `descobre_egress.sh` |
|---|---|---|
| `tcp://host:porta` | abre e fecha uma conexão a cada rodada | log de ACL (liberada ou negada) |
| `udp://host:porta` | envia um datagrama; na porta 53, uma consulta DNS real | log de ACL |
| `http://...`, `https://...` | faz um GET | log de ACL |
| `hold://host:porta` | mantém uma conexão aberta e reconecta quando cai | foto: aberta ou SYN_SENT (bloqueada) |

O timeout longo do `hold://` é proposital: uma conexão que a policy descarta fica em
`SYN_SENT` por até 120 s, tempo suficiente para a foto do `/proc/net/tcp` capturá-la.

Cenário sugerido para o laboratório, cobrindo os casos do relatório:

```bash
oc -n eap-hardening set env deployment/eaphard EGRESS_TEST_TARGETS='
  https://example.com/
  tcp://1.1.1.1:443
  udp://8.8.8.8:53
  tcp://kubernetes.default.svc:443
  hold://1.1.1.1:80
  hold://kubernetes.default.svc:443'
```

| Destino | Resultado esperado no relatório |
|---|---|
| `https://example.com/`, `tcp://1.1.1.1:443`, `udp://8.8.8.8:53` | "Fora do cluster", liberada; entram na proposta de regra 4 |
| `tcp://kubernetes.default.svc:443` | negada no IP de um master, porta 6443 (a policy avalia depois do DNAT); seção "Nós" |
| `hold://1.1.1.1:80` | aberta em "Fora do cluster" (pode faltar na foto: o destino fecha a conexão ociosa e o teste reconecta) |
| `hold://kubernetes.default.svc:443` | SYN_SENT no IP do Service da API, seção "IP de Service"; dispara o ATENÇÃO |

Depois:

```bash
cd caixa/novo
./descobre_egress.sh liga lote.txt --confirma   # lote.txt contém eap-hardening
# esperar algumas rodadas (EGRESS_TEST_INTERVAL)
./descobre_egress.sh coleta lote.txt
./descobre_egress.sh desliga lote.txt --confirma
oc -n eap-hardening set env deployment/eaphard EGRESS_TEST_TARGETS-   # desliga o teste
```

Para acompanhar ou forçar uma rodada (útil para gerar tráfego logo depois do `liga`):

```bash
oc -n eap-hardening port-forward deploy/eaphard 8080:8080 &   # a imagem pode não ter curl
curl -s localhost:8080/services/egress
curl -s -X POST localhost:8080/services/egress/rodada
oc -n eap-hardening logs deploy/eaphard | grep egress-teste
```

Os endpoints só acessam os destinos de `EGRESS_TEST_TARGETS`; a requisição não escolhe
destino, para não virar um proxy aberto (SSRF).

