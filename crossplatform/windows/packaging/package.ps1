<#
.SYNOPSIS
  Baut aus einer fertigen tell.exe die beiden Auslieferungen von Tell für Windows x64:
  Tell-win-x64-Setup.exe (Velopack, installiert ohne Administratorrechte nach %LocalAppData%\Tell) und
  Tell-win-x64-portable.zip (entpacken und starten, schreibt nur in den eigenen Ordner).

  Schlank ist der Standard: beide Dateien enthalten nur tell.exe (~20 MB), das Sprachmodell (~450 MB) lädt Tell beim ersten
  Start mit Fortschritt, SHA-256-Prüfung und atomarer Ablage nach <Datenordner>\models (src/model_download.rs). Ein
  Größen-Gate (-MaxSizeMB) bricht ab, wenn ein schlankes Paket zu groß wird oder doch ein Modell enthält.
  -BundleModel -ModelDir <Ordner> baut das Offline-Komplettpaket Tell-win-x64-offline-Setup.exe/-portable.zip mit Modell,
  auf eigenem Update-Kanal win-offline (sonst entfernte ein schlankes Update das mitgelieferte Modell). Dafür ein
  eigenes -OutDir nehmen.

.DESCRIPTION
  Läuft unter Windows PowerShell 5.1 und PowerShell 7 (auch unter Linux, dort packt vpk für Windows).
  Voraussetzung: .NET 8 SDK und `dotnet tool install -g vpk`.
  Signiert wird hier nicht; Authenticode läuft als eigener Schritt im Release-Workflow (siehe SIGNPATH.md).

.EXAMPLE
  cargo build --release --target x86_64-pc-windows-msvc --features sherpa
  ./packaging/package.ps1 -Exe target/x86_64-pc-windows-msvc/release/tell.exe
  ./packaging/package.ps1 -Exe target/x86_64-pc-windows-msvc/release/tell.exe -BundleModel -ModelDir C:\models\parakeet-tdt-0.6b-v3-int8 -OutDir dist-offline
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Exe,
    # Version des Pakets; Standard ist die Version aus Cargo.toml
    [string] $Version,
    # Modellordner, der mit -BundleModel als models\<Ordnername> mitgeliefert wird; ohne -BundleModel ignoriert
    [string] $ModelDir,
    # Offline-Komplettpaket mit Modell statt des schlanken Standards
    [switch] $BundleModel,
    # Größen-Gate für Setup.exe und portable.zip ohne Modell, in MB
    [int] $MaxSizeMB = 50,
    # Ohne Modell packen, obwohl tell.exe keinen Erststart-Download hat (nur für Packaging-Prüfungen)
    [switch] $SkipDownloaderCheck,
    [string] $OutDir = (Join-Path $PSScriptRoot '..' | Join-Path -ChildPath 'dist'),
    # Adresse, unter der Setup.exe später liegt (für das WinGet-Manifest)
    [string] $DownloadBase = 'https://usetell.app/download'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$icon = Join-Path $root 'assets\tell.ico'
if (-not (Test-Path $icon -PathType Leaf)) { throw "App-Symbol fehlt: $icon (cargo run --example build-ico)" }

# Anzahl der Symbole in einer PE-Datei (ExtractIconExW mit Index -1). 0 heißt: Explorer, Taskleiste und Verknüpfungen
# zeigen das generische Windows-Symbol.
function Get-IconCount([string] $Path) {
    if (-not ('Tell.IconProbe' -as [type])) {
        Add-Type -Namespace Tell -Name IconProbe -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern uint ExtractIconExW(string lpszFile, int nIconIndex, System.IntPtr[] phiconLarge, System.IntPtr[] phiconSmall, uint nIcons);
'@
    }
    [int][Tell.IconProbe]::ExtractIconExW((Resolve-Path $Path).Path, -1, $null, $null, 0)
}
$onWindows = $PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows
$cargoVersion = (Select-String -Path (Join-Path $root 'Cargo.toml') -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1).Matches[0].Groups[1].Value
if (-not $Version) {
    $Version = $cargoVersion
}
if (-not (Test-Path $Exe -PathType Leaf)) { throw "tell.exe nicht gefunden: $Exe" }
if ($BundleModel -and -not $ModelDir) { throw '-BundleModel braucht -ModelDir' }
if ($ModelDir -and -not $BundleModel) {
    Write-Warning '-ModelDir ohne -BundleModel wird ignoriert: das Paket bleibt schlank, Tell lädt das Modell beim ersten Start.'
    $ModelDir = $null
}
# Ein schlankes Paket aus einer tell.exe ohne Erststart-Download bekäme nie ein Sprachmodell
$marker = 'tell-first-run-model-download/v1'
if (-not $BundleModel -and -not $SkipDownloaderCheck -and -not [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes((Resolve-Path $Exe).Path)).Contains($marker)) {
    throw "tell.exe hat keinen Erststart-Download des Modells ('$marker' fehlt). src/model_download.rs verdrahten oder mit -BundleModel packen."
}
$suffix = if ($BundleModel) { '-offline' } else { '' }
if (-not (Get-Command vpk -ErrorAction SilentlyContinue)) { throw 'vpk fehlt. Installieren mit: dotnet tool install -g vpk' }
if ($onWindows) {
    $iconCount = Get-IconCount $Exe
    if ($iconCount -lt 1) { throw "tell.exe trägt kein Tell-Symbol (ExtractIconExW = $iconCount); build.rs bettet assets\tell.ico ein" }
    $vi = (Get-Item $Exe).VersionInfo
    if ($vi.ProductName -ne 'Tell' -or -not $vi.ProductVersion.StartsWith($cargoVersion)) {
        throw "PE-Metadaten für SignPath fehlen/stimmen nicht (ProductName='$($vi.ProductName)', ProductVersion='$($vi.ProductVersion)', erwartet Tell / $cargoVersion)"
    }
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$stage = Join-Path $OutDir 'stage'
$feed = Join-Path $OutDir 'updates'
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $stage, $feed | Out-Null

Copy-Item $Exe (Join-Path $stage 'tell.exe')
if ($ModelDir) {
    if (-not (Test-Path (Join-Path $ModelDir 'tokens.txt'))) { throw "Kein Modell in $ModelDir (tokens.txt fehlt)" }
    $target = Join-Path $stage (Join-Path 'models' (Split-Path $ModelDir -Leaf))
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Get-ChildItem $ModelDir -File | Copy-Item -Destination $target
}

# Velopack: Setup.exe, Portable.zip, Update-Paket und Feed (releases.win.json). Unter Linux/macOS packt `[win]` für Windows.
$vpk = @('pack', '--packId', 'Tell', '--packVersion', $Version, '--packDir', $stage, '--mainExe', 'tell.exe',
    '--packTitle', 'Tell', '--packAuthors', 'Luca Schweigmann', '--runtime', 'win-x64', '--outputDir', $feed,
    # Setup.exe, Update.exe und die Verknüpfungen im Startmenü/Desktop tragen das Tell-Symbol
    '--icon', $icon)
if ($BundleModel) { $vpk += @('--channel', 'win-offline') }
if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { $vpk = @('[win]') + $vpk }
& vpk @vpk
if ($LASTEXITCODE -ne 0) { throw "vpk pack ist fehlgeschlagen (Exit $LASTEXITCODE)" }

$setupSource = Get-ChildItem $feed -Filter '*-Setup.exe' | Select-Object -First 1
$portableSource = Get-ChildItem $feed -Filter '*-Portable.zip' | Select-Object -First 1
if (-not $setupSource -or -not $portableSource) { throw "vpk hat Setup.exe oder Portable.zip nicht erzeugt (siehe $feed)" }
$setup = Join-Path $OutDir "Tell-win-x64$suffix-Setup.exe"
$portable = Join-Path $OutDir "Tell-win-x64$suffix-portable.zip"
Move-Item -Force $setupSource.FullName $setup
Move-Item -Force $portableSource.FullName $portable
if ($onWindows) {
    $setupIcons = Get-IconCount $setup
    if ($setupIcons -lt 1) { throw "Tell-win-x64-Setup.exe trägt kein Symbol (ExtractIconExW = $setupIcons); vpk --icon prüfen" }
    Write-Host "Symbole: tell.exe $iconCount, Setup.exe $setupIcons"
}

# portable.flag in die Wurzel des Zips: tell.exe liegt in current\ (wird bei Updates ersetzt), Flag und TellData\ bleiben.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$gateError = $null
$zip = [System.IO.Compression.ZipFile]::Open($portable, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    if (-not $zip.GetEntry('portable.flag')) {
        $writer = New-Object System.IO.StreamWriter($zip.CreateEntry('portable.flag').Open())
        $writer.Write("Tell läuft portabel: alle Daten liegen in TellData neben dieser Datei.`r`n")
        $writer.Dispose()
    }
    if (-not $BundleModel) {
        # Größen-Gate, Teil 1: kein Modell und keine ONNX-Datei im schlanken Paket (auch nicht mit `\` im Eintragsnamen)
        $heavy = @($zip.Entries | Where-Object { $_.FullName.Replace('\', '/') -match '(^|/)models/' -or $_.FullName -like '*.onnx' } | ForEach-Object FullName)
        if ($heavy) { $gateError = "Schlankes Paket enthält Modelldateien: $($heavy -join ', ')" }
    }
} finally { $zip.Dispose() }
if (-not $BundleModel -and -not $gateError) {
    # Größen-Gate, Teil 2: Setup.exe und portable.zip, exakt in Bytes (gerundete MB ließen bis zu 0,05 MB durch)
    $maxBytes = [int64]$MaxSizeMB * 1MB
    foreach ($file in @($setup, $portable)) {
        $bytes = (Get-Item $file).Length
        $mb = [Math]::Round($bytes / 1MB, 1)
        if ($bytes -gt $maxBytes) { $gateError = "Größen-Gate: $(Split-Path $file -Leaf) hat $bytes Bytes ($mb MB), erlaubt sind $maxBytes Bytes ($MaxSizeMB MB)"; break }
        Write-Host "Größen-Gate ok: $(Split-Path $file -Leaf) $bytes Bytes ($mb MB, höchstens $MaxSizeMB MB)"
    }
}
if ($gateError) {
    # Kein ungültiges Paket liegen lassen: weder Setup, portable.zip noch der Update-Feed dürfen verteilt werden
    Remove-Item -Force -ErrorAction SilentlyContinue $setup, $portable
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $feed
    throw $gateError
}

$sums = foreach ($file in @($setup, $portable)) {
    $hash = (Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $file -Leaf)"
}
Set-Content -Path (Join-Path $OutDir 'SHA256SUMS.txt') -Value $sums -Encoding utf8

# WinGet-Manifest und Ein-Befehl-Installation zeigen auf das schlanke Setup; das Offline-Paket wird von Hand verteilt
if (-not $BundleModel) {
    # WinGet-Manifest aus der Vorlage (winget install --scope user)
    $setupHash = (Get-FileHash $setup -Algorithm SHA256).Hash
    $winget = Join-Path $OutDir 'winget'
    New-Item -ItemType Directory -Force -Path $winget | Out-Null
    foreach ($template in Get-ChildItem (Join-Path $PSScriptRoot 'winget') -Filter '*.yaml') {
        $text = (Get-Content $template.FullName -Raw).Replace('{{VERSION}}', $Version).Replace('{{SETUP_SHA256}}', $setupHash).Replace('{{SETUP_URL}}', "$DownloadBase/Tell-win-x64-Setup.exe")
        Set-Content -Path (Join-Path $winget $template.Name) -Value $text -Encoding utf8 -NoNewline
    }

    # Installation in einem Befehl: irm https://usetell.app/install.ps1 | iex
    $install = (Get-Content (Join-Path $PSScriptRoot 'install.ps1') -Raw -Encoding UTF8).Replace('{{VERSION}}', $Version).Replace('{{SETUP_SHA256}}', $setupHash).Replace('{{SETUP_URL}}', "$DownloadBase/Tell-win-x64-Setup.exe")
    Set-Content -Path (Join-Path $OutDir 'install.ps1') -Value $install -Encoding utf8 -NoNewline
}

Remove-Item -Recurse -Force $stage
Write-Host "Tell $Version gepackt nach $OutDir"
Get-ChildItem $OutDir -File | ForEach-Object { '{0,12:N0}  {1}' -f $_.Length, $_.Name } | Write-Host
Write-Host "Update-Feed (nach https://usetell.app/updates/win-x64/ hochladen): $feed"
