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

