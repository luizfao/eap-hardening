# syntax=docker/dockerfile:1
# A base já contém o EAP com Java 8; não são necessários arquivos ZIP.
# A imagem ELS exige autenticação no registry e assinatura com acesso ao produto.
ARG EAP_IMAGE=registry.redhat.io/jboss-eap-7/eap74-els-openjdk8-openshift-rhel8:latest
ARG APP_BUILD_IMAGE=registry.access.redhat.com/ubi8/openjdk-8:latest

# Compila a aplicação de exemplo separadamente; Maven e fontes não chegam à imagem final.
FROM ${APP_BUILD_IMAGE} AS application-build
USER 185
WORKDIR /tmp/src
COPY --chown=185:0 applications/eap7-getting-started/ /tmp/src/
RUN mvn -B -Popenshift -DskipTests package \
    && test -s /tmp/src/target/ROOT.war

FROM ${EAP_IMAGE} AS configure

USER 0
ARG EAP_VERSION=7.4.26
ENV JBOSS_HOME=/opt/eap

COPY container/install.sh /tmp/install.sh
RUN bash /tmp/install.sh

FROM ${EAP_IMAGE} AS runtime
USER 0
ARG EAP_VERSION=7.4.26
LABEL org.opencontainers.image.title="JBoss EAP 7 - hardening" \
      org.opencontainers.image.version="${EAP_VERSION}"
ENV JBOSS_HOME=/opt/eap \
    HOME=/home/jboss
COPY --from=configure --chown=0:0 /opt/eap/ /opt/eap/
COPY --chown=0:0 container/entrypoint.sh container/healthcheck.sh /usr/local/bin/
COPY --chown=0:0 container/apply-hardening-xml.sh /usr/local/bin/
COPY --chown=0:0 container/apply-hardening-xml-light.sh /usr/local/bin/
COPY --chown=0:0 container/apply-hardening-xml-disable-auto-deploy.sh /usr/local/bin/
COPY --chown=0:0 deployments/ /opt/eap/standalone/deployments/
COPY --from=application-build --chown=0:0 /tmp/src/target/ROOT.war /opt/eap/standalone/deployments/ROOT.war
# Autoriza o deploy apenas dos arquivos incluídos nesta imagem, respeitando .skipdeploy.
# Arquivos adicionados depois da inicialização precisam de um .dodeploy explícito.
RUN for archive in /opt/eap/standalone/deployments/*.war \
                   /opt/eap/standalone/deployments/*.ear \
                   /opt/eap/standalone/deployments/*.jar \
                   /opt/eap/standalone/deployments/*.rar; do \
        if [ -f "$archive" ] && [ ! -e "${archive}.skipdeploy" ]; then \
            touch "${archive}.dodeploy"; \
        fi; \
    done \
    && chmod -R go-w /opt/eap \
    && chgrp -R 0 /opt/eap/standalone/configuration \
                     /opt/eap/standalone/data \
                     /opt/eap/standalone/log \
                     /opt/eap/standalone/tmp \
                     /opt/eap/standalone/deployments \
    && chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh \
                  /usr/local/bin/apply-hardening-xml.sh \
                  /usr/local/bin/apply-hardening-xml-light.sh \
                  /usr/local/bin/apply-hardening-xml-disable-auto-deploy.sh \
    && chmod 0750 /opt/eap/standalone/configuration \
                  /opt/eap/standalone/data /opt/eap/standalone/log \
                  /opt/eap/standalone/tmp /opt/eap/standalone/deployments \
    && chmod -R g=u /opt/eap/standalone/configuration \
                     /opt/eap/standalone/data \
                     /opt/eap/standalone/log \
                     /opt/eap/standalone/tmp \
                     /opt/eap/standalone/deployments
WORKDIR /opt/eap
# Padrão local sem root; o OpenShift atribui o UID conforme a SCC do projeto.
USER 185
EXPOSE 8080
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=30s --timeout=15s --start-period=120s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
# O builder do OpenShift converte CMD [] em /bin/sh -c null. O marcador "--" é
# consumido pelo entrypoint e mantém EAP_SERVER_CONFIG/EAP_CONFIG_SOURCE funcionais.
CMD ["--"]
