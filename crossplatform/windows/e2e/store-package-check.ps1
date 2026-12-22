# Checks the Store package the way Windows runs it: a copy signed with a throwaway certificate is installed, started as an
# app and through the `tell.exe` command. Covers what differs from the Setup version (window on every start, start with
# Windows, updates, clean removal) and ends with the Windows App Certification Kit, the checks the Store runs itself.
# The package for the upload stays unsigned. Needs Windows PowerShell 5.1 (Add-AppxPackage) and an administrator (certificate).
# Starts with a hard size gate: the Store package must stay lean (no speech model, at most -MaxSizeMB), else exit 1
# before anything is installed. The model is downloaded on first start (src/model_download.rs).
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $Msix,
    # Store package limit in MB (target ~15-25 MB; the old package with the model had ~500 MB)
    [int] $MaxSizeMB = 50,
    [string] $ReportDir = (Join-Path ([IO.Path]::GetTempPath()) 'tell-store-report')
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Net.Http, System.Drawing, System.Windows.Forms
Add-Type -Namespace Tell -Name User32 -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string c, string t); [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);'

# Starts Tell like a click in the Start menu and waits until its window is on the screen
function Start-FromStartMenu([string] $Family, [string] $Shot) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Start-Process "shell:AppsFolder\$Family!Tell"
    $window = [IntPtr]::Zero
    while ($watch.Elapsed.TotalSeconds -lt 60) {
        $window = [Tell.User32]::FindWindow('TellAppWindow', 'Tell')
        if ($window -ne [IntPtr]::Zero -and [Tell.User32]::IsWindowVisible($window)) { break }
        Start-Sleep -Milliseconds 100
    }
    $seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 1)
    Start-Sleep 6
    $area = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bitmap = New-Object Drawing.Bitmap $area.Width, $area.Height
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size)
        $bitmap.Save((Join-Path $ReportDir $Shot), [Drawing.Imaging.ImageFormat]::Png)
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
    if ($window -eq [IntPtr]::Zero) { throw "Tell shows no window after the start ($Shot)" }
    Write-Host "Window after $seconds s ($Shot)"
}

function Invoke-Rpc([string] $Method, [string] $Url, [string] $Token, [string] $Body) {
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    try {
        $request = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod($Method)), $Url)
        if ($Token) { $null = $request.Headers.TryAddWithoutValidation('X-Tell-Token', $Token) }
        if ($Body) { $request.Content = New-Object System.Net.Http.StringContent($Body, [Text.Encoding]::UTF8, 'application/json') }
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) { throw "$Method ${Url}: HTTP $([int]$response.StatusCode) $text" }
        $text
    } finally { $client.Dispose() }
}

# .NET (screenshots) resolves relative paths against its own working directory, not PowerShell's
$ReportDir = [IO.Path]::GetFullPath([IO.Path]::Combine($PWD.ProviderPath, $ReportDir))
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$work = Join-Path ([IO.Path]::GetTempPath()) ('tell-store-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $work | Out-Null
$sdk = (Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\*\x64\makeappx.exe" | Sort-Object FullName -Descending | Select-Object -First 1).DirectoryName

# Exact bytes: rounded MB would let up to 0.05 MB over the limit pass
$sizeBytes = (Get-Item $Msix).Length
$sizeMB = [Math]::Round($sizeBytes / 1MB, 1)
$maxBytes = [int64]$MaxSizeMB * 1MB
if ($sizeBytes -gt $maxBytes) {
    Write-Host "FAIL Store size gate: $(Split-Path $Msix -Leaf) is $sizeBytes bytes ($sizeMB MB), allowed $maxBytes bytes ($MaxSizeMB MB) (speech model bundled? use the lean package)"
    exit 1
}
Write-Host "Store size gate: $sizeBytes bytes ($sizeMB MB, max $MaxSizeMB MB)"
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $Msix).Path)
try {
    # Normalise `\` to `/`: a `models\` entry name must not get past the check
    $heavy = @($zip.Entries | Where-Object { $_.FullName.Replace('\', '/') -match '(^|/)models/' -or $_.FullName -like '*.onnx' } | ForEach-Object FullName)
    if ($heavy) {
        Write-Host "FAIL Store package carries model files: $($heavy -join ', ')"
        exit 1
    }
    $reader = New-Object IO.StreamReader($zip.GetEntry('AppxManifest.xml').Open(), [Text.Encoding]::UTF8)
    [xml] $manifest = $reader.ReadToEnd()
    $reader.Dispose()
    if (-not $zip.GetEntry('resources.pri')) { throw 'resources.pri is missing, icons would look blurry' }
} finally { $zip.Dispose() }
$identity = $manifest.Package.Identity
if ($identity.Version -match '^0\.' -or $identity.Version -notmatch '\.0$') { throw "The Store rejects version $($identity.Version)" }
Write-Host "Package: $($identity.Name) $($identity.Version), $($manifest.Package.Properties.DisplayName), $($identity.Publisher)"

$cert = New-SelfSignedCertificate -Type Custom -Subject $identity.Publisher -KeyUsage DigitalSignature -FriendlyName 'Tell Store check' -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(1) -TextExtension '2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}'
$public = Join-Path $work 'check.cer'
$null = Export-Certificate -Cert $cert -FilePath $public
$trusted = Import-Certificate -FilePath $public -CertStoreLocation Cert:\LocalMachine\TrustedPeople
$signed = Join-Path $work 'Tell-check.msix'
Copy-Item $Msix $signed
& (Join-Path $sdk 'signtool.exe') sign /fd SHA256 /sha1 $cert.Thumbprint $signed
if ($LASTEXITCODE -ne 0) { throw "signtool: $LASTEXITCODE" }

if (Get-Command Set-DisplayResolution -ErrorAction SilentlyContinue) { Set-DisplayResolution -Width 1920 -Height 1080 -Force -ErrorAction SilentlyContinue }
function Get-TellFolders { @(Get-ChildItem $env:LOCALAPPDATA, $env:APPDATA -Directory -Filter 'Tell*' -ErrorAction SilentlyContinue | ForEach-Object FullName) }
$before = Get-TellFolders
Add-AppxPackage -Path $signed
$pkg = Get-AppxPackage -Name $identity.Name
try {
    Start-FromStartMenu $pkg.PackageFamilyName 'store-first-start.png'
    $app = Get-Process tell -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $app -or $app.Path -notlike "$($pkg.InstallLocation)*") { throw "Tell does not run from the Store package: $($app.Path)" }
    Write-Host "Start as an app: $($app.Path)"
    Get-Process tell | Stop-Process -Force

    $alias = "$env:LOCALAPPDATA\Microsoft\WindowsApps\tell.exe"
    $out = Join-Path $work 'selftest.json'
    $test = Start-Process cmd.exe -ArgumentList "/c `"`"$alias`" win-selftest --json > `"$out`" 2>&1`"" -PassThru -WindowStyle Hidden
    $null = $test.Handle   # PowerShell 5.1 returns no ExitCode otherwise
    if (-not $test.WaitForExit(120000)) { throw 'Self-test in the Store package hangs' }
    Get-Content $out -Encoding UTF8
    if ($test.ExitCode -ne 0) { throw "Self-test in the Store package failed ($($test.ExitCode))" }

    $portFile = Join-Path $work 'rpc.json'
    Start-Process cmd.exe -ArgumentList "/c `"`"$alias`" win-rpc-probe `"$portFile`" --max-seconds 300`"" -WindowStyle Hidden
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path $portFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
    $info = Get-Content $portFile -Raw | ConvertFrom-Json
    $url = $info.url
    if ((Invoke-Rpc GET "$url$($info.uiPath)") -notmatch 'name="tell-token" content="([0-9a-f]{64})"') { throw 'No session token' }
    $token = $Matches[1]
    foreach ($on in $true, $false) {
        $null = Invoke-Rpc POST "$url/api/config" $token (@{ autostart = $on } | ConvertTo-Json -Compress)
        $actual = (Invoke-Rpc GET "$url/api/config" $token | ConvertFrom-Json).autostart
        if ($actual -ne $on) { throw "Start with Windows: expected $on, got $actual" }
        Write-Host "Start with Windows = $actual"
    }
    $shown = (Invoke-Rpc GET "$url/api/status" $token | ConvertFrom-Json).update.state
    if ($shown -ne 'store') { throw "Settings must show Store updates without a search, state: $shown" }
    $null = Invoke-Rpc POST "$url/api/update/check" $token
    Start-Sleep 2
    $state = (Invoke-Rpc GET "$url/api/update/status" $token | ConvertFrom-Json).state
    if ($state -ne 'store') { throw "Updates must come from the Store, state: $state" }
    Write-Host "Updates: $state"

    # After the setup, a click in the Start menu must still bring up the window, not only the icon in the notification area
    $null = Invoke-Rpc POST "$url/api/config" $token '{"onboardingDone":true}'
    Get-Process tell | Stop-Process -Force
    Start-Sleep 1
    Start-FromStartMenu $pkg.PackageFamilyName 'store-second-start.png'
    $data = Join-Path $env:LOCALAPPDATA "Packages\$($pkg.PackageFamilyName)"
} finally {
    Get-Process tell -ErrorAction SilentlyContinue | Stop-Process -Force
    Remove-AppxPackage $pkg.PackageFullName
}
$left = @(Get-TellFolders | Where-Object { $_ -notin $before }) + @($data | Where-Object { Test-Path (Join-Path $_ 'LocalCache\Local\*') })
if ($left) { throw "Removing Tell leaves data behind: $($left -join ', ')" }
Write-Host 'Removed without leftovers'

$kit = "${env:ProgramFiles(x86)}\Windows Kits\10\App Certification Kit\appcert.exe"
$report = Join-Path $ReportDir 'wack-report.xml'
& $kit reset | Out-Null
$wack = Start-Process $kit -ArgumentList "test -appxpackagepath `"$signed`" -reportoutputpath `"$report`"" -PassThru -NoNewWindow
$null = $wack.Handle
if (-not $wack.WaitForExit(1200000)) { $wack.Kill(); throw 'Windows App Certification Kit hangs' }
if (-not (Test-Path $report)) { throw "Windows App Certification Kit wrote no report ($($wack.ExitCode))" }
[xml] $result = Get-Content $report -Raw -Encoding UTF8
foreach ($test in $result.SelectNodes('//TEST')) {
    $outcome = $test.SelectSingleNode('RESULT').InnerText.Trim()
    Write-Host "WACK $outcome$(if ($test.OPTIONAL -eq 'TRUE') { ' (optional)' }): $($test.NAME)"
    if ($outcome -ne 'PASS') { $test.SelectNodes('.//MESSAGE') | ForEach-Object { Write-Host "    $($_.TEXT)" } }
}
Write-Host "Windows App Certification Kit: $($result.REPORT.OVERALL_RESULT)"
if ($result.REPORT.OVERALL_RESULT -notin 'PASS', 'WARNING') { throw 'The Store would reject this package, see above' }
# Nur „Blocked executables“ darf offen bleiben: Tell startet Programme, das zählt allein für Windows im S-Modus
$open = @($result.SelectNodes('//TEST') | Where-Object { $_.SelectSingleNode('RESULT').InnerText.Trim() -ne 'PASS' -and $_.NAME -ne 'Blocked executables' } | ForEach-Object NAME)
if ($open) { throw "Fix these optional checks too: $($open -join ', ')" }
Remove-Item -LiteralPath $trusted.PSPath, $cert.PSPath
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
