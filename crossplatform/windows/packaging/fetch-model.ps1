<#
.SYNOPSIS
  Legt Parakeet Ultra (INT8 für sherpa-onnx) als <Destination>\parakeet-tdt-0.6b-v3-int8 ab, erzeugt von build-ultra-int8.py.
  Für den Build-Rechner, die E2E-Prüfung und das Offline-Paket (package*.ps1 -BundleModel). Store-MSIX und Setup kommen
  ohne Modell aus: Tell lädt es beim ersten Start (src/model_download.rs) und prüft jede Datei gegen ein Manifest.
  -ManifestOut schreibt dieses Manifest (Name, Dateien, Größe, SHA-256; ohne test_wavs). Es gehört fest in tell.exe
  (include_str!), damit ein Download-Server keine anderen Dateien unterschieben kann; die Dateien selbst liegen dann
  unter <Basis-URL>/<Datei> (Hosting = Veröffentlichung, nur mit Lucas Go).
  Der Ordner heißt weiter wie das Vorgängermodell: Er ist der Standard von `model` im gemeinsamen Kern, Linux nutzt ihn auch.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Destination,
    # Pfad für model-manifest.json (leer = keins schreiben)
    [string] $ManifestOut
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$target = Join-Path $Destination 'parakeet-tdt-0.6b-v3-int8'
New-Item -ItemType Directory -Force -Path (Join-Path $target 'test_wavs') | Out-Null

# Encoder, Decoder, Joiner und Tokens; das Skript prüft jede Datei per SHA-256
if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    python -m pip install --quiet --disable-pip-version-check uv==0.13.15
    if ($LASTEXITCODE -ne 0) { throw 'uv ließ sich nicht installieren' }
}
uv run (Join-Path $PSScriptRoot 'build-ultra-int8.py') $target
if ($LASTEXITCODE -ne 0) { throw "build-ultra-int8.py endete mit $LASTEXITCODE" }

# CC-BY-4.0 verlangt Namensnennung und den Hinweis auf die Änderung; liegt deshalb neben dem Modell im Paket
Copy-Item (Join-Path $PSScriptRoot 'MODEL-NOTICE.txt') (Join-Path $target 'NOTICE.txt')

# Testclips nur für die E2E, sie landen nicht im Paket
$url = 'https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/47ae16ffe8296c615b38407145d645adf5f9e8c0'
$clips = [ordered]@{
    'test_wavs/de.wav' = '36d3c4845b9808a1656a2a2e92d884590e2db94389e6fe559643291ae0cd3710'
    'test_wavs/en.wav' = '148b936b43ce7c546a866e64da059f0458aee2d65e617f16e9d94f06e8d99ed6'
}
foreach ($file in $clips.Keys) {
    $path = Join-Path $target $file
    if ((Test-Path $path) -and (Get-FileHash $path -Algorithm SHA256).Hash -eq $clips[$file]) { continue }
    Invoke-WebRequest -Uri "$url/$file" -OutFile "$path.neu" -UseBasicParsing
    $hash = (Get-FileHash "$path.neu" -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne $clips[$file]) { throw "$file hat einen unerwarteten SHA-256: $hash" }
    Move-Item -Force "$path.neu" $path
}
if ($ManifestOut) {
    $files = Get-ChildItem $target -File | Sort-Object Name | ForEach-Object {
        [ordered]@{ path = $_.Name; size = $_.Length; sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
    }
    $manifest = [ordered]@{ name = (Split-Path $target -Leaf); files = @($files) }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($ManifestOut))) | Out-Null
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($ManifestOut), ($manifest | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
    Write-Host "Manifest: $ManifestOut ($(@($files).Count) Dateien, $([Math]::Round((@($files) | Measure-Object -Property size -Sum).Sum / 1MB)) MB)"
}
Write-Host "Modell bereit: $target"
