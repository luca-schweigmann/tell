# Tell für Windows installieren oder aktualisieren, ohne Administratorrechte:
#   irm https://usetell.app/install.ps1 | iex
# Lädt das offizielle Setup, vergleicht die SHA-256-Prüfsumme und installiert nach %LocalAppData%\Tell.
# Vorlage: package.ps1 setzt Version, Adresse und Prüfsumme ein. Windows PowerShell 5.1 und PowerShell 7.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'   # sonst bremst die Fortschrittsanzeige in PowerShell 5.1 den Download stark
    $version = '{{VERSION}}'
    $url = '{{SETUP_URL}}'
    $sha256 = '{{SETUP_SHA256}}'

    if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { throw 'Tell braucht Windows 10 oder 11 auf einem x64-Prozessor.' }
    if ([Environment]::OSVersion.Version.Build -lt 17763) { throw 'Tell braucht Windows 10 ab Version 1809 oder Windows 11.' }
    if (Get-Process tell -ErrorAction SilentlyContinue) { throw 'Tell läuft gerade. Bitte Tell beenden und den Befehl noch einmal starten.' }

    $dir = Join-Path ([IO.Path]::GetTempPath()) ("tell-setup-" + [guid]::NewGuid().ToString('N'))
    $setup = Join-Path $dir 'Tell-win-x64-Setup.exe'
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        Write-Host "Tell $version wird geladen (rund 470 MB) ..."
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $setup -UseBasicParsing
        if ((Get-FileHash $setup -Algorithm SHA256).Hash -ne $sha256) { throw 'Die Prüfsumme stimmt nicht. Es wurde nichts installiert. Bitte später erneut versuchen.' }
        Write-Host 'Prüfsumme stimmt. Tell wird installiert ...'
        $run = Start-Process $setup -ArgumentList '--silent' -Wait -PassThru
        if ($run.ExitCode -ne 0) { throw "Die Installation ist fehlgeschlagen (Code $($run.ExitCode))." }
        $app = Join-Path $env:LOCALAPPDATA 'Tell\current\tell.exe'
        if (-not (Test-Path $app -PathType Leaf)) { throw 'Die Installation ist unvollständig: tell.exe fehlt.' }
        Write-Host "Fertig. Tell $version steht im Startmenü."
    } finally {
        Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
    }
}
