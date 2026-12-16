package org.jboss.eap.helloworld;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URL;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.logging.Level;
import java.util.logging.Logger;

import javax.annotation.PreDestroy;
import javax.enterprise.context.ApplicationScoped;
import javax.enterprise.context.Initialized;
import javax.enterprise.event.Observes;

/**
 * Gera conexões de saída de teste para validar caixa/novo/descobre_egress.sh.
 *
 * Fica desligado enquanto EGRESS_TEST_TARGETS não estiver definida. Destinos aceitos
 * (separados por vírgula ou espaço):
 *
 *   tcp://host:porta     abre e fecha uma conexão TCP a cada rodada (aparece no log de ACL)
 *   udp://host:porta     envia um datagrama; na porta 53, uma consulta DNS de verdade
 *   http://... https://  faz um GET
 *   hold://host:porta    mantém uma conexão TCP aberta e reconecta quando cai (aparece na
 *                        foto de /proc/net como ESTAB; se a policy bloquear, como SYN_SENT)
 *
 * EGRESS_TEST_INTERVAL      segundos entre rodadas (padrão 60; 0 só executa sob demanda)
 * EGRESS_TEST_TIMEOUT       timeout de conexão e leitura das rodadas, em segundos (padrão 5)
 * EGRESS_TEST_HOLD_TIMEOUT  timeout de conexão dos hold://, em segundos (padrão 120): longo
 *                           de propósito, para a conexão bloqueada ficar visível em SYN_SENT
 */
@ApplicationScoped
public class EgressTeste {

    private static final Logger LOG = Logger.getLogger(EgressTeste.class.getName());
    private static final long ESPERA_RECONEXAO_MS = 10_000;

    private final List<String> destinos = lista(System.getenv("EGRESS_TEST_TARGETS"));
    private final int intervalo = inteiro("EGRESS_TEST_INTERVAL", 60);
    private final int timeout = inteiro("EGRESS_TEST_TIMEOUT", 5);
    private final int timeoutHold = inteiro("EGRESS_TEST_HOLD_TIMEOUT", 120);

    private final Map<String, Map<String, Object>> estado = new ConcurrentHashMap<>();
    private final Map<String, Socket> socketsHold = new ConcurrentHashMap<>();
    private final AtomicInteger rodadas = new AtomicInteger();
    private volatile boolean parando;
    private ScheduledExecutorService agendador;
    private ExecutorService holds;

    void inicia(@Observes @Initialized(ApplicationScoped.class) Object evento) {
        if (destinos.isEmpty()) {
            LOG.info("Teste de egress desligado: EGRESS_TEST_TARGETS não definida.");
            return;
        }
        LOG.info("Teste de egress ligado: destinos=" + destinos + ", intervalo=" + intervalo + "s");
        agendador = Executors.newSingleThreadScheduledExecutor(r -> daemon(r, "egress-teste-rodada"));
        if (intervalo > 0) {
            agendador.scheduleWithFixedDelay(this::rodadaSegura, 5, intervalo, TimeUnit.SECONDS);
        }
        holds = Executors.newCachedThreadPool(r -> daemon(r, "egress-teste-hold"));
        for (String d : destinos) {
            if (d.startsWith("hold://")) {
                holds.submit(() -> mantem(d));
            }
        }
    }

    @PreDestroy
    void para() {
        parando = true;
        if (agendador != null) agendador.shutdownNow();
        if (holds != null) holds.shutdownNow();
        for (Socket s : socketsHold.values()) fecha(s);
    }

    /** Executa uma rodada com todos os destinos, exceto hold://, e devolve os resultados. */
    public synchronized List<Map<String, Object>> rodada() {
        rodadas.incrementAndGet();
        List<Map<String, Object>> resultados = new ArrayList<>();
        for (String d : destinos) {
            if (d.startsWith("hold://")) continue;
            long inicio = System.nanoTime();
            String status;
            String detalhe;
            try {
                detalhe = testa(d);
                status = "OK";
            } catch (Exception e) {
                status = "ERRO";
                detalhe = e.getClass().getSimpleName() + ": " + e.getMessage();
            }
            Map<String, Object> r = registro(d, status, detalhe);
            r.put("ms", (System.nanoTime() - inicio) / 1_000_000);
            estado.put(d, r);
            resultados.add(r);
            LOG.info("egress-teste " + status + " " + d + " (" + r.get("ms") + " ms): " + detalhe);
        }
        return resultados;
    }

    public Map<String, Object> resumo() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("ligado", !destinos.isEmpty());
        m.put("destinos", destinos);
        m.put("intervaloSegundos", intervalo);
        m.put("timeoutSegundos", timeout);
        m.put("timeoutHoldSegundos", timeoutHold);
        m.put("rodadas", rodadas.get());
        List<Map<String, Object>> st = new ArrayList<>();
        for (String d : destinos) {
            Map<String, Object> r = estado.get(d);
            st.add(r != null ? r : registro(d, "PENDENTE", "ainda não executado"));
        }
        m.put("estado", st);
        if (destinos.isEmpty()) {
            m.put("ajuda", "Defina EGRESS_TEST_TARGETS, ex.: "
                    + "oc set env deployment/eaphard EGRESS_TEST_TARGETS='https://example.com/ tcp://1.1.1.1:443'");
        }
        return m;
    }

    private void rodadaSegura() {
        try {
            rodada();
        } catch (RuntimeException e) {
            LOG.log(Level.WARNING, "egress-teste: falha inesperada na rodada", e);
        }
    }

    private String testa(String d) throws IOException {
        if (d.startsWith("http://") || d.startsWith("https://")) return http(d);
        if (d.startsWith("tcp://")) return tcp(d.substring(6));
        if (d.startsWith("udp://")) return udp(d.substring(6));
        throw new IllegalArgumentException("esquema não suportado (use tcp://, udp://, http://, https:// ou hold://)");
    }

    private String http(String url) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setConnectTimeout(timeout * 1000);
        c.setReadTimeout(timeout * 1000);
        c.setInstanceFollowRedirects(false);
        c.setRequestProperty("User-Agent", "eaphard-egress-teste");
        try {
            int codigo = c.getResponseCode();
            InputStream in = codigo >= 400 ? c.getErrorStream() : c.getInputStream();
            if (in != null) {
                try (InputStream i = in) {
                    byte[] buf = new byte[4096];
                    while (i.read(buf) != -1) { /* descarta o corpo */ }
                }
            }
            return "HTTP " + codigo;
        } finally {
            c.disconnect();
        }
    }

    private String tcp(String hostPorta) throws IOException {
        InetSocketAddress a = endereco(hostPorta);
        try (Socket s = new Socket()) {
            s.connect(a, timeout * 1000);
            return "conectado a " + s.getInetAddress().getHostAddress() + ":" + s.getPort()
                    + " a partir de " + s.getLocalAddress().getHostAddress() + ":" + s.getLocalPort();
        }
    }

    private String udp(String hostPorta) throws IOException {
        InetSocketAddress a = endereco(hostPorta);
        byte[] dados = a.getPort() == 53 ? consultaDns("example.com")
                : "eaphard-egress-teste".getBytes("US-ASCII");
        try (DatagramSocket s = new DatagramSocket()) {
            // Conectado para aparecer como "01" (com destino) em /proc/net/udp.
            s.connect(a);
            s.setSoTimeout(timeout * 1000);
            s.send(new DatagramPacket(dados, dados.length));
            byte[] buf = new byte[1500];
            DatagramPacket resp = new DatagramPacket(buf, buf.length);
            try {
                s.receive(resp);
                return "enviado " + dados.length + " bytes a " + a.getAddress().getHostAddress() + ":" + a.getPort()
                        + ", resposta de " + resp.getLength() + " bytes";
            } catch (java.net.SocketTimeoutException e) {
                // UDP não confirma entrega: sem resposta é o normal para um destino bloqueado.
                throw new IOException("enviado " + dados.length + " bytes a " + a.getAddress().getHostAddress()
                        + ":" + a.getPort() + ", sem resposta em " + timeout + "s");
            }
        }
    }

    /** Mantém uma conexão aberta até ela cair, e reconecta. Roda em thread própria. */
    private void mantem(String d) {
        String hostPorta = d.substring(7);
        while (!parando && !Thread.currentThread().isInterrupted()) {
            Socket s = new Socket();
            socketsHold.put(d, s);
            try {
                InetSocketAddress a = endereco(hostPorta);
                estado.put(d, registro(d, "CONECTANDO", "a " + a.getAddress().getHostAddress() + ":" + a.getPort()
                        + " (timeout " + timeoutHold + "s)"));
                s.connect(a, timeoutHold * 1000);
                String desc = s.getInetAddress().getHostAddress() + ":" + s.getPort() + " a partir de "
                        + s.getLocalAddress().getHostAddress() + ":" + s.getLocalPort();
                estado.put(d, registro(d, "CONECTADO", desc));
                LOG.info("egress-teste CONECTADO " + d + ": " + desc);
                s.setSoTimeout(0);
                InputStream in = s.getInputStream();
                byte[] buf = new byte[1024];
                while (in.read(buf) != -1) { /* só mantém a conexão */ }
                estado.put(d, registro(d, "FECHADO", "o destino fechou a conexão; reconectando"));
                LOG.info("egress-teste FECHADO " + d);
            } catch (IOException | RuntimeException e) {
                if (parando) break;
                String msg = e.getClass().getSimpleName() + ": " + e.getMessage();
                estado.put(d, registro(d, "ERRO", msg));
                LOG.info("egress-teste ERRO " + d + ": " + msg);
            } finally {
                fecha(s);
                socketsHold.remove(d, s);
            }
            try {
                Thread.sleep(ESPERA_RECONEXAO_MS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private static Map<String, Object> registro(String destino, String status, String detalhe) {
        Map<String, Object> r = new LinkedHashMap<>();
        r.put("destino", destino);
        r.put("status", status);
        r.put("detalhe", detalhe);
        r.put("quando", Instant.now().toString());
        return r;
    }

    private static InetSocketAddress endereco(String hostPorta) throws IOException {
        String hp = hostPorta.replaceAll("/.*$", "");
        int i = hp.lastIndexOf(':');
        if (i <= 0) throw new IllegalArgumentException("informe host:porta em " + hostPorta);
        String host = hp.substring(0, i).replaceAll("^\\[|\\]$", "");
        int porta = Integer.parseInt(hp.substring(i + 1));
        return new InetSocketAddress(InetAddress.getByName(host), porta);
    }

    /** Consulta DNS tipo A, classe IN, com recursão. */
    private static byte[] consultaDns(String nome) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        b.write(new byte[] {0x45, 0x67, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0});
        for (String parte : nome.split("\\.")) {
            byte[] p = parte.getBytes("US-ASCII");
            b.write(p.length);
            b.write(p);
        }
        b.write(new byte[] {0, 0, 1, 0, 1});
        return b.toByteArray();
    }

    private static Thread daemon(Runnable r, String nome) {
        Thread t = new Thread(r, nome);
        t.setDaemon(true);
        return t;
    }

    private static void fecha(Socket s) {
        try {
            s.close();
        } catch (IOException e) {
            // ignora
        }
    }

    private static List<String> lista(String v) {
        if (v == null || v.trim().isEmpty()) return Collections.emptyList();
        List<String> l = new ArrayList<>();
        for (String s : Arrays.asList(v.trim().split("[,\\s]+"))) {
            if (!s.isEmpty() && !l.contains(s)) l.add(s);
        }
        return Collections.unmodifiableList(l);
    }

    private static int inteiro(String var, int padrao) {
        String v = System.getenv(var);
        if (v == null || v.trim().isEmpty()) return padrao;
        try {
            return Math.max(0, Integer.parseInt(v.trim()));
        } catch (NumberFormatException e) {
            LOG.warning(var + "=" + v + " inválido; usando " + padrao);
            return padrao;
        }
    }
}
