<#
.SYNOPSIS
  Zero-Admin-E2E für Tell Windows: prüft Portable-Zip, Setup.exe, Selbsttest, Update und Deinstallation als
  Standardbenutzer ohne Administratorrechte und belegt, dass HKLM unverändert bleibt.

.DESCRIPTION
  Zwei Betriebsarten:
  - Auf einem CI-Runner (läuft als Administrator): das Skript legt einen frischen Standardbenutzer an, führt alle
    Tell-Schritte unter dessen Konto aus und räumt ihn danach wieder weg.
  - Mit -AsCurrentUser auf einem echten PC: alles läuft unter dem angemeldeten Konto, es wird kein
    Benutzer angelegt. Das Skript bricht ab, wenn dieses Konto erhöht läuft, wenn dort schon ein Tell-Ordner unter
    %LocalAppData% liegt oder wenn Tell gerade läuft: der Lauf installiert und deinstalliert und würde sonst eine
    bestehende Installation samt Verlauf löschen und laufende Diktate beenden.
  Beendet und deinstalliert wird nur, was dieser Lauf selbst gestartet und installiert hat.
  Ohne Fenster, Tasten und Mikrofon: was Hände braucht, steht in der Checkliste in README.md.

  Mit -ReleaseSetupExe kommt eine Live-Phase gegen die echte Release-Fassung hinzu (frisch installiert, nach der ersten
  Deinstallation): `win-update` gegen den echten Feed, der echte RPC-Server (`tell.exe win-rpc-probe`) samt nicht
  blockierender Update-Suche und Browser-Screenshots (Dark und Light), ein Loopback-Webhook mit unabhängig geprüfter
  Signatur, `tell history --json` mit Opt-in aus und an sowie Leerlauf-CPU und -RAM. Alle Messwerte stehen in
  e2e-live-report.json. Kein Schritt der Live-Phase sendet Tasten, Klicks oder Einfügen in fremde Apps.

  Schlanke Pakete (Standard, ohne Modell): mit -ModelDir legt der Lauf das Modell so in den Datenordner, wie es der
  Erststart-Download (src/model_download.rs) ablegt, und prüft die Erkennung von dort. Offline-Pakete (-BundleModel)
  werden weiter aus dem Paket geprüft.

  Stuck-State und Liveness: über den echten RPC-Server darf nach Diktat und Update-Suche nichts in recording/busy hängen
  bleiben, jede Statusabfrage antwortet sofort. Auf einem gemeinsamen Desktop startet der Lauf außerdem die echte
  Tray-App mit einer angefangenen Aufnahme und prüft, dass die Pille nach der Zustellung wieder verschwindet und das
  Fenster nie hängt.

  -RecordVideo zeichnet den ganzen Lauf mit ffmpeg (gdigrab) als MP4 auf, z. B. für die Video-Abnahme.

.EXAMPLE
  ./zero-admin-e2e.ps1 -SetupExe dist\Tell-win-x64-Setup.exe -PortableZip dist\Tell-win-x64-portable.zip `
      -ModelDir C:\models\parakeet-tdt-0.6b-v3-int8 -UpdateFeed dist-next\updates -UpdateVersion 0.1.1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SetupExe,
    [Parameter(Mandatory)] [string] $PortableZip,
    # Modellordner mit test_wavs\ für eine echte Erkennung (leer = Erkennung wird übersprungen)
    [string] $ModelDir,
    # Ordner mit einem neueren Velopack-Feed und dessen Version (leer = Update wird übersprungen). Setup und Feed müssen dafür
    # aus einem Prüfbau stammen (cargo build --release --features sherpa,test-update-feed): Release-Fassungen lehnen --feed ab.
    [string] $UpdateFeed,
    [string] $UpdateVersion,
    # Optionaler Ausgabepfad für e2e-result.json (Standard: im eigenen Lauf-Ordner)
    [string] $ResultPath,
    # Echtes Release-Setup (ohne test-update-feed) für die Live-Phase: Update gegen den echten Feed, laufender RPC-Server,
    # Oberflächen-Screenshots, Webhook, Verlauf und Leerlauf-Messung (leer = Live-Phase wird übersprungen)
    [string] $ReleaseSetupExe,
    # Ausgabepfad für e2e-live-report.json (Standard: im eigenen Lauf-Ordner)
    [string] $LiveReportPath,
    # Ordner für die Screenshots der laufenden Oberfläche (Standard: win-e2e-screenshots im eigenen Lauf-Ordner)
    [string] $ScreenshotDir,
    [switch] $AsCurrentUser,
    # Bildschirm des ganzen Laufs als MP4 aufzeichnen (ffmpeg -f gdigrab); Pfad über -VideoPath, sonst im Lauf-Ordner
    [switch] $RecordVideo,
    [string] $VideoPath,
    [string] $FfmpegPath = 'ffmpeg',
    # Höchstzeit, bis die Pille nach der Zustellung wieder verschwunden sein muss
    [int] $PillSettleSeconds = 20
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$results = New-Object System.Collections.Generic.List[object]
function Step([string] $Name, [scriptblock] $Body) {
    try {
        $detail = & $Body
        $results.Add([pscustomobject]@{ name = $Name; ok = $true; detail = "$detail" })
        Write-Host "ok   $Name  $detail"
    } catch {
        $results.Add([pscustomobject]@{ name = $Name; ok = $false; detail = "$_" })
        Write-Host "FAIL $Name  $_"
    }
}
function Assert([bool] $Condition, [string] $Message) { if (-not $Condition) { throw $Message } }

# Anzahl der Symbole einer Datei (ExtractIconExW, Index -1); 0 = generisches Windows-Symbol
function Get-IconCount([string] $Path) {
    if (-not ('Tell.IconProbe' -as [type])) {
        Add-Type -Namespace Tell -Name IconProbe -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern uint ExtractIconExW(string lpszFile, int nIconIndex, System.IntPtr[] phiconLarge, System.IntPtr[] phiconSmall, uint nIcons);
'@
    }
    [int][Tell.IconProbe]::ExtractIconExW($Path, -1, $null, $null, 0)
}

function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# --- Eigenständiger Lauf-Ordner und Lauf-Sperre (parallele E2E-Läufe stören sich nicht)
$runId = [guid]::NewGuid().ToString('N').Substring(0, 8)
$script:runStartedAt = Get-Date
$work = Join-Path $env:SystemDrive "TellE2E-$runId"
$credential = $null
$userName = $env:USERNAME
$runMutex = $null
$mutexHeld = $false
if ($AsCurrentUser) {
    Assert (-not (Test-Elevated)) 'Mit -AsCurrentUser muss die Konsole ohne Administratorrechte laufen.'
    $userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $runMutex = New-Object System.Threading.Mutex($false, "Global\TellZeroAdminE2E-$userSid")
    $mutexHeld = $runMutex.WaitOne(0)
    Assert $mutexHeld 'Abbruch: Für dieses Benutzerkonto läuft bereits eine Zero-Admin-E2E-Prüfung.'
    $localAppData = $env:LOCALAPPDATA
    $roaming = $env:APPDATA
    # Dieser Lauf installiert nach %LocalAppData%\Tell und deinstalliert wieder; die Deinstallation löscht den ganzen
    # Ordner. Ein bestehendes Tell bleibt darum unangetastet: Abbruch, bevor irgendetwas angefasst wird.
    foreach ($existing in (Join-Path $localAppData 'Tell'), (Join-Path $localAppData 'TellData')) {
        Assert (-not (Test-Path $existing)) "Abbruch: $existing existiert schon. Die E2E-Prüfung würde diese Installation samt Verlauf und Einstellungen löschen. Bitte auf einem Konto ohne Tell ausführen."
    }
    $running = @(Get-Process tell -ErrorAction SilentlyContinue)
    Assert ($running.Count -eq 0) "Abbruch: Tell läuft gerade (PID $(($running | ForEach-Object Id) -join ', ')). Die E2E-Prüfung beendet keine fremden Tell-Prozesse; bitte Tell selbst beenden oder ein anderes Konto nehmen."
}
New-Item -ItemType Directory -Force -Path $work | Out-Null
if (-not $AsCurrentUser) {
    Assert (Test-Elevated) 'Ohne -AsCurrentUser braucht das Skript Administratorrechte, um den Testbenutzer anzulegen.'
    # Eindeutiger Testbenutzer je Lauf (max. 17 Zeichen, unter dem 20-Zeichen-SAM-Limit)
    $userName = "tell-e2e-$runId"
    $chars = [char[]](48..57 + 65..90 + 97..122)
    $plain = -join (1..24 | ForEach-Object { $chars | Get-Random }) + '!aA1'
    $secure = ConvertTo-SecureString $plain -AsPlainText -Force
    New-LocalUser -Name $userName -Password $secure -PasswordNeverExpires -AccountNeverExpires | Out-Null
    Add-LocalGroupMember -Group 'Users' -Member $userName -ErrorAction SilentlyContinue
    $credential = New-Object System.Management.Automation.PSCredential("$env:COMPUTERNAME\$userName", $secure)
    icacls $work /grant "${userName}:(OI)(CI)M" | Out-Null
    $localAppData = "$env:SystemDrive\Users\$userName\AppData\Local"
    $roaming = "$env:SystemDrive\Users\$userName\AppData\Roaming"
}

# Programm unter dem Testkonto starten, stdout einsammeln. Umgebungsvariablen gehen über cmd, weil Start-Process sie mit
# -Credential nicht durchreicht.
function New-TellLaunch([string] $Exe, [string[]] $Arguments, [hashtable] $Environment, [string] $Stdout) {
    $effectiveEnv = @{}
    if ($credential) {
        $userProfile = "$env:SystemDrive\Users\$userName"
        $userTemp = Join-Path $localAppData 'Temp'
        $effectiveEnv['USERPROFILE'] = $userProfile
        $effectiveEnv['LOCALAPPDATA'] = $localAppData
        $effectiveEnv['APPDATA'] = $roaming
        $effectiveEnv['TEMP'] = $userTemp
        $effectiveEnv['TMP'] = $userTemp
        $effectiveEnv['HOMEPATH'] = "\Users\$userName"
        $effectiveEnv['USERNAME'] = $userName
    }
    foreach ($kv in $Environment.GetEnumerator()) { $effectiveEnv[$kv.Key] = $kv.Value }
    $set = ($effectiveEnv.GetEnumerator() | ForEach-Object { "set `"$($_.Key)=$($_.Value)`"&& " }) -join ''
    $quoted = ($Arguments | ForEach-Object { '"{0}"' -f $_ }) -join ' '
    $command = "/d /c `"$set`"$Exe`" $quoted > `"$Stdout`" 2>&1`""
    $params = @{ FilePath = 'cmd.exe'; ArgumentList = $command; WorkingDirectory = $work; PassThru = $true }
    if ($credential) { $params.Credential = $credential; $params.LoadUserProfile = $true } else { $params.WindowStyle = 'Hidden' }
    $params
}
function Invoke-Tell([string] $Exe, [string[]] $Arguments, [hashtable] $Environment = @{}, [int] $TimeoutSeconds = 300) {
    $stdout = Join-Path $work ("out-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    $params = New-TellLaunch $Exe $Arguments $Environment $stdout
    $process = Start-Process @params
    $null = $process.Handle  # sonst bleibt ExitCode nach WaitForExit leer
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { $process.Kill(); throw "Zeitüberschreitung: $Exe $($Arguments -join ' ')" }
    $text = if (Test-Path $stdout) { Get-Content $stdout -Raw -Encoding utf8 } else { '' }
    [pscustomobject]@{ ExitCode = $process.ExitCode; Output = "$text".Trim() }
}
function Invoke-TellJson([string] $Exe, [string[]] $Arguments, [hashtable] $Environment = @{}) {
    $r = Invoke-Tell $Exe $Arguments $Environment
    try { $r.Output | ConvertFrom-Json } catch { throw "Keine JSON-Ausgabe von $Exe $Arguments (Exit $($r.ExitCode)): $($r.Output)" }
}
# Der Kern nimmt nur 16 kHz mono. Die Testclips aus dem Modellarchiv haben 22 oder 24 kHz und werden hier linear
# umgerechnet (für „es kommt Text heraus“ reicht das; eine Qualitätsmessung ist es nicht).
function Convert-WavTo16k([string] $Source, [string] $Target) {
    $bytes = [System.IO.File]::ReadAllBytes($Source)
    $channels = [BitConverter]::ToUInt16($bytes, 22)
    $rate = [BitConverter]::ToUInt32($bytes, 24)
    $bits = [BitConverter]::ToUInt16($bytes, 34)
    Assert ($channels -eq 1 -and $bits -eq 16) "Probe-WAV muss 16 Bit mono sein ($channels Kanäle, $bits Bit)"
    $pos = 12
    while ($pos + 8 -le $bytes.Length -and [System.Text.Encoding]::ASCII.GetString($bytes, $pos, 4) -ne 'data') {
        $pos += 8 + [BitConverter]::ToUInt32($bytes, $pos + 4)
    }
    $start = $pos + 8
    $count = [Math]::Floor(($bytes.Length - $start) / 2)
    $outCount = [int][Math]::Floor($count * 16000 / $rate)
    $out = New-Object byte[] (44 + $outCount * 2)
    [System.Text.Encoding]::ASCII.GetBytes('RIFF').CopyTo($out, 0)
    [BitConverter]::GetBytes([uint32](36 + $outCount * 2)).CopyTo($out, 4)
    [System.Text.Encoding]::ASCII.GetBytes('WAVEfmt ').CopyTo($out, 8)
    [BitConverter]::GetBytes([uint32]16).CopyTo($out, 16)
    [BitConverter]::GetBytes([uint16]1).CopyTo($out, 20)
    [BitConverter]::GetBytes([uint16]1).CopyTo($out, 22)
    [BitConverter]::GetBytes([uint32]16000).CopyTo($out, 24)
    [BitConverter]::GetBytes([uint32]32000).CopyTo($out, 28)
    [BitConverter]::GetBytes([uint16]2).CopyTo($out, 32)
    [BitConverter]::GetBytes([uint16]16).CopyTo($out, 34)
    [System.Text.Encoding]::ASCII.GetBytes('data').CopyTo($out, 36)
    [BitConverter]::GetBytes([uint32]($outCount * 2)).CopyTo($out, 40)
    for ($i = 0; $i -lt $outCount; $i++) {
        $x = $i * $rate / 16000.0
        $a = [int][Math]::Floor($x)
        $b = [Math]::Min($a + 1, $count - 1)
        $va = [BitConverter]::ToInt16($bytes, $start + 2 * $a)
        $vb = [BitConverter]::ToInt16($bytes, $start + 2 * $b)
        [BitConverter]::GetBytes([int16][Math]::Round($va + ($vb - $va) * ($x - $a))).CopyTo($out, 44 + 2 * $i)
    }
    [System.IO.File]::WriteAllBytes($Target, $out)
}
function Get-Check($Selftest, [string] $Name) { $Selftest.checks | Where-Object name -eq $Name }
# Nötige Prüfungen des Selbsttests, die rot sind oder nicht laufen konnten (übersprungen zählt nicht als bestanden)
function Get-SelftestProblems($Selftest) {
    ($Selftest.checks | Where-Object { $_.required -and -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) -join '; '
}

# Nur Tell-Prozesse beenden, die wirklich diesem Lauf gehören: unter dem eigenen Lauf-Benutzer nach Laufstart gestartet
# und aus dem eigenen Lauf-Ordner ($work) bzw. der von diesem Lauf angelegten Installation (%LocalAppData%\Tell, geschützt
# durch den eigenen Testbenutzer bzw. den Benutzer-Mutex).
$script:setupStarted = $false
function Stop-E2ETell {
    $roots = @($work)
    if ($script:setupStarted) { $roots += (Join-Path $localAppData 'Tell') }
    $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'tell.exe'" -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        $path = $p.ExecutablePath
        if (-not $path) { continue }
        $matchedRoot = $false
        foreach ($root in $roots) {
            if ($path.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                $matchedRoot = $true
                break
            }
        }
        if (-not $matchedRoot) { continue }
        if (-not $p.CreationDate -or $p.CreationDate -lt $script:runStartedAt) { continue }
        $owner = try { (Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop).User } catch { $null }
        if (-not $owner -or -not $owner.Equals($userName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
}

# Schlanke Pakete bringen kein Modell mit. Legt es in <Datenordner>\models\<Name> ab, genau wie der Erststart-Download
# (src/model_download.rs) es nach geprüftem SHA-256 tut, samt Markierung .tell-model.json (Manifest der Dateien, an der
# is_installed eine fertige Installation erkennt); ohne test_wavs. Gibt den Zielordner zurück.
function Install-ModelLikeFirstRun([string] $DataDir) {
    Assert ([bool]$ModelDir) 'Install-ModelLikeFirstRun braucht -ModelDir'
    $name = Split-Path $ModelDir -Leaf
    $target = Join-Path $DataDir (Join-Path 'models' $name)
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    $files = @(Get-ChildItem $ModelDir -File | Where-Object { $_.Name -ne '.tell-model.json' })
    $files | Copy-Item -Destination $target -Force
    $manifest = [ordered]@{
        name  = $name
        files = @($files | ForEach-Object {
                [ordered]@{ path = $_.Name; size = [int64]$_.Length; sha256 = (Get-FileHash $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
            })
    }
    # UTF-8 ohne BOM: serde_json liest kein BOM
    [IO.File]::WriteAllText((Join-Path $target '.tell-model.json'), ($manifest | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $false))
    if (-not $AsCurrentUser) { icacls $target /grant "${userName}:(OI)(CI)M" /T | Out-Null }
    Assert (Test-Path (Join-Path $target 'tokens.txt')) "Modell nach $target kopieren fehlgeschlagen"
    Assert (Test-Path (Join-Path $target '.tell-model.json')) "Markierung .tell-model.json fehlt in $target"
    $target
}

# --- Videoaufzeichnung (-RecordVideo): ffmpeg gdigrab, beendet mit „q“, damit die MP4 sauber abgeschlossen wird
$script:video = $null
function Start-VideoRecording {
    $file = if ($VideoPath) { $VideoPath } else { Join-Path $work "zero-admin-e2e-$runId.mp4" }
    $dir = Split-Path -Parent $file
    if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $ffmpeg = Get-Command $FfmpegPath -ErrorAction SilentlyContinue
    Assert ($null -ne $ffmpeg) "-RecordVideo braucht ffmpeg ($FfmpegPath nicht gefunden)"
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $ffmpeg.Source
    $info.Arguments = "-hide_banner -loglevel error -y -f gdigrab -framerate 15 -draw_mouse 1 -i desktop -c:v libx264 -preset ultrafast -pix_fmt yuv420p -movflags +faststart `"$file`""
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($info)
    Start-Sleep -Seconds 2
    Assert (-not $process.HasExited) "ffmpeg endet sofort (Exit $($process.ExitCode)); gdigrab braucht einen sichtbaren Desktop"
    $script:video = [pscustomobject]@{ Process = $process; File = $file }
    Write-Host "Video: $file"
}
function Stop-VideoRecording {
    if (-not $script:video) { return }
    $process = $script:video.Process
    # Erst „q“ und Ende der Eingabe: nur so schreibt ffmpeg das moov-Atom und die MP4 ist abspielbar. Hart beendet wird
    # nur, wenn ffmpeg darauf nicht reagiert; jeder Schritt einzeln, damit ein Fehler beim Schreiben den Rest nicht überspringt.
    $graceful = $false
    if (-not $process.HasExited) {
        try { $process.StandardInput.Write('q'); $process.StandardInput.Flush() } catch { }
        try { $process.StandardInput.Close() } catch { }
        $graceful = $process.WaitForExit(30000)
        if (-not $graceful) { try { $process.Kill() } catch { } ; $null = $process.WaitForExit(5000) }
    } else { $graceful = $true }
    $file = $script:video.File
    $bytes = if (Test-Path $file) { (Get-Item $file).Length } else { 0 }
    $results.Add([pscustomobject]@{ name = 'video: Aufzeichnung des Laufs'; ok = ($graceful -and $bytes -gt 10000); detail = "$file ($bytes Bytes$(if (-not $graceful) { ', ffmpeg hart beendet: MP4 ohne moov' }))" })
    Write-Host "Video gespeichert: $file ($bytes Bytes)"
    $script:video = $null
}

# --- Fenster der echten Tray-App (Pille), für die Stuck-State-Prüfung
if (-not ('Tell.Windows' -as [type])) {
    Add-Type -Namespace Tell -Name Windows -MemberDefinition @'
private delegate bool EnumProc(System.IntPtr hwnd, System.IntPtr lParam);
[System.Runtime.InteropServices.DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc callback, System.IntPtr lParam);
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] private static extern int GetClassNameW(System.IntPtr hwnd, System.Text.StringBuilder name, int max);
[System.Runtime.InteropServices.DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(System.IntPtr hwnd, out uint pid);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr hwnd);
[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsHungAppWindow(System.IntPtr hwnd);
public static System.IntPtr Find(uint processId, string className) {
    System.IntPtr found = System.IntPtr.Zero;
    EnumWindows((hwnd, l) => {
        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        if (pid != processId) return true;
        var name = new System.Text.StringBuilder(64);
        GetClassNameW(hwnd, name, 64);
        if (name.ToString() == className) { found = hwnd; return false; }
        return true;
    }, System.IntPtr.Zero);
    return found;
}
'@
}

# --- Hilfen der Live-Phase (-ReleaseSetupExe)
$script:live = [ordered]@{}
$script:background = New-Object System.Collections.Generic.List[int]   # Hintergrundprozesse dieses Laufs (Probe, Empfänger)
function Get-Prop($Object, [string] $Name) {
    if ($null -ne $Object -and $Object.PSObject.Properties.Name -contains $Name) { $Object.$Name } else { $null }
}
function Stop-Background {
    foreach ($id in @($script:background)) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    $script:background.Clear()
}

# Release-Setup still installieren; nur in einen freien %LocalAppData%\Tell dieses Laufs (die erste Deinstallation kann
# den Ordner noch kurz halten, er gehört dem Lauf und wird dann entfernt)
function Install-Release {
    $setup = Join-Path $work 'Tell-win-x64-Release-Setup.exe'
    Copy-Item $ReleaseSetupExe $setup -Force
    $tellDir = Join-Path $localAppData 'Tell'
    $deadline = (Get-Date).AddSeconds(60)
    while ((Test-Path $tellDir) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    if (Test-Path $tellDir) { Remove-Item -Recurse -Force $tellDir }
    $script:setupStarted = $true
    $r = Invoke-Tell $setup @('--silent')
    Assert ($r.ExitCode -eq 0) "Release-Setup.exe endet mit $($r.ExitCode): $($r.Output)"
    Assert (Test-Path $installedExe) "$installedExe fehlt nach dem Release-Setup"
    # Setup startet Tell; ohne Stopp suchte dessen Update-Timer nach einer Minute selbst im echten Feed
    Stop-E2ETell
}
function Uninstall-Release {
    $updateExe = Join-Path $localAppData 'Tell\Update.exe'
    Assert (Test-Path $updateExe) "$updateExe fehlt"
    $r = Invoke-Tell $updateExe @('--uninstall', '--silent')
    $deadline = (Get-Date).AddSeconds(60)
    while ((Test-Path $installedExe) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
    Assert (-not (Test-Path $installedExe)) 'tell.exe liegt nach der Deinstallation noch da'
    $data = Join-Path $localAppData 'TellData'
    if (Test-Path $data) { Remove-Item -Recurse -Force $data }
    "Exit $($r.ExitCode)"
}

# Eine Anfrage an den RPC-Server der Probe, mit Antwortzeit. Host-Kopf optional, um die Origin-Sperre zu prüfen.
function Invoke-Rpc([string] $Base, [string] $Method, [string] $Path, [string] $Token = '', [string] $Body = '', [string] $HostHeader = '') {
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    try {
        $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), ($Base + $Path))
        if ($Token) { $null = $request.Headers.TryAddWithoutValidation('X-Tell-Token', $Token) }
        if ($HostHeader) { $request.Headers.Host = $HostHeader }
        if ($Body) { $request.Content = New-Object System.Net.Http.StringContent($Body, [System.Text.Encoding]::UTF8, 'application/json') }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $ms = $sw.Elapsed.TotalMilliseconds
        $json = $null
        try { $json = $text | ConvertFrom-Json } catch { }
        [pscustomobject]@{ Status = [int]$response.StatusCode; Text = $text; Json = $json; Ms = [math]::Round($ms, 1); ContentType = "$($response.Content.Headers.ContentType)" }
    } finally { $client.Dispose() }
}

# CPU und Speicher eines laufenden Prozesses über ein Zeitfenster im Leerlauf (nichts wird währenddessen angefragt)
function Measure-Idle([int] $ProcessId, [int] $Seconds = 10) {
    $p = Get-Process -Id $ProcessId -ErrorAction Stop
    $cpu0 = $p.TotalProcessorTime.TotalSeconds
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Seconds $Seconds
    $p.Refresh()
    $elapsed = $sw.Elapsed.TotalSeconds
    $cpu = $p.TotalProcessorTime.TotalSeconds - $cpu0
    $cores = [Environment]::ProcessorCount
    [ordered]@{
        window_s = [math]::Round($elapsed, 2)
        cpu_seconds = [math]::Round($cpu, 3)
        cpu_percent_of_one_core = [math]::Round(100 * $cpu / $elapsed, 3)
        cpu_percent_of_machine = [math]::Round(100 * $cpu / $elapsed / $cores, 3)
        cores = $cores
        working_set_mb = [math]::Round($p.WorkingSet64 / 1MB, 1)
        private_mb = [math]::Round($p.PrivateMemorySize64 / 1MB, 1)
        peak_working_set_mb = [math]::Round($p.PeakWorkingSet64 / 1MB, 1)
        threads = $p.Threads.Count
    }
}

# Grobe Bildkennzahlen eines Screenshots: Größe, mittlere Helligkeit (0 bis 255) und Streuung (0 = einfarbige Fläche)
function Get-ImageStats([string] $Png) {
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap($Png)
    try {
        $values = New-Object System.Collections.Generic.List[double]
        $stepX = [Math]::Max(1, [int]($bmp.Width / 48))
        $stepY = [Math]::Max(1, [int]($bmp.Height / 32))
        for ($y = 0; $y -lt $bmp.Height; $y += $stepY) {
            for ($x = 0; $x -lt $bmp.Width; $x += $stepX) {
                $c = $bmp.GetPixel($x, $y)
                $values.Add(0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B)
            }
        }
        $mean = ($values | Measure-Object -Average).Average
        $var = ($values | ForEach-Object { ($_ - $mean) * ($_ - $mean) } | Measure-Object -Average).Average
        [pscustomobject]@{ Width = $bmp.Width; Height = $bmp.Height; Mean = [math]::Round($mean, 1); StdDev = [math]::Round([math]::Sqrt($var), 1) }
    } finally { $bmp.Dispose() }
}

# Wartet, bis die Datei fertig auf der Platte liegt: Größe > 0, seit der letzten Runde gleich, und niemand schreibt noch.
# Im erhöhten Admin-Kontext endet Edge nach ~0,2 s, das Bild kommt erst Sekunden später: nach dem Ende gelten noch $GraceSec.
function Wait-FileWritten([string] $File, [scriptblock] $Exited, [int] $TimeoutSec = 90, [int] $GraceSec = 15) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $ended = $false
    $last = -1
    while ((Get-Date) -lt $deadline) {
        if (-not $ended -and (& $Exited)) {
            $ended = $true
            $grace = (Get-Date).AddSeconds($GraceSec)
            if ($grace -lt $deadline) { $deadline = $grace }
        }
        $item = Get-Item $File -ErrorAction SilentlyContinue
        $size = if ($item) { $item.Length } else { 0 }
        if ($size -gt 0 -and $size -eq $last) {
            # Öffnen ohne Schreibfreigabe scheitert, solange noch jemand schreibt
            try { [IO.File]::Open($File, 'Open', 'Read', 'Read').Dispose(); return $true } catch { }
        }
        $last = $size
        Start-Sleep -Milliseconds 250
    }
    $false
}

# Echter Browser (Edge headless) gegen die laufende Oberfläche; Edge steht auf jedem Windows-Runner und jedem Windows 11
function Save-Screenshot([string] $Url, [string] $File) {
    $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    Assert ($null -ne $edge) 'msedge.exe nicht gefunden'
    $profileDir = Join-Path $work ('edge-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force (Split-Path $File) | Out-Null
    Remove-Item $File -ErrorAction SilentlyContinue
    $edgeArgs = @('--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--hide-scrollbars',
        '--window-size=1200,820', '--virtual-time-budget=8000', ('--user-data-dir="{0}"' -f $profileDir), ('--screenshot="{0}"' -f $File), $Url)
    $process = Start-Process -FilePath $edge -ArgumentList $edgeArgs -PassThru -WindowStyle Hidden
    $null = $process.Handle
    $null = Wait-FileWritten $File { $process.HasExited }
    # Reste genau dieses Profils beenden, damit der Lauf-Ordner wieder frei wird
    Get-CimInstance Win32_Process -Filter "Name = 'msedge.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($profileDir) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Assert ((Test-Path $File) -and (Get-Item $File).Length -gt 1000) "kein Screenshot entstanden: $File"
}

# HKLM-Stellen, an die sich Installer üblicherweise schreiben
$hklmKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
)
# Jeder Schlüssel darunter mit allen Wertnamen, Typen und Daten: auch ein geänderter Wert in einem bestehenden Schlüssel
# (z. B. ein umgebogener Run-Eintrag) fällt auf.
function Get-HklmSnapshot {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('HKLM')
    foreach ($root in $hklmKeys) {
        if (-not (Test-Path $root)) { continue }
        $keys = @(Get-Item $root) + @(Get-ChildItem $root -Recurse -ErrorAction SilentlyContinue)
        foreach ($key in $keys) {
            $lines.Add($key.Name)
            foreach ($name in $key.GetValueNames()) {
                $value = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                $data = if ($value -is [byte[]]) { [BitConverter]::ToString($value) } elseif ($value -is [array]) { $value -join '|' } else { "$value" }
                $lines.Add(('{0}!{1}={2}:{3}' -f $key.Name, $name, $key.GetValueKind($name), $data))
            }
        }
    }
    , @($lines | Sort-Object)
}
$hklmBefore = Get-HklmSnapshot
if ($RecordVideo) { Start-VideoRecording }
$programFilesBefore = (Get-ChildItem $env:ProgramFiles, ${env:ProgramFiles(x86)} -Directory -Filter 'Tell*' -ErrorAction SilentlyContinue | Measure-Object).Count

try {
    # --- 1. Portable
    $portable = Join-Path $work 'Tell Portable'
    Expand-Archive -Path $PortableZip -DestinationPath $portable
    if (-not $AsCurrentUser) { icacls $portable /grant "${userName}:(OI)(CI)M" /T | Out-Null }
    $portableExe = Join-Path $portable 'current\tell.exe'
    Step 'portable: Selbsttest als Standardbenutzer' {
        Assert (Test-Path $portableExe) "tell.exe fehlt im Zip ($portableExe)"
        Assert (Test-Path (Join-Path $portable 'portable.flag')) 'portable.flag fehlt in der Wurzel des Zips'
        $s = Invoke-TellJson $portableExe @('win-selftest', '--json')
        Assert ($s.mode -eq 'portable') "mode = $($s.mode)"
        Assert (-not $s.elevated) 'Tell läuft erhöht'
        Assert ($s.home -eq (Join-Path $portable 'TellData')) "home = $($s.home)"
        Assert $s.ok ("Selbsttest: " + (Get-SelftestProblems $s))
        "home $($s.home)"
    }
    Step 'portable: Umlaute durch die Nachbearbeitung' {
        $p = Invoke-TellJson $portableExe @('postprocess', '--text', 'das kostet fünf Euro für Müller und Söhne, Maß und Größe', '--json')
        foreach ($c in 'ü', 'ö', 'ß') { Assert ($p.text.Contains($c)) "'$c' fehlt in: $($p.text)" }
        $p.text
    }
    Step 'portable: nichts außerhalb des Ordners' {
        foreach ($outside in (Join-Path $localAppData 'Tell'), (Join-Path $localAppData 'TellData'), (Join-Path $roaming 'Tell')) {
            Assert (-not (Test-Path $outside)) "$outside wurde angelegt"
        }
        "TellData: " + ((Get-ChildItem (Join-Path $portable 'TellData') -Recurse -File | Measure-Object).Count) + ' Dateien'
    }
    if ($ModelDir) {
        Step 'portable: echte Erkennung mit Parakeet' {
            $source = Get-ChildItem (Join-Path $ModelDir 'test_wavs') -Filter '*.wav' | Select-Object -First 1
            Assert ($null -ne $source) "keine WAV in $ModelDir\test_wavs"
            $wav = Join-Path $work 'probe.wav'
            Convert-WavTo16k $source.FullName $wav
            # Offline-Paket: Modell neben tell.exe. Schlankes Paket: Modell im Datenordner wie nach dem Erststart-Download.
            # doctor findet es an beiden Orten ohne Einstellung.
            $bundled = Join-Path $portable (Join-Path 'current\models' (Split-Path $ModelDir -Leaf))
            $where = '*\current\models\*'
            if (-not (Test-Path (Join-Path $bundled 'tokens.txt'))) {
                Assert (-not (Test-Path (Join-Path $portable 'current\models'))) 'halbes Modell im schlanken Paket'
                $bundled = Install-ModelLikeFirstRun (Join-Path $portable 'TellData')
                $where = '*\TellData\models\*'
            }
            $d = Invoke-TellJson $portableExe @('doctor', '--json')
            Assert ($d.model.present -and $d.model.dir -like $where) "doctor findet das Modell nicht ($where): $($d.model | ConvertTo-Json -Compress)"
            Invoke-Tell $portableExe @('config', 'set', 'model-dir', $bundled, '--json') | Out-Null
            $t = Invoke-TellJson $portableExe @('transcribe', $wav, '--json')
            Assert ($t.ok -and $t.text.Trim().Length -gt 0) "kein Text: $($t | ConvertTo-Json -Compress)"
            "{0:N2} s Audio in {1:N0} ms: {2}" -f $t.seconds, $t.elapsed_ms, $t.text
        }
    }

    # --- 2. Setup.exe ohne Administratorrechte
    $installedExe = Join-Path $localAppData 'Tell\current\tell.exe'
    Step 'setup: stille Installation als Standardbenutzer' {
        $setup = Join-Path $work 'Tell-win-x64-Setup.exe'
        Copy-Item $SetupExe $setup
        Assert (-not (Test-Path (Join-Path $localAppData 'Tell'))) "$localAppData\Tell existiert schon; dieser Lauf installiert nicht darüber"
        $script:setupStarted = $true
        $r = Invoke-Tell $setup @('--silent')
        Assert ($r.ExitCode -eq 0) "Setup.exe endet mit $($r.ExitCode): $($r.Output)"
        Assert (Test-Path $installedExe) "$installedExe fehlt"
        $installedExe
    }
    # Setup startet Tell nach der Installation; für die weiteren Schritte darf diese Instanz nicht laufen.
    Stop-E2ETell
    Step 'setup: Selbsttest der installierten Fassung' {
        $s = Invoke-TellJson $installedExe @('win-selftest', '--json')
        Assert ($s.mode -eq 'installed') "mode = $($s.mode)"
        Assert (-not $s.elevated) 'Tell läuft erhöht'
        # Daten neben dem Programmordner: die Deinstallation löscht %LocalAppData%\Tell ganz
        Assert ($s.home -eq (Join-Path $localAppData 'TellData')) "home = $($s.home)"
        Assert $s.ok ("Selbsttest: " + (Get-SelftestProblems $s))
        Assert ((Get-Check $s 'package').ok) 'läuft nicht als Velopack-Paket'
        (Get-Check $s 'package').detail
    }

    Step 'setup: Tell-Symbol in tell.exe, Setup.exe und Startmenü' {
        $exeIcons = Get-IconCount $installedExe
        Assert ($exeIcons -ge 1) "tell.exe ohne Symbol ($exeIcons)"
        $setupIcons = Get-IconCount (Resolve-Path $SetupExe).Path
        Assert ($setupIcons -ge 1) "Setup.exe ohne Symbol ($setupIcons)"
        # Velopack legt die Verknüpfung im Startmenü des installierenden Benutzers an (Roaming neben $localAppData)
        $programs = Join-Path (Split-Path $localAppData -Parent) 'Roaming\Microsoft\Windows\Start Menu\Programs'
        $lnk = Get-ChildItem $programs -Filter 'Tell*.lnk' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        Assert ($null -ne $lnk) "keine Tell-Verknüpfung unter $programs"
        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk.FullName)
        $iconFile = ($shortcut.IconLocation -split ',')[0]
        if (-not $iconFile) { $iconFile = $shortcut.TargetPath }
        $iconFile = [Environment]::ExpandEnvironmentVariables($iconFile)
        $lnkIcons = Get-IconCount $iconFile
        Assert ($lnkIcons -ge 1) "Verknüpfung $($lnk.Name) zeigt auf $iconFile ohne Symbol ($lnkIcons)"
        "tell.exe $exeIcons, Setup.exe $setupIcons, $($lnk.Name) → $(Split-Path $iconFile -Leaf) $lnkIcons"
    }

    # --- Umzug: ältere Versionen schrieben Aufnahmen in den Programmordner, den die Deinstallation löscht
    $legacyWav = 'data\recordings\rec-20250101-120000-a1b2c3d4.wav'
    $legacyRef = Join-Path $work 'alte-aufnahme.wav'
    [System.IO.File]::WriteAllBytes($legacyRef, [byte[]](0x52, 0x49, 0x46, 0x46) + [System.Text.Encoding]::UTF8.GetBytes("alte Aufnahme $runId"))
    $legacyHash = (Get-FileHash $legacyRef).Hash
    Step 'umzug: alte Aufnahme aus dem Programmordner landet unverändert in TellData' {
        $old = Join-Path $localAppData (Join-Path 'Tell' $legacyWav)
        New-Item -ItemType Directory -Force (Split-Path $old) | Out-Null
        Copy-Item $legacyRef $old
        if (-not $AsCurrentUser) { icacls (Join-Path $localAppData 'Tell\data') /grant "${userName}:(OI)(CI)F" /T | Out-Null }
        $null = Invoke-TellJson $installedExe @('status', '--json')
        $new = Join-Path $localAppData (Join-Path 'TellData' $legacyWav)
        Assert (Test-Path $new) "$new fehlt nach dem Umzug"
        Assert ((Get-FileHash $new).Hash -eq $legacyHash) 'Inhalt der umgezogenen Aufnahme stimmt nicht'
        Assert (-not (Test-Path (Join-Path $localAppData 'Tell\data'))) 'alter Datenordner liegt noch im Programmordner'
        "$legacyWav umgezogen, Inhalt gleich"
    }

    # --- 3. Update im Benutzerbereich
    if ($UpdateFeed -and $UpdateVersion) {
        Step "update: $UpdateVersion laden und beim nächsten Start einspielen" {
            # Kopie im Arbeitsordner: das .nupkg aus dem Bau hat geschützte Rechte, icacls /T erreicht es nicht
            $feed = Join-Path $work 'feed'
            Copy-Item $UpdateFeed $feed -Recurse
            # Nur Prüfbauten nehmen eine Quelle an, und nur für genau diesen Aufruf; Release-Fassungen lehnen --feed ab.
            $u = Invoke-TellJson $installedExe @('win-update', '--feed', $feed)
            $locked = ($u.PSObject.Properties.Name -contains 'error') -and $u.error.code -eq 'feed_locked'
            Assert (-not $locked) 'Diese Fassung ist ein Release-Bau und lehnt --feed ab. Für den Update-Schritt Setup und Feed aus einem Prüfbau bauen (--features sherpa,test-update-feed).' 
            # Ein Prüfbau hängt seinen Hinweis an: „0.6.1 (interner Prüfbau, unsigniert)“
            $found = ("$(Get-Prop $u 'version')" -split ' ')[0]
            Assert ((Get-Prop $u 'state') -eq 'downloaded' -and $found -eq $UpdateVersion) "win-update: $($u | ConvertTo-Json -Compress)"
            # Der nächste Start spielt das Paket ein und startet neu; während Update.exe tauscht, liefert tell.exe ggf. leer.
            $deadline = (Get-Date).AddSeconds(120)
            $package = ''
            do {
                Start-Sleep -Seconds 3
                try {
                    $s = Invoke-TellJson $installedExe @('win-selftest', '--json')
                    if ($null -ne $s -and ($s.PSObject.Properties.Name -contains 'checks')) {
                        $c = Get-Check $s 'package'
                        if ($null -ne $c) { $package = "$($c.detail)" }
                    }
                } catch { }
            } until ($package -match [regex]::Escape($UpdateVersion) -or (Get-Date) -gt $deadline)
            Assert ($package -match [regex]::Escape($UpdateVersion)) "Version nach dem Update: $package"
            $package
        }
        Stop-E2ETell
    }

    # --- 4. Maschinenweite Spuren
    Step 'kein Schreibzugriff auf HKLM oder Program Files' {
        $changes = @(Compare-Object -ReferenceObject $hklmBefore -DifferenceObject (Get-HklmSnapshot) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
        Assert ($changes.Count -eq 0) ("HKLM hat sich verändert ($($changes.Count) Zeilen): " + (($changes | Select-Object -First 8) -join ' ; '))
        $now = (Get-ChildItem $env:ProgramFiles, ${env:ProgramFiles(x86)} -Directory -Filter 'Tell*' -ErrorAction SilentlyContinue | Measure-Object).Count
        Assert ($now -eq $programFilesBefore) 'Unter Program Files liegt ein Tell-Ordner'
        "$($hklmBefore.Count - 1) Schlüssel und Werte unter $($hklmKeys.Count) Wurzeln unverändert"
    }

    # --- 5. Deinstallation
    Step 'deinstallation als Standardbenutzer' {
        Assert $script:setupStarted 'Dieser Lauf hat nichts installiert; es wird nichts deinstalliert.'
        $updateExe = Join-Path $localAppData 'Tell\Update.exe'
        Assert (Test-Path $updateExe) "$updateExe fehlt"
        $r = Invoke-Tell $updateExe @('--uninstall', '--silent')
        Start-Sleep -Seconds 5
        Assert (-not (Test-Path $installedExe)) 'tell.exe liegt nach der Deinstallation noch da'
        $data = Join-Path $localAppData 'TellData'
        Assert (Test-Path $data) "Verlauf und Einstellungen ($data) sind mit der Deinstallation verschwunden"
        $kept = Join-Path $data $legacyWav
        Assert ((Test-Path $kept) -and (Get-FileHash $kept).Hash -eq $legacyHash) "Aufnahme $legacyWav ist nach der Deinstallation weg oder verändert"
        # Der Lauf hat den Ordner selbst angelegt (vorher geprüft) und räumt ihn wieder weg.
        Remove-Item -Recurse -Force $data
        "Exit $($r.ExitCode); Programm entfernt, Nutzerdaten blieben bis zum Aufräumen erhalten"
    }

    # --- 6. Live-Phase: die echte Release-Fassung (ohne test-update-feed) gegen echte Dienste, ohne Tasten, Klicks und Einfügen
    if ($ReleaseSetupExe) {
        $tellHome = Join-Path $localAppData 'TellData'
        $liveFeed = 'https://usetell.app/updates/win-x64'
        $script:dictation = $null
        $script:probe = $null
        $script:receiverOut = $null
        try {
            Step 'live: Release-Setup installieren und als Release-Bau erkennen' {
                Install-Release
                $s = Invoke-TellJson $installedExe @('win-selftest', '--json')
                Assert ($s.mode -eq 'installed') "mode = $($s.mode)"
                Assert (-not $s.elevated) 'Tell läuft erhöht'
                Assert ((Get-Check $s 'package').ok) 'läuft nicht als Velopack-Paket'
                # Beweis, dass dies kein Prüfbau ist: ein Prüfbau (test-update-feed) nähme --feed an
                $locked = Invoke-Tell $installedExe @('win-update', '--feed', "$work\nirgendwo")
                $lockedJson = try { $locked.Output | ConvertFrom-Json } catch { $null }
                Assert ($locked.ExitCode -eq 2 -and (Get-Prop (Get-Prop $lockedJson 'error') 'code') -eq 'feed_locked') "Das Setup stammt nicht aus einem Release-Bau (win-update --feed: Exit $($locked.ExitCode) $($locked.Output))"
                $script:live['release'] = [ordered]@{
                    package = (Get-Check $s 'package').detail
                    file_version = (Get-Item $installedExe).VersionInfo.ProductVersion
                    selftest_ok = [bool]$s.ok
                    feed_flag_locked = $true
                }
                (Get-Check $s 'package').detail
            }

            if ($ModelDir) {
                Step 'live: Sprachmodell bereitstellen (Offline-Paket: im Paket; schlank: wie nach dem Erststart-Download)' {
                    $inPackage = Join-Path $localAppData (Join-Path 'Tell\current\models' (Split-Path $ModelDir -Leaf))
                    if (Test-Path (Join-Path $inPackage 'tokens.txt')) { return "im Paket: $inPackage" }
                    $null = Invoke-TellJson $installedExe @('status', '--json')   # legt den Datenordner an
                    $target = Install-ModelLikeFirstRun $tellHome
                    $script:live['model_source'] = 'first-run-layout'
                    "schlankes Paket, Modell in $target"
                }
            }
            Step "live: win-update gegen den echten Feed $liveFeed (WinHTTP, Windows-Zertifikatsspeicher, Weiterleitungen)" {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-Tell $installedExe @('win-update') @{} 1200
                $seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
                $u = try { $r.Output | ConvertFrom-Json } catch { throw "Keine JSON-Ausgabe von win-update (Exit $($r.ExitCode)): $($r.Output)" }
                $script:live['update_cli'] = [ordered]@{
                    exit_code = $r.ExitCode; ok = (Get-Prop $u 'ok'); state = (Get-Prop $u 'state'); version = (Get-Prop $u 'version')
                    feed = (Get-Prop $u 'feed'); seconds = $seconds; error = (Get-Prop $u 'error')
                }
                Assert ($r.ExitCode -eq 0 -and (Get-Prop $u 'ok') -eq $true) "win-update: Exit $($r.ExitCode): $($r.Output)"
                Assert ((Get-Prop $u 'feed') -eq $liveFeed) "Feed = $(Get-Prop $u 'feed')"
                Assert (@('up_to_date', 'downloaded') -contains (Get-Prop $u 'state')) "Zustand $(Get-Prop $u 'state')"
                "$(Get-Prop $u 'state') $(Get-Prop $u 'version') in $seconds s"
            }
            # Ein geladenes Paket spielt jeder nächste Start von tell.exe ein und startet neu: für die weiteren Schritte frisch installieren
            if ($script:live['update_cli'] -and $script:live['update_cli']['state'] -eq 'downloaded') {
                Step 'live: frische Installation nach geladenem Update (sonst spielte der nächste Start es ein)' {
                    Stop-E2ETell
                    $null = Uninstall-Release
                    Install-Release
                    'neu installiert'
                }
            }

            # --- Verlauf (tell history --json): Opt-in aus, dann ein echtes Diktat, dann Opt-in an
            Step 'live: tell history --json ohne Freigabe (Opt-in aus)' {
                $null = Invoke-TellJson $installedExe @('status', '--json')   # legt den Datenordner an
                $h = Invoke-TellJson $installedExe @('history', '--json')
                $script:live['history_off'] = [ordered]@{ enabled = (Get-Prop $h 'enabled'); count = (Get-Prop $h 'count') }
                Assert ((Get-Prop $h 'ok') -eq $true -and (Get-Prop $h 'enabled') -eq $false -and (Get-Prop $h 'count') -eq 0) "history ohne Freigabe: $($h | ConvertTo-Json -Compress)"
                'enabled=false, count=0'
            }
            if ($ModelDir) {
                Step 'live: echtes Diktat aus einem Testclip (Aufnahme, Erkennung mit Parakeet, Text gesichert über recover --transcribe)' {
                    $source = Get-ChildItem (Join-Path $ModelDir 'test_wavs') -Filter '*.wav' | Select-Object -First 1
                    Assert ($null -ne $source) "keine WAV in $ModelDir\test_wavs"
                    $recordings = Join-Path $tellHome 'data\recordings'
                    New-Item -ItemType Directory -Force $recordings | Out-Null
                    $id = 'rec-{0}-{1}' -f (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8)
                    Convert-WavTo16k $source.FullName (Join-Path $recordings "$id.wav")
                    $r = Invoke-TellJson $installedExe @('recover', '--transcribe', '--json')
                    Assert ((Get-Prop $r 'ok') -eq $true -and (Get-Prop $r 'transcribed') -ge 1) "recover --transcribe: $($r | ConvertTo-Json -Compress -Depth 4)"
                    $txt = Join-Path $recordings "$id.txt"
                    Assert (Test-Path $txt) "$txt fehlt: der Text wurde nicht gesichert"
                    $text = (Get-Content $txt -Raw -Encoding utf8).Trim()
                    Assert ($text.Length -gt 0) 'gesicherter Text ist leer'
                    $script:dictation = [pscustomobject]@{ Id = $id; Text = $text }
                    $script:live['dictation'] = [ordered]@{ id = $id; chars = $text.Length; source_clip = $source.Name }
                    "$id ($($text.Length) Zeichen): $text"
                }
                Step 'live: tell history --json mit Freigabe an liefert das echte Diktat' {
                    Assert ($null -ne $script:dictation) 'kein Diktat vorhanden (Schritt davor fehlgeschlagen)'
                    [System.IO.File]::WriteAllText((Join-Path $tellHome 'mcp-access.json'), '{"dictations": true}', (New-Object System.Text.UTF8Encoding($false)))
                    $h = Invoke-TellJson $installedExe @('history', '--json')
                    Assert ((Get-Prop $h 'enabled') -eq $true -and (Get-Prop $h 'count') -ge 1) "history mit Freigabe: $($h | ConvertTo-Json -Compress -Depth 4)"
                    $item = @($h.dictations) | Where-Object { $_.id -eq $script:dictation.Id } | Select-Object -First 1
                    Assert ($null -ne $item) "Diktat $($script:dictation.Id) fehlt in tell history"
                    Assert ($item.text.Trim() -eq $script:dictation.Text) "Text weicht ab: history '$($item.text)' gegen recover '$($script:dictation.Text)'"
                    $word = ([regex]::Matches($script:dictation.Text, '[A-Za-zÄÖÜäöüß]{4,}') | ForEach-Object Value | Sort-Object Length -Descending | Select-Object -First 1)
                    $found = $null
                    if ($word) {
                        $q = Invoke-TellJson $installedExe @('history', '--query', "$word".ToUpperInvariant(), '--json')
                        $found = Get-Prop $q 'count'
                        Assert ($found -ge 1) "--query $word findet das Diktat nicht"
                    }
                    $script:live['history_on'] = [ordered]@{ enabled = $true; count = $h.count; text = $item.text; at = (Get-Prop $item 'at'); query_word = $word; query_count = $found }
                    "enabled=true, count=$($h.count), Text gleich"
                }
            }

            # --- Webhook: echter Loopback-Empfänger, Signatur unabhängig in Python geprüft
            Step 'live: tell webhook test gegen einen Loopback-Empfänger (X-Tell-Signature-256 HMAC-SHA256 in Python geprüft)' {
                $python = (Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1)
                Assert ($null -ne $python) 'python nicht gefunden (der Empfänger ist ein kleines Python-Skript)'
                $secretFile = Join-Path $tellHome 'webhook-secrets\e2e-secret'
                New-Item -ItemType Directory -Force (Split-Path $secretFile) | Out-Null
                $secret = -join (1..48 | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
                [System.IO.File]::WriteAllBytes($secretFile, [System.Text.Encoding]::ASCII.GetBytes($secret))
                # Nur Benutzer und Administratoren dürfen das Secret lesen (Windows-Entsprechung zu 0600)
                if ($AsCurrentUser) { icacls $secretFile /inheritance:r /grant:r "${env:USERNAME}:(F)" | Out-Null }
                else { icacls $secretFile /inheritance:r /grant:r "${userName}:(R)" "BUILTIN\Administrators:(F)" | Out-Null }
                $portFile = Join-Path $work 'webhook-port.txt'
                $received = Join-Path $work 'webhook-received.json'
                $script:receiverOut = $received
                Remove-Item $portFile, $received -ErrorAction SilentlyContinue
                $rxArgs = @('-I', ('"{0}"' -f (Join-Path $PSScriptRoot 'webhook-receiver.py')), '--secret-file', ('"{0}"' -f $secretFile),
                    '--portfile', ('"{0}"' -f $portFile), '--out', ('"{0}"' -f $received), '--max-seconds', '900')
                $rx = Start-Process -FilePath $python.Source -ArgumentList $rxArgs -PassThru -WindowStyle Hidden
                $script:background.Add($rx.Id)
                $deadline = (Get-Date).AddSeconds(30)
                while (-not (Test-Path $portFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
                Assert (Test-Path $portFile) 'Der Webhook-Empfänger meldet keinen Port'
                $port = [int](Get-Content $portFile -Raw).Trim()
                $config = [ordered]@{ schema = 1; source_device = 'tell-windows-e2e'; endpoints = @(
                    [ordered]@{ id = 'e2e-loopback'; url = "http://127.0.0.1:$port/hook"; events = @('dictation.created'); payload_mode = 'id_only'; enabled = $true; secret_ref = 'e2e-secret' }) }
                [System.IO.File]::WriteAllText((Join-Path $tellHome 'webhooks.json'), ($config | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))

                $w = Invoke-TellJson $installedExe @('webhook', 'test', 'e2e-loopback', '--json')
                Assert ((Get-Prop $w 'ok') -eq $true -and (Get-Prop $w 'delivered') -eq $true -and (Get-Prop $w 'http_code') -eq 200) "webhook test: $($w | ConvertTo-Json -Compress)"
                $deadline = (Get-Date).AddSeconds(15)
                $records = @()
                do {
                    Start-Sleep -Milliseconds 300
                    if (Test-Path $received) { try { $records = @(Get-Content $received -Raw | ConvertFrom-Json) } catch { } }
                } until ($records.Count -ge 1 -or (Get-Date) -gt $deadline)
                Assert ($records.Count -ge 1) 'Der Empfänger hat keine Anfrage bekommen'
                $rec = $records[0]
                Assert ($rec.event -eq 'webhook.test') "X-Tell-Event = $($rec.event)"
                Assert ($rec.signature -eq 'VALID') "X-Tell-Signature-256 = $($rec.signature)"
                Assert ($rec.fresh -eq $true) 'X-Tell-Timestamp ist nicht frisch'
                Assert ($rec.schema -eq 'tell.event.v1') "schema = $($rec.schema)"
                $status = Invoke-TellJson $installedExe @('webhook', 'status', '--json')
                $endpoint = @($status.endpoints) | Select-Object -First 1
                Assert ((Get-Prop $endpoint 'secret') -eq 'ok') "webhook status: Secret $(Get-Prop $endpoint 'secret')"
                $script:live['webhook'] = [ordered]@{ http_code = $w.http_code; millis = (Get-Prop $w 'millis'); event = $rec.event; signature = $rec.signature; fresh = $rec.fresh; schema = $rec.schema; user_agent = $rec.user_agent; requests = $records.Count }
                "HTTP $($w.http_code) in $($w.millis) ms, Signatur $($rec.signature)"
            }
            Step 'live: tell webhook test lehnt eine gesperrte Adresse ab (Cloud-Metadata, kein Netzaufruf)' {
                Assert ($null -ne $script:receiverOut) 'Der Empfänger lief nicht (Schritt davor fehlgeschlagen)'
                $before = @(Get-Content $script:receiverOut -Raw | ConvertFrom-Json).Count
                $r = Invoke-Tell $installedExe @('webhook', 'test', 'http://169.254.169.254/latest', '--json')
                Assert ($r.ExitCode -ne 0) "gesperrte Adresse wurde nicht abgelehnt: $($r.Output)"
                $after = @(Get-Content $script:receiverOut -Raw | ConvertFrom-Json).Count
                Assert ($after -eq $before) 'Der Empfänger bekam eine Anfrage'
                "Exit $($r.ExitCode)"
            }

            # --- Echter RPC-Server der Release-Fassung. Ab hier startet kein weiterer tell.exe-Aufruf mehr, denn die Update-Suche
            #     kann ein Paket laden, das jeder nächste Start einspielt.
            Step 'live: echten RPC-Server starten (tell.exe win-rpc-probe, 127.0.0.1) und Modell laden' {
                $portFile = Join-Path $work 'rpc-probe.json'
                $probeOut = Join-Path $work 'rpc-probe-out.txt'
                Remove-Item $portFile -ErrorAction SilentlyContinue
                $params = New-TellLaunch $installedExe @('win-rpc-probe', $portFile, '--load-model', '--max-seconds', '1800') @{} $probeOut
                $wrapper = Start-Process @params
                $script:background.Add($wrapper.Id)
                $deadline = (Get-Date).AddSeconds(60)
                while (-not (Test-Path $portFile) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
                $out = if (Test-Path $probeOut) { Get-Content $probeOut -Raw } else { '' }
                Assert (Test-Path $portFile) "win-rpc-probe schreibt keine Portdatei. Ausgabe: $out"
                $info = Get-Content $portFile -Raw | ConvertFrom-Json
                $root = Invoke-Rpc $info.url 'GET' $info.uiPath
                $token = if ($root.Text -match 'name="tell-token" content="([0-9a-f]{64})"') { $Matches[1] } else { '' }
                Assert ($token.Length -eq 64) 'Sitzungs-Token fehlt im Fenster'
                $script:probe = [pscustomobject]@{ Url = $info.url; UiPath = $info.uiPath; ProcessId = [int]$info.pid; Token = $token }
                $started = Get-Date
                $deadline = $started.AddSeconds(240)
                $loaded = $false
                do {
                    $st = Invoke-Rpc $script:probe.Url 'GET' '/api/status' $token
                    $loaded = ($st.Status -eq 200 -and (Get-Prop $st.Json 'modelLoaded') -eq $true)
                    if (-not $loaded) { Start-Sleep -Seconds 2 }
                } until ($loaded -or (Get-Date) -gt $deadline)
                Assert $loaded "Das Sprachmodell lädt nicht innerhalb von 240 s: $($st.Text)"
                $loadSeconds = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
                $script:live['rpc_probe'] = [ordered]@{ url = $info.url; pid = $script:probe.ProcessId; model_load_seconds = $loadSeconds }
                "$($info.url) pid $($info.pid), Modell nach $loadSeconds s"
            }
            Step 'live: RPC GET / (Oberfläche), Token-Schutz und Origin-Sperre' {
                Assert ($null -ne $script:probe) 'Probe läuft nicht'
                $url = $script:probe.Url; $token = $script:probe.Token
                $root = Invoke-Rpc $url 'GET' $script:probe.UiPath
                Assert ($root.Status -eq 200 -and $root.ContentType -like 'text/html*' -and $root.Text.Length -gt 50000) "GET /: HTTP $($root.Status) $($root.ContentType) $($root.Text.Length) Bytes"
                Assert ($root.Text -notmatch '__TELL_TOKEN__') 'Platzhalter für das Token blieb im HTML stehen'
                $none = Invoke-Rpc $url 'GET' '/api/status'
                $wrong = Invoke-Rpc $url 'GET' '/api/status' ('0' * 64)
                $ok = Invoke-Rpc $url 'GET' '/api/status' $token
                $foreign = Invoke-Rpc $url 'GET' '/api/status' $token '' 'evil.example'
                Assert ($none.Status -eq 401) "/api/status ohne Token: HTTP $($none.Status)"
                Assert ($wrong.Status -eq 401) "/api/status mit falschem Token: HTTP $($wrong.Status)"
                Assert ($ok.Status -eq 200 -and (Get-Prop $ok.Json 'ok') -eq $true -and (Get-Prop $ok.Json 'platform') -eq 'windows') "/api/status mit Token: HTTP $($ok.Status) $($ok.Text)"
                Assert ($foreign.Status -eq 403) "fremder Host-Kopf: HTTP $($foreign.Status)"
                $script:live['rpc_auth'] = [ordered]@{ root_status = $root.Status; root_bytes = $root.Text.Length; api_without_token = $none.Status; api_wrong_token = $wrong.Status; api_with_token = $ok.Status; foreign_host = $foreign.Status; version = (Get-Prop $ok.Json 'version'); mode = (Get-Prop $ok.Json 'mode'); status_ms = $ok.Ms }
                "/ 200 ($($root.Text.Length) Bytes), api ohne Token 401, falsches Token 401, mit Token 200, fremder Host 403; Version $(Get-Prop $ok.Json 'version')"
            }
            Step 'live: Leerlauf von CPU und RAM des echten tell.exe (10 s, Modell geladen, keine Anfragen)' {
                Assert ($null -ne $script:probe) 'Probe läuft nicht'
                Start-Sleep -Seconds 15   # das Laden des Modells ausklingen lassen
                $idle = Measure-Idle $script:probe.ProcessId 10
                $script:live['idle'] = $idle
                "CPU $($idle.cpu_percent_of_one_core) % eines Kerns ($($idle.cpu_percent_of_machine) % der Maschine), RAM $($idle.working_set_mb) MB (privat $($idle.private_mb) MB), $($idle.threads) Threads"
            }
            Step 'live: Update-Suche über RPC blockiert nichts (POST /api/update/check < 500 ms, mic-level und status sofort, dann Status bis Ende)' {
                Assert ($null -ne $script:probe) 'Probe läuft nicht'
                $url = $script:probe.Url; $token = $script:probe.Token
                $post = Invoke-Rpc $url 'POST' '/api/update/check' $token
                $mic = Invoke-Rpc $url 'GET' '/api/mic-level' $token
                $stat = Invoke-Rpc $url 'GET' '/api/status' $token
                $again = Invoke-Rpc $url 'POST' '/api/update/check' $token
                Assert ($post.Status -eq 200 -and (Get-Prop $post.Json 'ok') -eq $true) "POST /api/update/check: HTTP $($post.Status) $($post.Text)"
                Assert ($post.Ms -lt 500) "POST /api/update/check brauchte $($post.Ms) ms"
                Assert ($stat.Status -eq 200 -and $stat.Ms -lt 500) "GET /api/status während der Suche: HTTP $($stat.Status) in $($stat.Ms) ms"
                # Ohne Audiogerät (Runner) darf mic-level mit einem Fehlerstatus antworten, aber nie hängen
                Assert ($mic.Ms -lt 1000) "GET /api/mic-level brauchte $($mic.Ms) ms (HTTP $($mic.Status))"
                $during = Get-Prop (Get-Prop $stat.Json 'update') 'state'
                $maxPoll = 0.0; $maxProgress = 0; $final = $null
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $deadline = (Get-Date).AddSeconds(1200)
                do {
                    Start-Sleep -Seconds 2
                    $poll = Invoke-Rpc $url 'GET' '/api/update/status' $token
                    $maxPoll = [math]::Max($maxPoll, $poll.Ms)
                    $state = Get-Prop $poll.Json 'state'
                    $progress = Get-Prop $poll.Json 'progress'
                    if ($null -ne $progress) { $maxProgress = [math]::Max($maxProgress, [double]$progress) }
                    if ($state -eq 'error') { throw "Update-Suche über RPC endet mit error: $(Get-Prop $poll.Json 'detail')" }
                    if (@('upToDate', 'downloaded', 'notPackaged') -contains $state) { $final = $poll.Json }
                } until ($null -ne $final -or (Get-Date) -gt $deadline)
                Assert ($null -ne $final) 'Update-Suche über RPC endet nicht innerhalb von 1200 s'
                Assert ($maxPoll -lt 1000) "GET /api/update/status brauchte bis zu $maxPoll ms"
                $seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
                $script:live['rpc_update'] = [ordered]@{
                    post_ms = $post.Ms; post_started = (Get-Prop $post.Json 'started'); second_post_started = (Get-Prop $again.Json 'started')
                    mic_level_ms = $mic.Ms; mic_level_http = $mic.Status; status_ms = $stat.Ms; status_update_state_during = $during
                    final_state = $final.state; final_version = (Get-Prop $final 'version'); seconds = $seconds
                    max_poll_ms = $maxPoll; max_progress = $maxProgress
                }
                "POST $($post.Ms) ms, mic-level $($mic.Ms) ms (HTTP $($mic.Status)), status $($stat.Ms) ms ($during), Ende $($final.state) nach $seconds s"
            }
            Step 'live: Liveness und kein hängender Zustand (20 Statusabfragen, nichts bleibt in recording/busy)' {
                Assert ($null -ne $script:probe) 'Probe läuft nicht'
                $url = $script:probe.Url; $token = $script:probe.Token
                $times = New-Object System.Collections.Generic.List[double]
                $last = $null
                for ($i = 0; $i -lt 20; $i++) {
                    $st = Invoke-Rpc $url 'GET' '/api/status' $token
                    Assert ($st.Status -eq 200) "GET /api/status #${i}: HTTP $($st.Status)"
                    $times.Add($st.Ms)
                    $last = $st.Json
                    Start-Sleep -Milliseconds 400
                }
                $max = ($times | Measure-Object -Maximum).Maximum
                Assert ($max -lt 1000) "GET /api/status brauchte bis zu $max ms"
                foreach ($flag in 'recording', 'busy', 'meetingActive') {
                    Assert ((Get-Prop $last $flag) -ne $true) "$flag hängt auf true: $($last | ConvertTo-Json -Compress -Depth 3)"
                }
                $pending = Get-Prop $last 'pending'
                Assert ($null -eq $pending -or $pending -eq 0) "offene Diktate bleiben liegen: pending=$pending"
                $updateState = Get-Prop (Get-Prop $last 'update') 'state'
                Assert (@('checking', 'downloading') -notcontains $updateState) "Update-Zustand hängt in $updateState"
                $script:live['liveness'] = [ordered]@{ status_calls = $times.Count; max_ms = $max; recording = (Get-Prop $last 'recording'); busy = (Get-Prop $last 'busy'); pending = $pending; update_state = $updateState }
                "20 Abfragen, max $max ms, recording/busy/meetingActive aus, pending $pending, Update $updateState"
            }
            if ($script:dictation) {
                Step 'live: RPC GET /api/history zeigt das echte Diktat' {
                    $h = Invoke-Rpc $script:probe.Url 'GET' '/api/history' $script:probe.Token
                    Assert ($h.Status -eq 200) "GET /api/history: HTTP $($h.Status)"
                    $item = @($h.Json.items) | Where-Object { $_.id -eq $script:dictation.Id } | Select-Object -First 1
                    Assert ($null -ne $item) "Diktat $($script:dictation.Id) fehlt im Verlauf der Oberfläche"
                    "$(@($h.Json.items).Count) Einträge"
                }
            }
            Step 'live: Screenshots der laufenden Oberfläche (Edge headless 1200x820, Dark und Light, Einstellungen und Verlauf)' {
                Assert ($null -ne $script:probe) 'Probe läuft nicht'
                $url = $script:probe.Url; $token = $script:probe.Token
                $dir = if ($ScreenshotDir) { $ScreenshotDir } else { Join-Path $work 'win-e2e-screenshots' }
                New-Item -ItemType Directory -Force $dir | Out-Null
                $null = Invoke-Rpc $url 'POST' '/api/config' $token '{"onboardingDone":true}'
                $shots = New-Object System.Collections.Generic.List[object]
                $means = @{}
                foreach ($theme in 'dark', 'light') {
                    $set = Invoke-Rpc $url 'POST' '/api/config' $token ('{"theme":"' + $theme + '"}')
                    Assert ($set.Status -eq 200 -and (Get-Prop $set.Json 'theme') -eq $theme) "Theme $theme nicht gesetzt: HTTP $($set.Status) $($set.Text)"
                    foreach ($page in 'einstellungen', 'verlauf') {
                        $file = Join-Path $dir ("tell-windows-{0}-{1}.png" -f $page, $theme)
                        Save-Screenshot "$url$($script:probe.UiPath)#/$page" $file
                        $stats = Get-ImageStats $file
                        Assert ($stats.Width -ge 1000 -and $stats.Height -ge 700) "$file ist nur $($stats.Width)x$($stats.Height)"
                        Assert ($stats.StdDev -gt 4) "$file ist eine einfarbige Fläche (Streuung $($stats.StdDev))"
                        $means["$theme-$page"] = $stats.Mean
                        $shots.Add([ordered]@{ file = (Split-Path $file -Leaf); theme = $theme; page = $page; bytes = (Get-Item $file).Length; width = $stats.Width; height = $stats.Height; mean_luminance = $stats.Mean; stddev = $stats.StdDev })
                    }
                }
                foreach ($page in 'einstellungen', 'verlauf') {
                    $dark = $means["dark-$page"]; $light = $means["light-$page"]
                    Assert ($dark -lt $light - 40) "${page}: Dark ($dark) ist nicht dunkler als Light ($light)"
                }
                $script:live['screenshots'] = $shots.ToArray()
                "$($shots.Count) Screenshots in $dir"
            }
            if ($ModelDir) {
                Step 'live: Stuck-State der echten Tray-App (angefangene Aufnahme wird zugestellt, Pille verschwindet, Fenster hängt nie)' {
                    Stop-Background   # Probe beenden: jetzt läuft die echte App mit Pille und Tray
                    Stop-E2ETell
                    $source = Get-ChildItem (Join-Path $ModelDir 'test_wavs') -Filter '*.wav' | Select-Object -First 1
                    Assert ($null -ne $source) "keine WAV in $ModelDir\test_wavs"
                    $recordings = Join-Path $tellHome 'data\recordings'
                    New-Item -ItemType Directory -Force $recordings | Out-Null
                    # Wie nach einem Absturz mitten im Diktat: der nächste Start rettet und erkennt die Aufnahme, ohne einzufügen
                    $id = 'rec-{0}-{1}' -f (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8)
                    Convert-WavTo16k $source.FullName (Join-Path $recordings "$id.wav.part")
                    $txt = Join-Path $recordings "$id.txt"
                    $before = Get-Date
                    $params = New-TellLaunch $installedExe @() @{} (Join-Path $work 'tray-out.txt')
                    $wrapper = Start-Process @params
                    $script:background.Add($wrapper.Id)
                    $tray = $null
                    $deadline = (Get-Date).AddSeconds(30)
                    while (-not $tray -and (Get-Date) -lt $deadline) {
                        Start-Sleep -Milliseconds 300
                        $tray = Get-CimInstance Win32_Process -Filter "Name = 'tell.exe'" -ErrorAction SilentlyContinue |
                            Where-Object { $_.ExecutablePath -eq $installedExe -and $_.CreationDate -ge $before.AddSeconds(-2) } | Select-Object -First 1
                    }
                    Assert ($null -ne $tray) 'Tray-App startet nicht'
                    $pid_ = [uint32]$tray.ProcessId
                    $pill = [IntPtr]::Zero
                    $deadline = (Get-Date).AddSeconds(30)
                    while ($pill -eq [IntPtr]::Zero -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200; $pill = [Tell.Windows]::Find($pid_, 'TellPill') }
                    if ($pill -eq [IntPtr]::Zero) {
                        Assert (-not $AsCurrentUser) 'Pillenfenster (TellPill) der Tray-App nicht gefunden'
                        $script:live['pill'] = [ordered]@{ skipped = 'Pillenfenster des Testbenutzers liegt auf einem anderen Desktop' }
                        return 'übersprungen: Fenster des Testbenutzers liegen auf einem anderen Desktop (mit -AsCurrentUser prüfen)'
                    }
                    # Zeitleiste: sichtbar/unsichtbar alle 100 ms, hängend nie; Zustellung = .txt der geretteten Aufnahme
                    $timeline = New-Object System.Collections.Generic.List[string]
                    $shown = $false; $hung = 0; $delivered = $null; $hiddenSince = $null
                    $deadline = (Get-Date).AddSeconds(240)
                    while ((Get-Date) -lt $deadline) {
                        $visible = [Tell.Windows]::IsWindowVisible($pill)
                        if ([Tell.Windows]::IsHungAppWindow($pill)) { $hung++ }
                        if (-not $delivered -and (Test-Path $txt)) { $delivered = Get-Date; $timeline.Add('zugestellt') }
                        # Unsichtbar zählt erst ab der Zustellung: eine Pause davor ist kein Verschwinden nach der Zustellung
                        if ($visible) { $shown = $true; $hiddenSince = $null } elseif ($delivered -and -not $hiddenSince) { $hiddenSince = Get-Date }
                        $last = if ($timeline.Count) { $timeline[$timeline.Count - 1] } else { '' }
                        $now = if ($visible) { 'sichtbar' } else { 'unsichtbar' }
                        if ($last -ne $now) { $timeline.Add($now) }
                        # Fertig: zugestellt, danach die Ruhe abgewartet und mindestens 5 s ohne Pille
                        if ($delivered -and $hiddenSince -and ((Get-Date) - $hiddenSince).TotalSeconds -ge 5) { break }
                        if ($delivered -and ((Get-Date) - $delivered).TotalSeconds -gt $PillSettleSeconds + 5) { break }
                        Start-Sleep -Milliseconds 100
                    }
                    $settle = if ($delivered -and $hiddenSince) { [math]::Round(($hiddenSince - $delivered).TotalSeconds, 1) } else { $null }
                    $script:live['pill'] = [ordered]@{ shown = $shown; delivered = [bool]$delivered; hidden_after_delivery_s = $settle; hung_samples = $hung; timeline = $timeline.ToArray() }
                    Assert ([bool]$delivered) "angefangene Aufnahme $id wurde nicht zugestellt ($txt fehlt)"
                    Assert ($hung -eq 0) "Pillenfenster hing $hung Mal (IsHungAppWindow)"
                    Assert ($null -ne $hiddenSince -and -not [Tell.Windows]::IsWindowVisible($pill)) "Pille bleibt nach der Zustellung stehen (Zeitleiste: $($timeline -join ' > '))"
                    Assert ($settle -le $PillSettleSeconds) "Pille verschwand erst $settle s nach der Zustellung (erlaubt $PillSettleSeconds s)"
                    Assert ([bool](Get-Process -Id $pid_ -ErrorAction SilentlyContinue)) 'Tray-App ist während der Prüfung abgestürzt'
                    "Zeitleiste: $($timeline -join ' > '); Pille weg $settle s nach Zustellung, 0 hängende Proben"
                }
            }
        } finally {
            Stop-Background
            Stop-E2ETell
        }
        Step 'live: Deinstallation der Release-Fassung' {
            Uninstall-Release
        }
        Step 'live: weiter kein Schreibzugriff auf HKLM oder Program Files' {
            $changes = @(Compare-Object -ReferenceObject $hklmBefore -DifferenceObject (Get-HklmSnapshot) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
            Assert ($changes.Count -eq 0) ("HKLM hat sich verändert ($($changes.Count) Zeilen): " + (($changes | Select-Object -First 8) -join ' ; '))
            $now = (Get-ChildItem $env:ProgramFiles, ${env:ProgramFiles(x86)} -Directory -Filter 'Tell*' -ErrorAction SilentlyContinue | Measure-Object).Count
            Assert ($now -eq $programFilesBefore) 'Unter Program Files liegt ein Tell-Ordner'
            'HKLM unverändert'
        }
    }
} finally {
    # Das Video wird auch beendet, wenn das Aufräumen davor scheitert
    try {
        Stop-Background
        Stop-E2ETell
    } finally { Stop-VideoRecording }
    if ($ReleaseSetupExe) {
        # Der Bericht entsteht auch, wenn die Live-Phase mittendrin abbricht: gemessen ist, was bis dahin lief
        try {
            $liveFile = if ($LiveReportPath) { $LiveReportPath } else { Join-Path $work 'e2e-live-report.json' }
            $liveDir = Split-Path -Parent $liveFile
            if ($liveDir) { New-Item -ItemType Directory -Force -Path $liveDir | Out-Null }
            $liveSteps = @($results | Where-Object { $_.name -like 'live:*' })
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
            $report = [ordered]@{
                ok = ($liveSteps.Count -gt 0 -and @($liveSteps | Where-Object { -not $_.ok }).Count -eq 0)
                run_id = $runId
                generated_utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
                runner = [ordered]@{
                    os = if ($os) { $os.Caption } else { '' }
                    build = if ($os) { $os.BuildNumber } else { '' }
                    cores = [Environment]::ProcessorCount
                    ram_gb = if ($os) { [math]::Round($os.TotalVisibleMemorySize / 1MB, 1) } else { $null }
                }
                steps = $liveSteps
                measurements = $script:live
            }
            $report | ConvertTo-Json -Depth 8 | Set-Content $liveFile -Encoding utf8
            Write-Host "Live-Bericht: $liveFile"
        } catch { Write-Host "Live-Bericht nicht geschrieben: $_" }
    }
    if (-not $AsCurrentUser) {
        Remove-LocalUser -Name $userName -ErrorAction SilentlyContinue
        Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { $_.LocalPath -like "*\$userName" } | Remove-CimInstance -ErrorAction SilentlyContinue
    }
    if ($runMutex) {
        if ($mutexHeld) { $runMutex.ReleaseMutex() }
        $runMutex.Dispose()
    }
}

$failed = @($results | Where-Object { -not $_.ok })
$resultFile = if ($ResultPath) { $ResultPath } else { Join-Path $work 'e2e-result.json' }
$resultDir = Split-Path -Parent $resultFile
if ($resultDir) { New-Item -ItemType Directory -Force -Path $resultDir | Out-Null }
$summary = [pscustomobject]@{ ok = ($failed.Count -eq 0); run_id = $runId; user = $userName; work = $work; steps = $results }
$summary | ConvertTo-Json -Depth 5 | Set-Content $resultFile -Encoding utf8
Write-Host ("`n{0} von {1} Schritten grün. Ergebnis: {2}" -f ($results.Count - $failed.Count), $results.Count, $resultFile)
exit $(if ($failed.Count -eq 0) { 0 } else { 1 })
