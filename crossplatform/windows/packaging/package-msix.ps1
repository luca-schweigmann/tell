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
    [string] $PublisherDisplayName = 'Luca Schweigmann'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $Version) {
    $Version = (Select-String -Path (Join-Path $root 'Cargo.toml') -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1).Matches[0].Groups[1].Value
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Expected a three-part version: $Version" }
if (-not (Test-Path $Exe -PathType Leaf)) { throw "tell.exe not found: $Exe" }
$makeappx = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\makeappx.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
if (-not $makeappx) { throw 'Windows SDK makeappx.exe missing' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$stage = Join-Path ([System.IO.Path]::GetTempPath()) ("tell-msix-" + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $stage | Out-Null
try {
    Copy-Item $Exe (Join-Path $stage 'tell.exe')
    if ($ModelDir) {
        if (-not (Test-Path (Join-Path $ModelDir 'tokens.txt'))) { throw 'Model missing tokens.txt' }
        $target = Join-Path $stage ('models\' + (Split-Path $ModelDir -Leaf))
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        Get-ChildItem $ModelDir -File | Copy-Item -Destination $target
    }
    Add-Type -AssemblyName System.Drawing
    $assets = Join-Path $stage 'Assets'
    New-Item -ItemType Directory -Path $assets | Out-Null
    $icon = [Drawing.Image]::FromFile((Resolve-Path (Join-Path $root '../../app/Resources/AppIcon-master-1024.png')).Path)
    try {
        foreach ($size in @(44,50,150)) {
            $bmp = [Drawing.Bitmap]::new($icon, $size, $size)
            try { $bmp.Save((Join-Path $assets "Logo$size.png"), [Drawing.Imaging.ImageFormat]::Png) } finally { $bmp.Dispose() }
        }
    } finally { $icon.Dispose() }
    $name = [Security.SecurityElement]::Escape($IdentityName)
    $pub = [Security.SecurityElement]::Escape($Publisher)
    $display = [Security.SecurityElement]::Escape($PublisherDisplayName)
    @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:uap3="http://schemas.microsoft.com/appx/manifest/uap/windows10/3"
         xmlns:desktop="http://schemas.microsoft.com/appx/manifest/desktop/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
         IgnorableNamespaces="uap uap3 desktop rescap">
  <Identity Name="$name" Publisher="$pub" Version="$Version.0" ProcessorArchitecture="x64"/>
  <Properties><DisplayName>Tell</DisplayName><PublisherDisplayName>$display</PublisherDisplayName><Logo>Assets\Logo50.png</Logo></Properties>
  <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0"/></Dependencies>
  <Resources><Resource Language="de-DE"/></Resources>
  <Applications><Application Id="Tell" Executable="tell.exe" EntryPoint="Windows.FullTrustApplication">
    <uap:VisualElements DisplayName="Tell" Description="Tell Diktat" BackgroundColor="transparent" Square150x150Logo="Assets\Logo150.png" Square44x44Logo="Assets\Logo44.png"/>
    <!-- tell.exe for terminals and MCP clients: the package folder cannot be started from outside -->
    <Extensions><uap3:Extension Category="windows.appExecutionAlias" Executable="tell.exe" EntryPoint="Windows.FullTrustApplication"><uap3:AppExecutionAlias><desktop:ExecutionAlias Alias="tell.exe"/></uap3:AppExecutionAlias></uap3:Extension></Extensions>
  </Application></Applications>
  <Capabilities><Capability Name="internetClient"/><rescap:Capability Name="runFullTrust"/><DeviceCapability Name="microphone"/></Capabilities>
</Package>
"@ | Set-Content -Encoding utf8 (Join-Path $stage 'AppxManifest.xml')
    $package = Join-Path $OutDir 'Tell-win-x64.msix'
    & $makeappx.FullName pack /d $stage /p $package /o
    if ($LASTEXITCODE -ne 0) { throw "makeappx failed ($LASTEXITCODE)" }
    $hash = (Get-FileHash $package -Algorithm SHA256).Hash.ToLowerInvariant()
    Add-Content -Path (Join-Path $OutDir 'SHA256SUMS.txt') -Value "$hash  Tell-win-x64.msix"
    Write-Host "Unsigned package: $package. Set Partner Center IdentityName/Publisher for submission."
} finally { Remove-Item -Recurse -Force $stage }
