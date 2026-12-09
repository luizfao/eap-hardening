param(
    [string]$Image = 'eaphard:7.4.26',
    [string]$ExpectedVersion = '7.4.26',
    [string]$RunAsUser = '',
    [string]$ConfigFile = '',
    [ValidateRange(30, 1800)][int]$TimeoutSeconds = 300
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($RunAsUser -and $RunAsUser -notmatch '^[1-9][0-9]*(:[0-9]+)?$') {
    throw 'RunAsUser deve informar um UID numérico sem root, com GID opcional.'
}
if ($ConfigFile) { $ConfigFile = (Resolve-Path -LiteralPath $ConfigFile).Path }

function Invoke-Docker {
    param([string[]]$DockerArguments)
    $output = & docker @DockerArguments
    if ($LASTEXITCODE -ne 0) {
        throw ('Falha no Docker: ' + ($DockerArguments -join ' '))
    }
    return $output
}

# A imagem base deve estar construída. O teste usa uma imagem e um contêiner próprios.
$null = Invoke-Docker @('info', '--format', '{{.OSType}}')
$null = Invoke-Docker @('image', 'inspect', $Image)
$testId = [guid]::NewGuid().ToString('N')
$containerName = 'eaphard-test-' + $testId
$testImage = 'eaphard-smoke:' + $testId
$testDirectory = Join-Path ([System.IO.Path]::GetTempPath()) $containerName
$null = New-Item -ItemType Directory -Path $testDirectory
$utf8 = [System.Text.UTF8Encoding]::new($false)
$containerCreated = $false
$imageCreated = $false

try {
    Add-Type -AssemblyName System.IO.Compression
    $warPath = Join-Path $testDirectory 'eaphard-smoke.war'
    $warStream = [System.IO.File]::Create($warPath)
    $archive = [System.IO.Compression.ZipArchive]::new($warStream, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry = $archive.CreateEntry('index.jsp')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), $utf8)
        try {
            $writer.Write('<%@ page contentType="text/plain; charset=UTF-8" %><% out.print("EAPHARD_SMOKE_OK|" + System.getProperty("java.version")); %>')
        } finally { $writer.Dispose() }
    } finally { $archive.Dispose(); $warStream.Dispose() }

    # O WAR de teste fica somente na imagem temporária; a imagem da aplicação é preservada.
    # O scanner exige o marcador explícito, pois o auto deployment está desabilitado.
    [System.IO.File]::WriteAllText((Join-Path $testDirectory 'eaphard-smoke.war.dodeploy'), '', $utf8)
    $testDockerfile = "ARG BASE_IMAGE=eaphard:7.4.26`nFROM `${BASE_IMAGE}`nCOPY --chown=185:0 eaphard-smoke.war eaphard-smoke.war.dodeploy /opt/eap/standalone/deployments/`n"
    [System.IO.File]::WriteAllText((Join-Path $testDirectory 'Dockerfile'), $testDockerfile, $utf8)
    $null = Invoke-Docker @('build', '--build-arg', "BASE_IMAGE=$Image", '-t', $testImage, $testDirectory)
    $imageCreated = $true
    $runArguments = @('run', '-d', '--init', '--name', $containerName,
        '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true',
        '-p', '127.0.0.1::8080')
    if ($RunAsUser) { $runArguments += @('--user', $RunAsUser) }
    if ($ConfigFile) {
        $runArguments += @('--mount', "type=bind,source=$ConfigFile,target=/pipeline/standalone.xml,readonly",
            '--env', 'EAP_CONFIG_SOURCE=/pipeline/standalone.xml')
    }
    $runArguments += $testImage
    $null = Invoke-Docker $runArguments
    $containerCreated = $true

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $ready = $false
    $lastProgress = [DateTime]::MinValue
    while ([DateTime]::UtcNow -lt $deadline) {
        $state = (Invoke-Docker @('inspect', '--format', '{{json .State}}', $containerName)) | ConvertFrom-Json
        if (-not $state.Running) { throw 'O contêiner encerrou antes de ficar saudável.' }
        if ($state.Health.Status -eq 'healthy') { $ready = $true; break }
        if (([DateTime]::UtcNow - $lastProgress).TotalSeconds -ge 15) {
            Write-Host ('Aguardando o EAP: ' + $state.Health.Status)
            $lastProgress = [DateTime]::UtcNow
        }
        Start-Sleep -Seconds 1
    }
    if (-not $ready) { throw 'O EAP não ficou saudável no prazo informado.' }

    $uid = (Invoke-Docker @('exec', $containerName, 'id', '-u')) -join ''
    $expectedUid = if ($RunAsUser) { ($RunAsUser -split ':')[0] } else { '185' }
    if ($uid.Trim() -ne $expectedUid) { throw ('UID de execução diferente do esperado: ' + $expectedUid) }
    $versionInfo = (Invoke-Docker @('exec', $containerName, 'bash', '-c', '/opt/eap/bin/standalone.sh --version 2>&1')) -join "`n"
    if ($versionInfo -notmatch ('JBoss EAP\s+' + [regex]::Escape($ExpectedVersion) + '(\s|\.|$)')) {
        throw 'A versão efetiva do EAP não corresponde à versão esperada.'
    }
    $null = Invoke-Docker @('exec', $containerName, 'bash', '-c',
        'test ! -w /opt/eap/jboss-modules.jar && test ! -w /opt/eap/modules && test -w /opt/eap/standalone/tmp && test -w /opt/eap/standalone/configuration')

    # Confere a cópia efetiva escolhida pelo entrypoint, depois do hardening light.
    $effectivePath = ((Invoke-Docker @('exec', $containerName, 'cat', '/opt/eap/standalone/tmp/hardening-config.path')) -join '').Trim()
    $configPath = Join-Path $testDirectory 'standalone-hardened.xml'
    $null = Invoke-Docker @('cp', "${containerName}:$effectivePath", $configPath)
    $sourcePath = Join-Path $testDirectory 'standalone-original.xml'
    if ($ConfigFile) {
        Copy-Item -LiteralPath $ConfigFile -Destination $sourcePath
    } else {
        $null = Invoke-Docker @('cp', "${containerName}:/opt/eap/standalone/configuration/standalone-full.xml", $sourcePath)
    }
    [xml]$originalConfiguration = Get-Content -Raw -LiteralPath $sourcePath
    [xml]$configuration = Get-Content -Raw -LiteralPath $configPath
    $scanners = $configuration.SelectNodes("//*[local-name()='subsystem' and contains(namespace-uri(), ':deployment-scanner:')]/*[local-name()='deployment-scanner']")
    if ($scanners.Count -ne 1) { throw 'Era esperado um único deployment scanner.' }
    $scanner = $scanners[0]
    foreach ($attribute in @('auto-deploy-zipped', 'auto-deploy-xml')) {
        if ($scanner.GetAttribute($attribute) -ne 'false') { throw ('Deploy automático habilitado: ' + $attribute) }
    }
    if ($scanner.HasAttribute('auto-deploy-exploded') -and $scanner.GetAttribute('auto-deploy-exploded') -ne 'false') {
        throw 'O deploy automático de aplicações descompactadas está habilitado.'
    }
    foreach ($xpath in @(
        "/*[local-name()='server']/*[local-name()='management']/*[local-name()='management-interfaces']/*",
        "//*[local-name()='subsystem']",
        "//*[local-name()='subsystem' and contains(namespace-uri(), ':jmx:')]/*[local-name()='remoting-connector']"
    )) {
        if ($configuration.SelectNodes($xpath).Count -ne $originalConfiguration.SelectNodes($xpath).Count) {
            throw 'O perfil light removeu recursos administrativos ou subsistemas da configuração original.'
        }
    }
    $pipelineMarker = 'XML final fornecido pela esteira de testes.'
    if ($ConfigFile -and $originalConfiguration.InnerXml.Contains($pipelineMarker) -and -not $configuration.InnerXml.Contains($pipelineMarker)) {
        throw 'A configuração efetiva não veio do XML final montado pela esteira.'
    }

    $ports = (Invoke-Docker @('inspect', '--format', '{{json .NetworkSettings.Ports}}', $containerName)) | ConvertFrom-Json
    $hostPort = $ports.'8080/tcp'[0].HostPort
    $probeUrl = "http://127.0.0.1:${hostPort}/eaphard-smoke/index.jsp"
    $deployed = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            $response = Invoke-WebRequest -UseBasicParsing -Uri $probeUrl -TimeoutSec 5
            if ($response.StatusCode -eq 200 -and $response.Content.Trim() -match '^EAPHARD_SMOKE_OK\|1\.8\.') {
                $deployed = $true; break
            }
        } catch { Write-Verbose $_ }
        Start-Sleep -Seconds 1
    }
    if (-not $deployed) { throw 'O JSP de teste não executou com Java 8.' }
    $responseHeaders = [pscustomobject]@{
        Server = $response.Headers['Server']
        XPoweredBy = $response.Headers['X-Powered-By']
        Status = $response.StatusCode
    }
    $responseHeaders | ConvertTo-Json | Out-File -LiteralPath (Join-Path $testDirectory 'http-headers.json') -Encoding utf8
    Write-Host ('Cabeçalhos observados: ' + ($responseHeaders | ConvertTo-Json -Compress))
    # O perfil remove os filtros de identificação do Undertow, preservando cabeçalhos da aplicação/JSP.
    if ($responseHeaders.Server -match 'JBoss-EAP|WildFly|Undertow' -or $responseHeaders.XPoweredBy -match 'JBoss-EAP|WildFly|Undertow') {
        throw 'A resposta ainda contém identificação padrão do servidor Undertow/EAP.'
    }

    # Confirma o comportamento real: copiar um WAR sem marcador não deve implantá-lo.
    $manualArchive = '/opt/eap/standalone/deployments/eaphard-manual.war'
    $null = Invoke-Docker @('cp', $warPath, "${containerName}:$manualArchive")
    $scanObserved = $false
    $manualDeadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $manualDeadline) {
        $scanLog = (Invoke-Docker @('logs', $containerName)) -join "`n"
        if ($scanLog -match 'Found eaphard-manual\.war in deployment directory') { $scanObserved = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $scanObserved) { throw 'O scanner não reconheceu o WAR sem marcador no prazo do teste.' }
    $null = Invoke-Docker @('exec', $containerName, 'test', '!', '-e', ($manualArchive + '.deployed'))
    $manualUrl = "http://127.0.0.1:${hostPort}/eaphard-manual/index.jsp"
    try {
        $null = Invoke-WebRequest -UseBasicParsing -Uri $manualUrl -TimeoutSec 5
        throw 'O WAR sem marcador foi implantado automaticamente.'
    } catch {
        if ($null -eq $_.Exception.Response -or [int]$_.Exception.Response.StatusCode -ne 404) { throw }
    }
    $null = Invoke-Docker @('exec', $containerName, 'touch', ($manualArchive + '.dodeploy'))
    $manualDeployed = $false
    $manualDeadline = [DateTime]::UtcNow.AddSeconds(60)
    while ([DateTime]::UtcNow -lt $manualDeadline) {
        try {
            $manualResponse = Invoke-WebRequest -UseBasicParsing -Uri $manualUrl -TimeoutSec 5
            if ($manualResponse.StatusCode -eq 200 -and $manualResponse.Content.Trim() -match '^EAPHARD_SMOKE_OK\|1\.8\.') {
                $manualDeployed = $true; break
            }
        } catch { Write-Verbose $_ }
        Start-Sleep -Seconds 1
    }
    if (-not $manualDeployed) { throw 'O WAR não foi implantado depois de criar o .dodeploy.' }
    Write-Host 'PASSOU: WAR sem marcador não foi implantado; .dodeploy autorizou o deploy.'

    # Simula uma falha de deploy somente no contêiner temporário.
    $marker = '/opt/eap/standalone/deployments/eaphard-test.failed'
    $null = Invoke-Docker @('exec', $containerName, 'touch', $marker)
    & docker exec $containerName /usr/local/bin/healthcheck.sh
    if ($LASTEXITCODE -eq 0) { throw 'O healthcheck não detectou o marcador de falha.' }
    $null = Invoke-Docker @('exec', $containerName, 'rm', '-f', $marker)
    $null = Invoke-Docker @('exec', $containerName, '/usr/local/bin/healthcheck.sh')

    $null = Invoke-Docker @('stop', '--time', '60', $containerName)
    $exitCode = (Invoke-Docker @('inspect', '--format', '{{.State.ExitCode}}', $containerName)) -join ''
    if ($exitCode.Trim() -notin @('0', '143')) { throw ('Encerramento inesperado: ' + $exitCode) }
    $shutdownLog = (Invoke-Docker @('logs', $containerName)) -join "`n"
    if ($shutdownLog -notmatch 'WFLYSRV0050') { throw 'O log não confirmou o encerramento ordenado do EAP.' }
    Write-Host 'PASSOU: boot, Java 8/JSP, versão EAP, UID, permissões, hardening light na configuração efetiva, healthcheck e encerramento.'
    Write-Host 'A homologação das aplicações reais, JDBC, EJB/JMS e persistência exige testes específicos.'
} catch {
    if ($containerCreated) { & docker logs --tail 150 $containerName }
    throw
} finally {
    # Remove somente os recursos Docker criados por esta execução.
    if ($containerCreated) {
        $savedPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & docker logs $containerName 2>&1 | ForEach-Object { $_.ToString() } | Out-File -LiteralPath (Join-Path $testDirectory 'server.log') -Encoding utf8
        } finally { $ErrorActionPreference = $savedPreference }
        & docker rm -f $containerName | Out-Null
    }
    if ($imageCreated) { & docker image rm $testImage | Out-Null }
    Write-Host ('Arquivos de diagnóstico locais: ' + $testDirectory)
}
