<#
.SYNOPSIS
  Lädt Parakeet TDT 0.6B v3 (INT8, sherpa-onnx-Export) und legt es als <Destination>\parakeet-tdt-0.6b-v3-int8 ab.
  Für den Build-Rechner und die E2E-Prüfung; Nutzer bekommen das Modell im Paket mitgeliefert.
#>
[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Destination)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$name = 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8'
$url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$name.tar.bz2"
# Anfang des SHA-256 von encoder.int8.onnx, wie in crossplatform/README.md gemessen
$encoderHashPrefix = '1afbe69c1ffdabee'

$target = Join-Path $Destination 'parakeet-tdt-0.6b-v3-int8'
if (Test-Path (Join-Path $target 'tokens.txt')) { Write-Host "Modell liegt schon in $target"; return }
New-Item -ItemType Directory -Force -Path $Destination | Out-Null
$archive = Join-Path $Destination "$name.tar.bz2"
Invoke-WebRequest -Uri $url -OutFile $archive
tar -xjf $archive -C $Destination
if ($LASTEXITCODE -ne 0) { throw 'Entpacken ist fehlgeschlagen' }
Remove-Item $archive
Move-Item (Join-Path $Destination $name) $target
$hash = (Get-FileHash (Join-Path $target 'encoder.int8.onnx') -Algorithm SHA256).Hash.ToLowerInvariant()
if (-not $hash.StartsWith($encoderHashPrefix)) { throw "encoder.int8.onnx hat einen unerwarteten SHA-256: $hash" }
Write-Host "Modell bereit: $target"
