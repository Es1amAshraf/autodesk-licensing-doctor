<#
    AdskDoctor One-Line Launcher
    Usage: irm https://adskdoctor.unlockdigital.online/run.ps1 | iex
#>
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$manifestUrl = 'https://adskdoctor.unlockdigital.online/update.json'
Write-Host '[*] Fetching latest AdskDoctor release info...' -ForegroundColor Cyan
$manifest = Invoke-RestMethod -Uri $manifestUrl -UseBasicParsing -TimeoutSec 20
if (-not $manifest -or -not $manifest.portableUrl -or -not $manifest.sha256) {
    throw 'Invalid update.json response.'
}

$ver = [string]$manifest.version
$expectedSha = ([string]$manifest.sha256).Trim().ToUpperInvariant()
$zipUrl = [string]$manifest.portableUrl

$baseDir = Join-Path $env:LOCALAPPDATA ('AdskDoctor\v' + $ver)
$guiScript = Join-Path $baseDir 'AdskDoctor-GUI.ps1'

if (-not (Test-Path -LiteralPath $guiScript)) {
    $zipPath = Join-Path $env:TEMP ('AdskDoctor-v' + $ver + '-Portable.zip')
    $partPath = $zipPath + '.part'
    if (Test-Path -LiteralPath $partPath) { Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue }

    Write-Host ("[*] Downloading AdskDoctor v{0}..." -f $ver) -ForegroundColor Cyan
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path -LiteralPath $curl) {
        & $curl -fsSL --retry 2 -o $partPath $zipUrl
        if ($LASTEXITCODE -ne 0) { throw ("Download failed (curl exit {0})" -f $LASTEXITCODE) }
    } else {
        Invoke-WebRequest -Uri $zipUrl -OutFile $partPath -UseBasicParsing -TimeoutSec 60
    }

    $actualSha = (Get-FileHash -LiteralPath $partPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualSha -ne $expectedSha) {
        Remove-Item -LiteralPath $partPath -Force -ErrorAction SilentlyContinue
        throw ("SHA256 mismatch! Expected {0}, got {1}" -f $expectedSha, $actualSha)
    }
    Move-Item -LiteralPath $partPath -Destination $zipPath -Force

    if (Test-Path -LiteralPath $baseDir) { Remove-Item -LiteralPath $baseDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path $baseDir | Out-Null
    Expand-Archive -LiteralPath $zipPath -DestinationPath $baseDir -Force
    Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
}

if (-not (Test-Path -LiteralPath $guiScript)) {
    throw ("AdskDoctor-GUI.ps1 not found in {0}" -f $baseDir)
}

Write-Host ("[*] Launching AdskDoctor v{0}..." -f $ver) -ForegroundColor Green
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$argLine = '-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $guiScript + '"'
if ($isAdmin) {
    Start-Process -FilePath $psExe -ArgumentList $argLine
} else {
    Start-Process -FilePath $psExe -ArgumentList $argLine -Verb RunAs
}
