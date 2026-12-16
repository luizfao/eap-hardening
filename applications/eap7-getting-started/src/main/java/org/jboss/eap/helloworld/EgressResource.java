package org.jboss.eap.helloworld;

import java.util.List;
import java.util.Map;

import javax.enterprise.context.ApplicationScoped;
import javax.inject.Inject;
import javax.ws.rs.GET;
import javax.ws.rs.POST;
import javax.ws.rs.Path;
import javax.ws.rs.Produces;
import javax.ws.rs.core.MediaType;

/**
 * Consulta e dispara as conexões de saída de teste (ver {@link EgressTeste}).
 * Só acessa os destinos de EGRESS_TEST_TARGETS: não há destino informado pela requisição.
 */
@ApplicationScoped
@Path("/egress")
@Produces(MediaType.APPLICATION_JSON)
public class EgressResource {

    @Inject
    EgressTeste teste;

    /** Configuração e último resultado de cada destino. */
    @GET
    public Map<String, Object> estado() {
        return teste.resumo();
    }

    /** Executa uma rodada agora (fora do intervalo) e devolve os resultados. */
    @POST
    @Path("/rodada")
    public List<Map<String, Object>> rodada() {
        return teste.rodada();
    }
}
