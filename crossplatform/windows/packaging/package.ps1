<#
.SYNOPSIS
  Baut aus einer fertigen tell.exe die beiden Auslieferungen von Tell für Windows x64:
  Tell-win-x64-Setup.exe (Velopack, installiert ohne Administratorrechte nach %LocalAppData%\Tell) und
  Tell-win-x64-portable.zip (entpacken und starten, schreibt nur in den eigenen Ordner).

.DESCRIPTION
  Läuft unter Windows PowerShell 5.1 und PowerShell 7 (auch unter Linux, dort packt vpk für Windows).
  Voraussetzung: .NET 8 SDK und `dotnet tool install -g vpk`.
  Signiert wird hier nicht; Authenticode läuft als eigener Schritt im Release-Workflow (siehe SIGNPATH.md).

.EXAMPLE
  cargo build --release --target x86_64-pc-windows-msvc --features sherpa
  ./packaging/package.ps1 -Exe target/x86_64-pc-windows-msvc/release/tell.exe -ModelDir C:\models\parakeet-tdt-0.6b-v3-int8
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Exe,
    # Version des Pakets; Standard ist die Version aus Cargo.toml
    [string] $Version,
    # Modellordner, der als models\<Ordnername> mitgeliefert wird (leer = Paket ohne Modell)
    [string] $ModelDir,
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
if ($PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) { $vpk = @('[win]') + $vpk }
& vpk @vpk
if ($LASTEXITCODE -ne 0) { throw "vpk pack ist fehlgeschlagen (Exit $LASTEXITCODE)" }

$setupSource = Get-ChildItem $feed -Filter '*-Setup.exe' | Select-Object -First 1
$portableSource = Get-ChildItem $feed -Filter '*-Portable.zip' | Select-Object -First 1
if (-not $setupSource -or -not $portableSource) { throw "vpk hat Setup.exe oder Portable.zip nicht erzeugt (siehe $feed)" }
$setup = Join-Path $OutDir 'Tell-win-x64-Setup.exe'
$portable = Join-Path $OutDir 'Tell-win-x64-portable.zip'
Move-Item -Force $setupSource.FullName $setup
Move-Item -Force $portableSource.FullName $portable
if ($onWindows) {
    $setupIcons = Get-IconCount $setup
    if ($setupIcons -lt 1) { throw "Tell-win-x64-Setup.exe trägt kein Symbol (ExtractIconExW = $setupIcons); vpk --icon prüfen" }
    Write-Host "Symbole: tell.exe $iconCount, Setup.exe $setupIcons"
}

# portable.flag in die Wurzel des Zips: tell.exe liegt in current\ (wird bei Updates ersetzt), Flag und TellData\ bleiben.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($portable, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    if (-not $zip.GetEntry('portable.flag')) {
        $writer = New-Object System.IO.StreamWriter($zip.CreateEntry('portable.flag').Open())
        $writer.Write("Tell läuft portabel: alle Daten liegen in TellData neben dieser Datei.`r`n")
        $writer.Dispose()
    }
} finally { $zip.Dispose() }

$sums = foreach ($file in @($setup, $portable)) {
    $hash = (Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $file -Leaf)"
}
Set-Content -Path (Join-Path $OutDir 'SHA256SUMS.txt') -Value $sums -Encoding utf8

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

Remove-Item -Recurse -Force $stage
Write-Host "Tell $Version gepackt nach $OutDir"
Get-ChildItem $OutDir -File | ForEach-Object { '{0,12:N0}  {1}' -f $_.Length, $_.Name } | Write-Host
Write-Host "Update-Feed (nach https://usetell.app/updates/win-x64/ hochladen): $feed"
