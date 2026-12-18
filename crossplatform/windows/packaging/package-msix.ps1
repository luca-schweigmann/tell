# Build an unsigned Store-upload MSIX. Partner Center supplies Store identity and signs
# accepted packages; this script never purchases or creates a signing certificate.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Exe,
    [string] $ModelDir,
    [string] $OutDir = (Join-Path $PSScriptRoot '..\dist'),
    [string] $Version,
    [string] $IdentityName = 'Tell',
    [string] $Publisher = 'CN=Luca Schweigmann',
    [string] $PublisherDisplayName = 'Luca Schweigmann',
    # Must be a name reserved in Partner Center ('Tell' alone is taken there)
    [string] $DisplayName = 'Tell Your PC'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $Version) {
    $Version = (Select-String -Path (Join-Path $root 'Cargo.toml') -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1).Matches[0].Groups[1].Value
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Expected a three-part version: $Version" }
# The Store rejects a leading 0: 0.4.0 becomes 1.4.0 and 1.0.0 becomes 2.0.0, so versions keep rising
$parts = $Version.Split('.')
$storeVersion = "$([int]$parts[0] + 1).$($parts[1]).$($parts[2]).0"
if (-not (Test-Path $Exe -PathType Leaf)) { throw "tell.exe not found: $Exe" }
$makeappx = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\makeappx.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
if (-not $makeappx) { throw 'Windows SDK makeappx.exe missing' }
$makepri = Join-Path $makeappx.DirectoryName 'makepri.exe'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("tell-msix-" + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    # One PNG per scale and taskbar size, rounded like the icon of the Setup version
    $assets = Join-Path $stage 'Assets'
    & cargo run --quiet --manifest-path (Join-Path $root 'Cargo.toml') --example build-store-logos -- $assets
    if ($LASTEXITCODE -ne 0) { throw "build-store-logos failed ($LASTEXITCODE)" }
    $name = [Security.SecurityElement]::Escape($IdentityName)
    $pub = [Security.SecurityElement]::Escape($Publisher)
    $app = [Security.SecurityElement]::Escape($DisplayName)
    $display = [Security.SecurityElement]::Escape($PublisherDisplayName)
    @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:uap3="http://schemas.microsoft.com/appx/manifest/uap/windows10/3"
         xmlns:desktop="http://schemas.microsoft.com/appx/manifest/desktop/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
         IgnorableNamespaces="uap uap3 desktop rescap">
  <Identity Name="$name" Publisher="$pub" Version="$storeVersion" ProcessorArchitecture="x64"/>
  <Properties><DisplayName>$app</DisplayName><PublisherDisplayName>$display</PublisherDisplayName><Logo>Assets\Logo50.png</Logo></Properties>
  <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0"/></Dependencies>
  <Resources><Resource Language="de-DE"/></Resources>
  <Applications><Application Id="Tell" Executable="tell.exe" EntryPoint="Windows.FullTrustApplication">
    <uap:VisualElements DisplayName="$app" Description="Sprechen statt tippen: Diktat und Meeting-Mitschrift direkt auf deinem PC" BackgroundColor="transparent" Square150x150Logo="Assets\Logo150.png" Square44x44Logo="Assets\Logo44.png"/>
    <!-- tell.exe for terminals and MCP clients: the package folder cannot be started from outside -->
    <Extensions><uap3:Extension Category="windows.appExecutionAlias" Executable="tell.exe" EntryPoint="Windows.FullTrustApplication"><uap3:AppExecutionAlias><desktop:ExecutionAlias Alias="tell.exe"/></uap3:AppExecutionAlias></uap3:Extension><desktop:Extension Category="windows.startupTask" Executable="tell.exe" EntryPoint="Windows.FullTrustApplication"><desktop:StartupTask TaskId="TellStartup" Enabled="false" DisplayName="$app"/></desktop:Extension></Extensions>
  </Application></Applications>
  <Capabilities><Capability Name="internetClient"/><rescap:Capability Name="runFullTrust"/><DeviceCapability Name="microphone"/></Capabilities>
</Package>
"@ | Set-Content -Encoding utf8 (Join-Path $stage 'AppxManifest.xml')
    # resources.pri tells Windows which of those PNGs fits the screen. Built before the program and the model are copied, so it
    # lists only the icons; without <packaging>, otherwise makepri splits it into files that only a bundle can use.
    $priConfig = Join-Path ([IO.Path]::GetTempPath()) "tell-pri-$PID.xml"
    & $makepri createconfig /cf $priConfig /dq de-DE /pv 10.0.0 /o | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "makepri createconfig failed ($LASTEXITCODE)" }
    [xml] $pri = Get-Content $priConfig -Raw
    foreach ($node in @($pri.SelectNodes('//packaging'))) { $null = $node.ParentNode.RemoveChild($node) }
    $pri.Save($priConfig)
    & $makepri new /pr $stage /cf $priConfig /mn (Join-Path $stage 'AppxManifest.xml') /of (Join-Path $stage 'resources.pri') /o | Select-Object -Last 3
    if ($LASTEXITCODE -ne 0) { throw "makepri new failed ($LASTEXITCODE)" }
    Remove-Item $priConfig

    Copy-Item $Exe (Join-Path $stage 'tell.exe')
    if ($ModelDir) {
        if (-not (Test-Path (Join-Path $ModelDir 'tokens.txt'))) { throw 'Model missing tokens.txt' }
        $target = Join-Path $stage ('models\' + (Split-Path $ModelDir -Leaf))
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        Get-ChildItem $ModelDir -File | Copy-Item -Destination $target
    }
    $package = Join-Path $OutDir 'Tell-win-x64.msix'
    & $makeappx.FullName pack /d $stage /p $package /o
    if ($LASTEXITCODE -ne 0) { throw "makeappx failed ($LASTEXITCODE)" }
    $hash = (Get-FileHash $package -Algorithm SHA256).Hash.ToLowerInvariant()
    Add-Content -Path (Join-Path $OutDir 'SHA256SUMS.txt') -Value "$hash  Tell-win-x64.msix"
    Write-Host "Unsigned package: $package. Set Partner Center IdentityName/Publisher for submission."
} finally { Remove-Item -Recurse -Force $stage }
