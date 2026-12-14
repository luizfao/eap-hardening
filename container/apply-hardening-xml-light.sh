#!/usr/bin/env bash
set -euo pipefail
umask 0077

# Versão limitada: scanner, bindings administrativos sem uso, referências Undertow
# e, quando solicitado, descoberta DNS do JGroups para OpenShift. Exige JDK 8.
dry_run=false
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    echo "Uso: bash $0 [--dry-run] [caminho/standalone-full.xml]"
    echo 'Execute com o EAP parado. O modo --dry-run não grava alterações.'
    exit 0
fi
if [[ ${1:-} == --dry-run ]]; then dry_run=true; shift; fi
if (( $# > 1 )); then echo 'Informe somente um arquivo XML.' >&2; exit 1; fi
xml=${1:-${JBOSS_HOME:-/opt/eap}/standalone/configuration/standalone-full.xml}
[[ -f "$xml" && ! -L "$xml" ]] || { echo 'Informe um arquivo XML regular, sem link simbólico.' >&2; exit 1; }

# A detecção é limitada aos processos visíveis; o operador deve parar o servidor.
if [[ $dry_run == false ]]; then
    for process in /proc/[0-9]*/cmdline; do
        [[ -r "$process" ]] || continue
        command_line=$(tr '\000' ' ' < "$process" 2>/dev/null || true)
        case "$command_line" in
            *org.jboss.as.standalone*|*org.jboss.as.server*)
                echo 'Há um processo EAP visível. Pare o servidor antes de alterar o XML.' >&2
                exit 1 ;;
        esac
    done
fi

java_bin=java
javac_bin=javac
if [[ -n ${JAVA_HOME:-} ]]; then
    java_bin="$JAVA_HOME/bin/java"
    javac_bin="$JAVA_HOME/bin/javac"
fi
command -v "$java_bin" >/dev/null && command -v "$javac_bin" >/dev/null || {
    echo 'É necessário um JDK 8 completo com java e javac disponíveis.' >&2; exit 1;
}
work=$(mktemp -d "${TMPDIR:-/tmp}/eap-hardening-xml.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

# O editor usa o parser XML do Java, respeitando namespaces e bloqueando entidades externas.
cat > "$work/EapHardeningXmlLight.java" <<'JAVA'
import java.io.*;
import java.nio.file.*;
import java.nio.file.attribute.*;
import java.util.*;
import javax.xml.XMLConstants;
import javax.xml.parsers.*;
import javax.xml.transform.*;
import javax.xml.transform.dom.DOMSource;
import javax.xml.transform.stream.StreamResult;
import javax.xml.xpath.*;
import org.w3c.dom.*;

public class EapHardeningXmlLight {
    private static boolean changed;
    private static final XPath XPATH = XPathFactory.newInstance().newXPath();
    private static final String SERVER = "/*[local-name()='server']";
    private static final String PROFILE = SERVER + "/*[local-name()='profile']";

    private static Document parse(byte[] bytes) throws Exception {
        DocumentBuilderFactory factory = DocumentBuilderFactory.newInstance();
        factory.setNamespaceAware(true);
        factory.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
        factory.setFeature("http://apache.org/xml/features/disallow-doctype-decl", true);
        factory.setFeature("http://xml.org/sax/features/external-general-entities", false);
        factory.setFeature("http://xml.org/sax/features/external-parameter-entities", false);
        factory.setAttribute(XMLConstants.ACCESS_EXTERNAL_DTD, "");
        factory.setAttribute(XMLConstants.ACCESS_EXTERNAL_SCHEMA, "");
        factory.setXIncludeAware(false);
        factory.setExpandEntityReferences(false);
        return factory.newDocumentBuilder().parse(new ByteArrayInputStream(bytes));
    }

    private static NodeList nodes(Node context, String path) throws Exception {
        return (NodeList) XPATH.evaluate(path, context, XPathConstants.NODESET);
    }

    private static Element one(Document doc, String path, String description) throws Exception {
        NodeList found = nodes(doc, path);
        if (found.getLength() != 1) {
            throw new IOException("Esperado exatamente um recurso: " + description);
        }
        return (Element) found.item(0);
    }

    private static void attribute(Element element, String name, String value) {
        if (!value.equals(element.getAttribute(name))) {
            element.setAttribute(name, value);
            changed = true;
        }
    }

    private static void remove(Document doc, String path) throws Exception {
        NodeList found = nodes(doc, path);
        for (int index = found.getLength() - 1; index >= 0; index--) {
            Node node = found.item(index);
            node.getParentNode().removeChild(node);
            changed = true;
        }
    }

    private static void property(Document doc, Element protocol, String name, String value) throws Exception {
        NodeList found = nodes(protocol, "./*[local-name()='property' and @name='" + name + "']");
        Element property;
        if (found.getLength() == 0) {
            property = doc.createElementNS(protocol.getNamespaceURI(), "property");
            property.setAttribute("name", name);
            protocol.appendChild(property);
            changed = true;
        } else if (found.getLength() == 1) {
            property = (Element) found.item(0);
        } else {
            throw new IOException("Propriedade JGroups duplicada: " + name);
        }
        if (!value.equals(property.getTextContent())) {
            property.setTextContent(value);
            changed = true;
        }
    }

    private static void configureDnsPing(Document doc, String dnsQuery) throws Exception {
        if (dnsQuery.isEmpty()) return;
        if (dnsQuery.length() > 253
                || !dnsQuery.matches("(?i)[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?")) {
            throw new IOException("EAP_JGROUPS_DNS_QUERY não é um nome DNS válido.");
        }

        String jgroups = PROFILE
                + "/*[local-name()='subsystem' and starts-with(namespace-uri(), 'urn:jboss:domain:jgroups:')]";
        Element channel = one(doc, jgroups
                + "/*[local-name()='channels']/*[local-name()='channel' and @name=../@default]",
                "canal JGroups default");
        String stackName = channel.getAttribute("stack");
        Element stack = one(doc, jgroups
                + "/*[local-name()='stacks']/*[local-name()='stack' and @name='" + stackName + "']",
                "stack JGroups do canal default");

        Element discovery = null;
        NodeList protocols = nodes(doc, jgroups
                + "/*[local-name()='stacks']/*[local-name()='stack' and @name='" + stackName + "']"
                + "/*[local-name()='protocol']");
        for (int index = 0; index < protocols.getLength(); index++) {
            Element candidate = (Element) protocols.item(index);
            String type = candidate.getAttribute("type");
            String upper = type.toUpperCase(Locale.ROOT);
            if (upper.contains("PING") || "TCPGOSSIP".equals(upper)) {
                if (!"dns.DNS_PING".equals(type)) {
                    throw new IOException("A stack JGroups já possui outro protocolo de descoberta: " + type);
                }
                discovery = candidate;
            }
        }
        if (discovery == null) {
            discovery = doc.createElementNS(stack.getNamespaceURI(), "protocol");
            discovery.setAttribute("type", "dns.DNS_PING");
            Node transport = nodes(stack, "./*[local-name()='transport']").item(0);
            if (transport == null) throw new IOException("A stack JGroups não possui transport.");
            stack.insertBefore(discovery, transport.getNextSibling());
            changed = true;
        }
        property(doc, discovery, "dns_query", dnsQuery);
        property(doc, discovery, "async_discovery_use_separate_thread_per_request", "true");
    }

    // Uma interface administrativa mantida pode depender desses bindings.
    // Referências dinâmicas são tratadas de forma conservadora, sem presumir seu valor.
    private static void removeUnusedManagementBindings(Document doc) throws Exception {
        NodeList bindings = nodes(doc, SERVER
                + "/*[local-name()='socket-binding-group' and @name='standard-sockets']"
                + "/*[local-name()='socket-binding' and (@name='management-http' or @name='management-https')]");
        NodeList elements = nodes(doc, "//*");
        for (int i = bindings.getLength() - 1; i >= 0; i--) {
            Element binding = (Element) bindings.item(i);
            String name = binding.getAttribute("name");
            boolean referenced = false;
            for (int j = 0; j < elements.getLength() && !referenced; j++) {
                Element element = (Element) elements.item(j);
                NamedNodeMap attributes = element.getAttributes();
                for (int k = 0; k < attributes.getLength(); k++) {
                    Node attr = attributes.item(k);
                    String attrName = attr.getLocalName() == null ? attr.getNodeName() : attr.getLocalName();
                    if (element == binding && "name".equals(attrName)) continue;
                    String value = attr.getNodeValue();
                    boolean socketReference = "socket-binding".equals(attrName)
                            || attrName.endsWith("-socket-binding")
                            || "socket-binding-ref".equals(attrName)
                            || attrName.endsWith("-socket-binding-ref")
                            || ("socket-binding".equals(element.getLocalName())
                                && ("http".equals(attrName) || "https".equals(attrName) || "native".equals(attrName)));
                    if (name.equals(value) || (socketReference && value.contains("${"))) {
                        referenced = true;
                        break;
                    }
                }
            }
            if (referenced) {
                System.out.println("Binding preservado por referência existente ou dinâmica: " + name);
            } else {
                binding.getParentNode().removeChild(binding);
                changed = true;
            }
        }
    }

    // Mantém proprietário, grupo e permissões POSIX; falha antes da troca se não for possível.
    private static void permissions(Path path, PosixFileAttributes original) throws IOException {
        PosixFileAttributeView view = Files.getFileAttributeView(path, PosixFileAttributeView.class);
        PosixFileAttributes current = view.readAttributes();
        if (!current.owner().equals(original.owner())) view.setOwner(original.owner());
        if (!current.group().equals(original.group())) view.setGroup(original.group());
        view.setPermissions(original.permissions());
    }

    private static void run(String[] args) throws Exception {
        Path source = Paths.get(args[0]).toAbsolutePath().normalize();
        boolean dryRun = Boolean.parseBoolean(args[1]);
        if (Files.isSymbolicLink(source) || !Files.isRegularFile(source)) {
            throw new IOException("O XML deve ser um arquivo regular, sem link simbólico.");
        }
        byte[] original = Files.readAllBytes(source);
        Document doc = parse(original);
        Element root = doc.getDocumentElement();
        if (!"server".equals(root.getLocalName()) || root.getNamespaceURI() == null
                || !root.getNamespaceURI().startsWith("urn:jboss:domain:")) {
            throw new IOException("Use um XML standalone do EAP; domain.xml e host.xml não são aceitos.");
        }
        one(doc, PROFILE, "profile standalone");
        configureDnsPing(doc, args[2]);
        Element scanner = one(doc, PROFILE
                + "/*[local-name()='subsystem' and starts-with(namespace-uri(), 'urn:jboss:domain:deployment-scanner:')]"
                + "/*[local-name()='deployment-scanner' and (@name='default' or not(@name))]", "scanner default");
        attribute(scanner, "auto-deploy-zipped", "false");
        attribute(scanner, "auto-deploy-exploded", "false");
        attribute(scanner, "auto-deploy-xml", "false");
        attribute(scanner, "scan-enabled", "true");

        removeUnusedManagementBindings(doc);

        String host = PROFILE + "/*[local-name()='subsystem' and starts-with(namespace-uri(), 'urn:jboss:domain:undertow:')]"
                + "/*[local-name()='server' and @name='default-server']/*[local-name()='host' and @name='default-host']";
        remove(doc, host + "/*[local-name()='location' and @name='/' and @handler='welcome-content']");
        remove(doc, host + "/*[local-name()='filter-ref' and (@name='server-header' or @name='x-powered-by-header')]");
        if (!changed) {
            System.out.println("Nenhuma alteração necessária: o XML já contém estas regras.");
            return;
        }
        if (dryRun) {
            System.out.println("Há alterações a aplicar no XML final.");
            System.out.println("Simulação concluída; o XML original e os backups não foram alterados.");
            return;
        }

        TransformerFactory transformers = TransformerFactory.newInstance();
        transformers.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
        transformers.setAttribute(XMLConstants.ACCESS_EXTERNAL_DTD, "");
        transformers.setAttribute(XMLConstants.ACCESS_EXTERNAL_STYLESHEET, "");
        Transformer transformer = transformers.newTransformer();
        transformer.setOutputProperty(OutputKeys.ENCODING, "UTF-8");
        transformer.setOutputProperty(OutputKeys.INDENT, "no");
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        transformer.transform(new DOMSource(doc), new StreamResult(output));
        byte[] updated = output.toByteArray();
        parse(updated); // Confere a estrutura XML antes de tocar no arquivo original.

        PosixFileAttributes attributes = Files.readAttributes(source, PosixFileAttributes.class);
        Path temporary = Files.createTempFile(source.getParent(), ".eap-hardening-", ".xml");
        Path backup = null;
        try {
            Files.write(temporary, updated);
            permissions(temporary, attributes);
            backup = Files.createTempFile(source.getParent(), source.getFileName() + ".bak.", ".xml");
            Files.copy(source, backup, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.COPY_ATTRIBUTES);
            permissions(backup, attributes);
            if (!Arrays.equals(original, Files.readAllBytes(source))) {
                throw new IOException("O XML mudou durante a execução; nenhuma substituição foi feita.");
            }
            Files.move(temporary, source, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            System.out.println("Hardening aplicado: " + source);
            System.out.println("Backup: " + backup);
        } finally {
            Files.deleteIfExists(temporary);
        }
    }

    public static void main(String[] args) {
        try { run(args); }
        catch (Exception error) {
            System.err.println("Falha ao aplicar hardening: " + error.getMessage());
            System.exit(1);
        }
    }
}
JAVA

"$javac_bin" -encoding UTF-8 -d "$work" "$work/EapHardeningXmlLight.java"
"$java_bin" -cp "$work" EapHardeningXmlLight "$xml" "$dry_run" "${EAP_JGROUPS_DNS_QUERY:-}"
