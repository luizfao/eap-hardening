param(
    [string]$BaseImage = 'eaphard-local-base:7.4.0',
    [string]$Image = 'eaphard-local:7.4.0'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$project = Split-Path -Parent $PSScriptRoot
$archivePath = Join-Path $project 'source/jboss-eap-7.4.0.zip'
if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) { throw ('ZIP não encontrado: ' + $archivePath) }

# Os argumentos alteram somente este build local. O Dockerfile de entrega mantém o registry.
Push-Location $project
try {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $archivePath).Hash
    Write-Host ('SHA-256 do ZIP local fornecido: ' + $hash)
    Write-Host 'Este hash identifica o arquivo local; não comprova sua origem oficial.'
    & docker build --file tests/Dockerfile.local --tag $BaseImage .
    if ($LASTEXITCODE -ne 0) { throw 'Falha ao construir a base de teste do ZIP' }
    & docker build --build-arg "EAP_IMAGE=$BaseImage" --build-arg 'EAP_VERSION=7.4.0' --tag $Image .
    if ($LASTEXITCODE -ne 0) { throw 'Falha no build do Dockerfile de entrega usando a base local' }

    Write-Host 'Teste 1: configuração da imagem e usuário padrão sem root.'
    & (Join-Path $PSScriptRoot 'Test-Image.ps1') -Image $Image -ExpectedVersion '7.4.0'

    # Extrai somente o XML original para simular a configuração entregue por último pela esteira.
    $testDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('eaphard-pipeline-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $testDirectory
    $xmlPath = Join-Path $testDirectory 'standalone-final.xml'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        $entry = $archive.GetEntry('jboss-eap-7.4/standalone/configuration/standalone-full.xml')
        if ($null -eq $entry) { throw 'O ZIP não contém standalone-full.xml' }
        $reader = [System.IO.StreamReader]::new($entry.Open())
        try { $xmlText = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
    $xmlText = $xmlText.Replace('<server ', "<!-- XML final fornecido pela esteira de testes. -->`n<server ")
    [System.IO.File]::WriteAllText($xmlPath, $xmlText, [System.Text.UTF8Encoding]::new($false))
    $beforeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $xmlPath).Hash

    Write-Host 'Teste 2: XML final montado somente leitura e UID arbitrário do OpenShift.'
    & (Join-Path $PSScriptRoot 'Test-Image.ps1') -Image $Image -ExpectedVersion '7.4.0' -RunAsUser '1000789000:0' -ConfigFile $xmlPath
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $xmlPath).Hash -ne $beforeHash) { throw 'O XML de origem foi alterado' }
    Write-Host 'PASSOU: origem preservada. Produção continua usando o FROM do registry.'
    Write-Host 'Os testes locais usam EAP 7.4.0, sem homologar EAP 7.4.26, SCC/rede/volumes do cluster ou aplicações reais.'
    $resultsDirectory = Join-Path $project 'test-results'
    $null = New-Item -ItemType Directory -Path $resultsDirectory -Force
    [pscustomobject]@{
        status = 'passed'
        testedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
        zipSha256 = $hash
        eapVersion = '7.4.0'
        baseImage = $BaseImage
        testImage = $Image
        tests = @('UID 185', 'UID 1000789000', 'WAR/JSP Java 8', 'XML externo readonly preservado', 'hardening light no XML efetivo', 'WAR sem marcador bloqueado e .dodeploy confirmado', 'healthcheck', 'encerramento ordenado WFLYSRV0050')
        productionRegistryImageTested = $false
    } | ConvertTo-Json -Depth 4 | Out-File -LiteralPath (Join-Path $resultsDirectory 'from-zip.json') -Encoding utf8
} finally { Pop-Location }
