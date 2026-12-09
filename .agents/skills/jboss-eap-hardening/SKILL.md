---
name: jboss-eap-hardening
description: Criar ou revisar imagens e configurações do JBoss EAP 7 com hardening leve, preservando compatibilidade das aplicações Java EE e identificando impactos operacionais.
---

# JBoss EAP com hardening leve

Identifique a versão do EAP, atualização cumulativa, Java e perfil standalone/domain. Consulte fontes Red Hat para versões e requisitos atuais; não trate uma tag latest como evidência de patch aplicado. Use distribuições oficiais licenciadas, sem substituir EAP por WildFly. Nunca coloque credenciais Red Hat na imagem.

Para imagens novas, prefira instalação reproduzível com versão explícita e validação da atualização. ZIPs comerciais devem ser fornecidos pelo usuário com checksums oficiais; patches ELS exigem assinatura apropriada. Separe instalação e ferramentas de build da imagem final quando útil.

No perfil leve:

- Execute sem root, mantenha binários sem permissão de escrita pelo processo e libere escrita somente nos diretórios operacionais necessários.
- O fluxo padrão atual aplica o perfil light no entrypoint, depois de receber o XML definitivo da esteira. Copie a configuração e arquivos relativos para uma área gravável antes de editar e iniciar o EAP; preserve volumes/ConfigMaps de origem. Não volte a aplicar o perfil completo no build sem solicitação: light preserva interfaces administrativas, JMX e health/metrics.
- No perfil com CLI operacional, restrinja administração a loopback do contêiner e não publique sua porta. Se o usuário solicitar desabilitar a administração desnecessária às aplicações, remova as interfaces administrativas HTTP/nativa e o conector JMX remoto. Preserve o JMX local e o remoting de aplicações. Adapte o healthcheck para não depender da CLI conectada e documente que mudanças de configuração passam pelo build ou modo embedded com o servidor parado.
- Não embuta usuários, senhas ou chaves. Não habilite administração remota, debug ou agentes extras implicitamente.
- No perfil completo, ao remover a interface administrativa HTTP do EAP 7.4, trate antes os subsistemas `health` e `metrics`, que dependem da capability `org.wildfly.management.http.extensible`. Eles são removidos junto com os acessos administrativos nesse perfil; documente a perda de `/health` e `/metrics` do servidor e o impacto nas sondas/coleta. Não remova implementações MicroProfile ou outros subsistemas de aplicação sem avaliar suas dependências.
- Desabilite o console web, o conteúdo de boas-vindas e identificação do servidor quando presentes. Não aplique cabeçalhos CSP/HSTS, mudanças de cookies ou bloqueios de métodos indiscriminadamente: podem afetar aplicações.
- Preserve subsistemas, security realms/domains, JNDI, EJB, JMS e mecanismos de autenticação existentes. Prefira standalone-full para aplicações Java EE que precisem de mensageria; clustering demanda análise específica.
- Não troque Java, migre autenticação para Elytron, imponha RBAC novo ou remova módulos de uma aplicação existente sem avaliar compatibilidade.
- Termine TLS em proxy confiável ou configure certificados reais no EAP, conforme a arquitetura. Não apresente HTTP ou certificado de desenvolvimento como transporte seguro.
- Use configurações de runtime como no-new-privileges e remoção de capabilities, preservando escrita e recursos necessários. Documente dados que exigem persistência.

Valide o build e a inicialização quando houver Docker e artefatos disponíveis. Confirme patch, usuário, ausência de endpoints administrativos ou bind em loopback conforme o perfil escolhido, deploy de WAR de teste e encerramento. Um healthcheck do servidor ou do listener HTTP não prova saúde da aplicação. Não declare compatibilidade sem testar o artefato real. Quando faltarem engine, licença ou binários, entregue arquivos e comandos de verificação, deixando a limitação explícita.

Fontes:
- https://access.redhat.com/articles/2332721 (cronograma EAP 7)
- https://access.redhat.com/kb/7134413 (acesso ELS e imagens)
- https://access.redhat.com/articles/2026253 (Java e sistemas suportados)
- https://docs.redhat.com/en/documentation/red_hat_jboss_enterprise_application_platform/7.4/html-single/how_to_configure_server_security/index
- https://docs.redhat.com/en/documentation/red_hat_jboss_enterprise_application_platform/7.4/html/patching_and_upgrading_guide/assembly-patching-jboss-eap_default
