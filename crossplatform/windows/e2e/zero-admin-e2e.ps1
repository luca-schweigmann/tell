<#
.SYNOPSIS
  Zero-Admin-E2E für Tell Windows: prüft Portable-Zip, Setup.exe, Selbsttest, Update und Deinstallation als
  Standardbenutzer ohne Administratorrechte und belegt, dass HKLM unverändert bleibt.

.DESCRIPTION
  Zwei Betriebsarten:
  - Auf einem CI-Runner (läuft als Administrator): das Skript legt einen frischen Standardbenutzer an, führt alle
    Tell-Schritte unter dessen Konto aus und räumt ihn danach wieder weg.
  - Mit -AsCurrentUser auf einem echten PC (z. B. POINT): alles läuft unter dem angemeldeten Konto, es wird kein
    Benutzer angelegt. Das Skript bricht ab, wenn dieses Konto erhöht läuft, wenn dort schon ein Tell-Ordner unter
    %LocalAppData% liegt oder wenn Tell gerade läuft: der Lauf installiert und deinstalliert und würde sonst eine
    bestehende Installation samt Verlauf löschen und laufende Diktate beenden.
  Beendet und deinstalliert wird nur, was dieser Lauf selbst gestartet und installiert hat.
  Ohne Fenster, Tasten und Mikrofon: was Hände braucht, steht in der Checkliste in README.md.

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
    [switch] $AsCurrentUser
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
function Invoke-Tell([string] $Exe, [string[]] $Arguments, [hashtable] $Environment = @{}, [int] $TimeoutSeconds = 300) {
    $stdout = Join-Path $work ("out-{0}.txt" -f [guid]::NewGuid().ToString('N'))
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
    $command = "/d /c `"$set`"$Exe`" $quoted > `"$stdout`" 2>&1`""
    $params = @{ FilePath = 'cmd.exe'; ArgumentList = $command; WorkingDirectory = $work; PassThru = $true }
    if ($credential) { $params.Credential = $credential; $params.LoadUserProfile = $true } else { $params.WindowStyle = 'Hidden' }
    $process = Start-Process @params
    $null = $process.Handle  # sonst bleibt ExitCode nach WaitForExit leer
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { $process.Kill(); throw "Zeitüberschreitung: $Exe $quoted" }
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
            # Das Paket liefert das Modell neben tell.exe mit; doctor findet es dort auch ohne Einstellung.
            $bundled = Join-Path $portable (Join-Path 'current\models' (Split-Path $ModelDir -Leaf))
            Assert (Test-Path (Join-Path $bundled 'tokens.txt')) "Modell fehlt im Paket ($bundled)"
            $d = Invoke-TellJson $portableExe @('doctor', '--json')
            Assert ($d.model.present -and $d.model.dir -like '*\current\models\*') "doctor findet das mitgelieferte Modell nicht: $($d.model | ConvertTo-Json -Compress)"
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
            $feed = (Resolve-Path $UpdateFeed).Path
            if (-not $AsCurrentUser) { icacls $feed /grant "${userName}:(OI)(CI)RX" /T | Out-Null }
            # Nur Prüfbauten nehmen eine Quelle an, und nur für genau diesen Aufruf; Release-Fassungen lehnen --feed ab.
            $u = Invoke-TellJson $installedExe @('win-update', '--feed', $feed)
            $locked = ($u.PSObject.Properties.Name -contains 'error') -and $u.error.code -eq 'feed_locked'
            Assert (-not $locked) 'Diese Fassung ist ein Release-Bau und lehnt --feed ab. Für den Update-Schritt Setup und Feed aus einem Prüfbau bauen (--features sherpa,test-update-feed).' 
            Assert ($u.state -eq 'downloaded' -and $u.version -eq $UpdateVersion) "win-update: $($u | ConvertTo-Json -Compress)"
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
} finally {
    Stop-E2ETell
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
