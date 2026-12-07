# =============================
# SystemInventar.ps1
# Beschreibung: System-, Hardware-, Sensoren-, KI-, Docker-, Python- & Einbindungs-Inventar mit Windows-Alerts
# Autor: Greub Marc (erweitert)
# Version: 2.0.0
# =============================

[CmdletBinding()]
param(
    [int]$CpuWarnPercent    = 70,
    [int]$CpuCritPercent    = 90,
    [int]$RamWarnPercent    = 70,
    [int]$RamCritPercent    = 90,
    [int]$DiskWarnPercent   = 70,
    [int]$DiskCritPercent   = 90,
    [double]$TempWarnCelsius = 75,
    [double]$TempCritCelsius = 88,
    [int]$RetentionDays   = 0,
    [switch]$NoNotification
)

$ErrorActionPreference = "Continue"

# UTF-8 für Konsole & externe CLI-Ausgaben aktivieren
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
}
catch { }

# UTF-8 mit BOM für alle exportierten Dateien (.log, .json, .html, Alerts)
$Utf8Bom = [System.Text.UTF8Encoding]::new($true)

function Write-Utf8BomFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowEmptyString()][string]$Content
    )
    [System.IO.File]::WriteAllText($Path, $Content, $Utf8Bom)
}

function Invoke-Utf8Command {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prevOutEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        if ($Arguments.Count -gt 0) {
            (& $FilePath @Arguments 2>&1 | Out-String -Width 4096)
        }
        else {
            (& $FilePath 2>&1 | Out-String -Width 4096)
        }
    }
    finally {
        [Console]::OutputEncoding = $prevOutEnc
    }
}

# 1. Skript-Verzeichnis, log-Ordner und Zeitstempel bestimmen
$ScriptDir = if ($PSScriptRoot) {
    $PSScriptRoot
}
elseif ($MyInvocation.MyCommand.Path) {
    Split-Path -Parent $MyInvocation.MyCommand.Path
}
else {
    (Get-Location).Path
}

$LogDir = Join-Path $ScriptDir "log"
if (-not (Test-Path -Path $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

# Alte Dateien im log-Ordner bereinigen, falls RetentionDays > 0 gesetzt ist
$DeletedOldFiles = New-Object System.Collections.Generic.List[string]
if ($RetentionDays -gt 0) {
    $CutoffDate = (Get-Date).AddDays(-$RetentionDays)
    $OldFiles = Get-ChildItem -Path $LogDir -File -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LastWriteTime -lt $CutoffDate -and
            $_.Name -match '^(SystemReport_|Alerts_|inventar_)'
        }

    foreach ($old in $OldFiles) {
        try {
            Remove-Item -Path $old.FullName -Force -ErrorAction Stop
            $DeletedOldFiles.Add($old.Name) | Out-Null
        }
        catch {
            Write-Warning "Konnte alte Datei '$($old.Name)' nicht löschen: $($_.Exception.Message)"
        }
    }
}

$Now          = Get-Date
$FileStamp    = $Now.ToString("yyyy-MM-dd_HH-mm-ss")
$DisplayStamp = $Now.ToString("dd.MM.yyyy HH:mm:ss")

$LogFile   = Join-Path $LogDir "SystemReport_$($env:COMPUTERNAME)_$FileStamp.log"
$JsonFile  = Join-Path $LogDir "SystemReport_$($env:COMPUTERNAME)_$FileStamp.json"
$HtmlFile  = Join-Path $LogDir "SystemReport_$($env:COMPUTERNAME)_$FileStamp.html"
$AlertFile = Join-Path $LogDir "Alerts_$($env:COMPUTERNAME)_$FileStamp.log"

function HtmlEncode {
    param([string]$Text)
    if ($null -eq $Text) { return "" }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Format-GpuDriverDate {
    param(
        $DriverDate,
        [string]$Fallback = ""
    )

    if (-not $DriverDate) {
        return $Fallback
    }
    if ($DriverDate -isnot [datetime]) {
        $DriverDate = [Management.ManagementDateTimeConverter]::ToDateTime($DriverDate)
    }

    return $DriverDate.ToString("dd.MM.yyyy")
}

function Format-GpuResolution {
    param($VideoController)

    $width = $VideoController.CurrentHorizontalResolution
    $height = $VideoController.CurrentVerticalResolution
    if ($width -gt 0 -and $height -gt 0) {
        return "$width x $height"
    }

    return "k. A."
}

function Invoke-Safe {
    param(
        [string]$Title,
        [scriptblock]$Action
    )
    try {
        $result = & $Action
        if ($null -eq $result -or ($result -is [array] -and $result.Count -eq 0)) {
            return "Keine Einträge gefunden."
        }
        if ($result -is [string]) {
            if ([string]::IsNullOrWhiteSpace($result)) { return "Keine Einträge gefunden." }
            return $result.TrimEnd()
        }
        return ($result | Out-String -Width 4096).TrimEnd()
    }
    catch {
        return "Fehler bei '$Title': $($_.Exception.Message)"
    }
}

function Get-BarClass {
    param(
        [double]$Percent,
        [double]$Warn = 70,
        [double]$Crit = 90
    )
    if ($Percent -ge $Crit) { return "crit" }
    if ($Percent -ge $Warn) { return "warn" }
    return ""
}

# Alert-Sammler & Bewertung
$Alerts = New-Object System.Collections.Generic.List[object]

function Add-Alert {
    param(
        [ValidateSet("WARNUNG", "KRITISCH")]
        [string]$Level,
        [string]$Source,
        [string]$Message
    )
    $Alerts.Add([PSCustomObject]@{
        Stufe   = $Level
        Quelle  = $Source
        Meldung = $Message
        Zeit    = $DisplayStamp
    }) | Out-Null
}

function Send-WindowsAlert {
    param(
        [string]$Title,
        [string]$Body,
        [ValidateSet("WARNUNG", "KRITISCH")]
        [string]$Level
    )
    if ($NoNotification) { return }

    $sentToast = $false
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]

        $safeTitle = [System.Security.SecurityElement]::Escape($Title)
        $safeBody  = [System.Security.SecurityElement]::Escape($Body)
        $scenario  = if ($Level -eq "KRITISCH") { "urgent" } else { "reminder" }

        $xmlString = @"
<toast scenario="$scenario">
  <visual>
    <binding template="ToastGeneric">
      <text>$safeTitle</text>
      <text>$safeBody</text>
    </binding>
  </visual>
</toast>
"@
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml($xmlString)

        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        $appId = "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe"
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        $sentToast = $true
    }
    catch {
        $sentToast = $false
    }

    if (-not $sentToast) {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $icon = if ($Level -eq "KRITISCH") { [System.Windows.Forms.ToolTipIcon]::Error } else { [System.Windows.Forms.ToolTipIcon]::Warning }
            $notify = New-Object System.Windows.Forms.NotifyIcon
            $notify.Icon = [System.Drawing.SystemIcons]::Information
            $notify.BalloonTipIcon = $icon
            $notify.BalloonTipTitle = $Title
            $notify.BalloonTipText = $Body
            $notify.Visible = $true
            $notify.ShowBalloonTip(8000)
            Start-Sleep -Seconds 2
            $notify.Dispose()
        }
        catch {
            Write-Warning "Windows-Benachrichtigung konnte nicht angezeigt werden: $($_.Exception.Message)"
        }
    }
}

Write-Host "Starte Inventarisierung..." -ForegroundColor Cyan
Write-Host "Datum: $DisplayStamp" -ForegroundColor DarkGray
if ($DeletedOldFiles.Count -gt 0) {
    Write-Host "Bereinigt (älter als $RetentionDays Tage): $($DeletedOldFiles.Count) Datei(en)" -ForegroundColor DarkYellow
}

# 2. Hardware- & Systemdaten erfassen
$OS        = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
$CPU       = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
$Laufwerke = Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue
$Netzwerk  = Get-CimInstance Win32_NetworkAdapterConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPEnabled -eq $true }
$GPU       = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue

$GesamtRAM  = if ($OS) { [math]::Round($OS.TotalVisibleMemorySize / 1MB, 2) } else { 0 }
$FreiRAM    = if ($OS) { [math]::Round($OS.FreePhysicalMemory / 1MB, 2) } else { 0 }
$BelegtRAM  = [math]::Round([math]::Max(0, $GesamtRAM - $FreiRAM), 2)
$RAMProzent = if ($GesamtRAM -gt 0) { [math]::Round(($BelegtRAM / $GesamtRAM) * 100, 0) } else { 0 }
$CPULast    = if ($CPU -and $null -ne $CPU.LoadPercentage) { [double]$CPU.LoadPercentage } else { 0 }

# Schwellenwerte für CPU, RAM und Laufwerke prüfen
if ($CPULast -ge $CpuCritPercent) {
    Add-Alert -Level "KRITISCH" -Source "CPU" -Message "CPU-Auslastung bei $CPULast % (Schwelle Kritisch: $CpuCritPercent %)"
}
elseif ($CPULast -ge $CpuWarnPercent) {
    Add-Alert -Level "WARNUNG" -Source "CPU" -Message "CPU-Auslastung bei $CPULast % (Schwelle Warnung: $CpuWarnPercent %)"
}

if ($RAMProzent -ge $RamCritPercent) {
    Add-Alert -Level "KRITISCH" -Source "RAM" -Message "RAM-Auslastung bei $RAMProzent % ($BelegtRAM von $GesamtRAM GB; Kritisch: $RamCritPercent %)"
}
elseif ($RAMProzent -ge $RamWarnPercent) {
    Add-Alert -Level "WARNUNG" -Source "RAM" -Message "RAM-Auslastung bei $RAMProzent % ($BelegtRAM von $GesamtRAM GB; Warnung: $RamWarnPercent %)"
}

foreach ($L in $Laufwerke) {
    $totalBytes = [double]$L.Used + [double]$L.Free
    if ($totalBytes -gt 0) {
        $usedPct = [math]::Round((([double]$L.Used / $totalBytes) * 100), 1)
        if ($usedPct -ge $DiskCritPercent) {
            Add-Alert -Level "KRITISCH" -Source "Laufwerk $($L.Name):" -Message "Belegung bei $usedPct % (Kritisch: $DiskCritPercent %)"
        }
        elseif ($usedPct -ge $DiskWarnPercent) {
            Add-Alert -Level "WARNUNG" -Source "Laufwerk $($L.Name):" -Message "Belegung bei $usedPct % (Warnung: $DiskWarnPercent %)"
        }
    }
}

# 3. Sensoren erfassen (Thermal Zones, Hardware-Monitor WMI, GPU-Temperatur, Fans/Spannungen)
$SensorRows = New-Object System.Collections.Generic.List[object]

# 3a. ACPI Thermal Zones (falls vom BIOS/Treiber bereitgestellt)
try {
    $thermalZones = Get-CimInstance -Namespace "root\WMI" -ClassName "MSAcpi_ThermalZoneTemperature" -ErrorAction Stop
    $zIdx = 0
    foreach ($tz in $thermalZones) {
        $zIdx++
        if ($null -ne $tz.CurrentTemperature -and $tz.CurrentTemperature -gt 0) {
            $tempC = [math]::Round((($tz.CurrentTemperature / 10.0) - 273.15), 1)
            $status = "OK"
            if ($tempC -ge $TempCritCelsius) {
                $status = "KRITISCH"
                Add-Alert -Level "KRITISCH" -Source "Sensor ACPI Zone $zIdx" -Message "Temperatur bei $tempC °C (Kritisch: $TempCritCelsius °C)"
            }
            elseif ($tempC -ge $TempWarnCelsius) {
                $status = "WARNUNG"
                Add-Alert -Level "WARNUNG" -Source "Sensor ACPI Zone $zIdx" -Message "Temperatur bei $tempC °C (Warnung: $TempWarnCelsius °C)"
            }
            $SensorRows.Add([PSCustomObject]@{
                Quelle = "ACPI ThermalZone"
                Sensor = "Thermal Zone $zIdx ($($tz.InstanceName))"
                Wert   = "$tempC °C"
                Status = $status
            }) | Out-Null
        }
    }
}
catch { }

# 3b. LibreHardwareMonitor / OpenHardwareMonitor (falls aktiv im root\LibreHardwareMonitor oder root\OpenHardwareMonitor)
foreach ($hwNs in @("root\LibreHardwareMonitor", "root\OpenHardwareMonitor")) {
    try {
        $hwSensors = Get-CimInstance -Namespace $hwNs -ClassName "Sensor" -ErrorAction Stop
        foreach ($s in $hwSensors) {
            $val = [math]::Round([double]$s.Value, 1)
            $unit = switch ($s.SensorType) {
                "Temperature" { "°C" }
                "Fan"         { "RPM" }
                "Voltage"     { "V" }
                "Power"       { "W" }
                "Clock"       { "MHz" }
                "Load"        { "%" }
                default       { "" }
            }
            $status = "OK"
            if ($s.SensorType -eq "Temperature") {
                if ($val -ge $TempCritCelsius) {
                    $status = "KRITISCH"
                    Add-Alert -Level "KRITISCH" -Source "$($s.HardwareName) / $($s.Name)" -Message "Temperatur bei $val °C (Kritisch: $TempCritCelsius °C)"
                }
                elseif ($val -ge $TempWarnCelsius) {
                    $status = "WARNUNG"
                    Add-Alert -Level "WARNUNG" -Source "$($s.HardwareName) / $($s.Name)" -Message "Temperatur bei $val °C (Warnung: $TempWarnCelsius °C)"
                }
            }
            $SensorRows.Add([PSCustomObject]@{
                Quelle = ($hwNs -replace '^root\\', '')
                Sensor = "$($s.HardwareName) - $($s.Name) ($($s.SensorType))"
                Wert   = "$val $unit".Trim()
                Status = $status
            }) | Out-Null
        }
    }
    catch { }
}

# 3c. NVIDIA GPU-Temperatur & Auslastung über nvidia-smi
$nvidiaSmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
if ($nvidiaSmi) {
    try {
        $gpuCsv = & nvidia-smi --query-gpu=index,name,temperature.gpu,utilization.gpu,utilization.memory --format=csv,noheader,nounits 2>&1
        foreach ($line in $gpuCsv) {
            $parts = $line -split "," | ForEach-Object { $_.Trim() }
            if ($parts.Count -ge 5) {
                $gIdx   = $parts[0]
                $gName  = $parts[1]
                $gTemp  = [double]$parts[2]
                $gLoad  = [double]$parts[3]
                $gMemUt = [double]$parts[4]

                $tStatus = "OK"
                if ($gTemp -ge $TempCritCelsius) {
                    $tStatus = "KRITISCH"
                    Add-Alert -Level "KRITISCH" -Source "GPU $gIdx ($gName)" -Message "GPU-Temperatur bei $gTemp °C (Kritisch: $TempCritCelsius °C)"
                }
                elseif ($gTemp -ge $TempWarnCelsius) {
                    $tStatus = "WARNUNG"
                    Add-Alert -Level "WARNUNG" -Source "GPU $gIdx ($gName)" -Message "GPU-Temperatur bei $gTemp °C (Warnung: $TempWarnCelsius °C)"
                }

                $SensorRows.Add([PSCustomObject]@{
                    Quelle = "nvidia-smi"
                    Sensor = "GPU $gIdx ($gName) Temperatur"
                    Wert   = "$gTemp °C"
                    Status = $tStatus
                }) | Out-Null

                $SensorRows.Add([PSCustomObject]@{
                    Quelle = "nvidia-smi"
                    Sensor = "GPU $gIdx ($gName) Auslastung / VRAM-Nutzung"
                    Wert   = "GPU $gLoad % | VRAM $gMemUt %"
                    Status = "OK"
                }) | Out-Null
            }
        }
    }
    catch { }
}

# 3d. Win32_Fan (falls vom System bereitgestellt)
try {
    $fans = Get-CimInstance -ClassName "Win32_Fan" -ErrorAction Stop
    foreach ($f in $fans) {
        $SensorRows.Add([PSCustomObject]@{
            Quelle = "CIM Win32_Fan"
            Sensor = $f.Name
            Wert   = if ($f.DesiredSpeed) { "$($f.DesiredSpeed) RPM" } else { "Status: $($f.Status)" }
            Status = if ($f.Status -eq "OK") { "OK" } else { "WARNUNG" }
        }) | Out-Null
    }
}
catch { }

# 4. Alle Text-/Tabellen-Sektionen sammeln
$Sections = [ordered]@{}

$Sections["Warnungen & Kritische Stufen"] = Invoke-Safe "Warnungen & Kritische Stufen" {
    if ($Alerts.Count -gt 0) {
        $Alerts | Format-Table -AutoSize
    }
    else {
        "Keine Warnungen oder kritischen Stufen erreicht (Schwellenwerte: CPU Warn $CpuWarnPercent%/Krit $CpuCritPercent%, RAM Warn $RamWarnPercent%/Krit $RamCritPercent%, Laufwerk Warn $DiskWarnPercent%/Krit $DiskCritPercent%, Temp Warn $TempWarnCelsius°C/Krit $TempCritCelsius°C)."
    }
}

$Sections["Sensoren (Temperaturen, Lüfter, GPU)"] = Invoke-Safe "Sensoren" {
    if ($SensorRows.Count -gt 0) {
        $SensorRows | Format-Table -AutoSize
    }
    else {
        "Keine Hardware-Sensoren über Standard-CIM/ACPI/nvidia-smi gefunden. Tipp: Für detaillierte CPU-/Mainboard-/Lüftersensoren unter Windows ggf. LibreHardwareMonitor starten."
    }
}

$Sections["Betriebssystem"] = Invoke-Safe "Betriebssystem" {
    if ($OS) {
        [PSCustomObject]@{
            Betriebssystem = $OS.Caption
            Version        = $OS.Version
            Architektur    = $OS.OSArchitecture
        }
    }
}

$Sections["CPU"] = Invoke-Safe "CPU" {
    if ($CPU) {
        [PSCustomObject]@{
            CPU             = $CPU.Name
            Kerne           = $CPU.NumberOfCores
            Logische_Kerne  = $CPU.NumberOfLogicalProcessors
            Auslastung_Proz = $CPULast
        }
    }
}

$Sections["RAM"] = Invoke-Safe "RAM" {
    [PSCustomObject]@{
        Gesamt_GB       = $GesamtRAM
        Belegt_GB       = $BelegtRAM
        Frei_GB         = $FreiRAM
        Auslastung_Proz = $RAMProzent
    }
}

$Sections["Laufwerke"] = Invoke-Safe "Laufwerke" {
    foreach ($L in $Laufwerke) {
        $LGesamt = [math]::Round(([double]$L.Used + [double]$L.Free) / 1GB, 2)
        $LBelegt = [math]::Round(([double]$L.Used) / 1GB, 2)
        $LFrei   = [math]::Round(([double]$L.Free) / 1GB, 2)
        $BelegtP = if (($L.Used + $L.Free) -gt 0) { [math]::Round((([double]$L.Used / ([double]$L.Used + [double]$L.Free)) * 100), 1) } else { 0 }
        [PSCustomObject]@{
            Laufwerk    = $L.Name
            Gesamt_GB   = $LGesamt
            Belegt_GB   = $LBelegt
            Frei_GB     = $LFrei
            Belegt_Proz = $BelegtP
        }
    }
}

$Sections["Netzwerk"] = Invoke-Safe "Netzwerk" {
    foreach ($N in $Netzwerk) {
        $GW = if ($N.DefaultIPGateway) { $N.DefaultIPGateway[0] } else { "kein Gateway" }
        $IP = if ($N.IPAddress) { $N.IPAddress[0] } else { "" }
        [PSCustomObject]@{
            Adapter     = $N.Description
            IP_Adresse  = $IP
            Gateway     = $GW
            MAC_Adresse = $N.MACAddress
        }
    }
}

$Sections["Grafikkarte"] = Invoke-Safe "Grafikkarte" {
    foreach ($G in $GPU) {
        $VRAM = [math]::Round(([double]$G.AdapterRAM) / 1GB, 0)
        [PSCustomObject]@{
            Name          = $G.Name
            Treiber       = $G.DriverVersion
            Treiber_Datum = Format-GpuDriverDate -DriverDate $G.DriverDate
            Aufloesung    = Format-GpuResolution -VideoController $G
            VRAM_GB       = $VRAM
            Status        = $G.Status
        }
    }
}

$Sections["GPU-Auslastung & Treiberdetails (NVIDIA / DX)"] = Invoke-Safe "GPU-Auslastung & Treiberdetails" {
    $sb = New-Object System.Text.StringBuilder
    if ($nvidiaSmi) {
        [void]$sb.AppendLine("--- nvidia-smi ---")
        [void]$sb.AppendLine((Invoke-Utf8Command -FilePath "nvidia-smi" -Arguments @("--query-gpu=index,name,driver_version,utilization.gpu,utilization.memory,memory.used,memory.total,temperature.gpu", "--format=csv,noheader")).TrimEnd())
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- nvidia-smi Vollansicht ---")
        [void]$sb.AppendLine((Invoke-Utf8Command -FilePath "nvidia-smi").TrimEnd())
    }
    else {
        $dxDiagFile = Join-Path $env:TEMP "dxdiag_gpu_$FileStamp.txt"
        try {
            & dxdiag /t $dxDiagFile | Out-Null
            Start-Sleep -Seconds 2
            if (Test-Path $dxDiagFile) {
                $dxLines = Get-Content -Path $dxDiagFile -ErrorAction SilentlyContinue |
                    Select-String -Pattern "Card name:|Manufacturer:|Chip type:|DAC type:|Device Type:|Display Memory:|Dedicated Memory:|Shared Memory:|Driver Name:|Driver Version:|Driver Date/Size:|Feature Levels:"
                if ($dxLines) {
                    [void]$sb.AppendLine("--- DirectX Display-Details (kein nvidia-smi gefunden) ---")
                    [void]$sb.AppendLine(($dxLines | ForEach-Object { $_.Line.Trim() }) -join [Environment]::NewLine)
                }
                else {
                    [void]$sb.AppendLine("Kein nvidia-smi gefunden und keine DirectX-GPU-Details extrahiert.")
                }
            }
            else {
                [void]$sb.AppendLine("Kein nvidia-smi gefunden.")
            }
        }
        finally {
            if (Test-Path $dxDiagFile) { Remove-Item -Path $dxDiagFile -Force -ErrorAction SilentlyContinue }
        }
    }
    $sb.ToString()
}

$Sections["Installierte Software (Registry)"] = Invoke-Safe "Installierte Software" {
    $regPaths = @(
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    Get-ItemProperty -Path $regPaths -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName } |
        Select-Object DisplayName, DisplayVersion, Publisher |
        Sort-Object DisplayName -Unique
}

$Sections["Winget-Pakete"] = Invoke-Safe "Winget-Pakete" {
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        Invoke-Utf8Command -FilePath "winget" -Arguments @("list", "--accept-source-agreements")
    }
    else {
        "winget ist nicht installiert."
    }
}

$Sections["Python-Umgebungen & Pakete"] = Invoke-Safe "Python-Umgebungen" {
    $sb = New-Object System.Text.StringBuilder

    $pyCmds = @("python", "py", "python3", "conda", "mamba", "uv", "poetry", "pipenv") |
        ForEach-Object { Get-Command $_ -ErrorAction SilentlyContinue } |
        Where-Object { $_ }

    [void]$sb.AppendLine("--- Gefundene Python-/Paket-Befehle ---")
    if ($pyCmds) {
        [void]$sb.AppendLine((($pyCmds | Select-Object Name, Source | Format-Table -AutoSize | Out-String -Width 4096).TrimEnd()))
    }
    else {
        [void]$sb.AppendLine("Keine Python-Befehle im PATH gefunden.")
    }

    $envSearchRoots = @(
        "$env:USERPROFILE",
        "$env:LOCALAPPDATA\Programs\Python",
        "$env:USERPROFILE\miniconda3",
        "$env:USERPROFILE\anaconda3",
        "$env:LOCALAPPDATA\miniconda3",
        "$env:LOCALAPPDATA\anaconda3",
        "$env:USERPROFILE\.pyenv"
    ) | Where-Object { Test-Path $_ } | Select-Object -Unique

    $foundEnvs = foreach ($root in $envSearchRoots) {
        Get-ChildItem -Path $root -Recurse -Depth 3 -Filter "python.exe" -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch "\\WindowsApps\\" } |
            Select-Object @{Name="Typ";Expression={
                if ($_.FullName -match "conda|anaconda|miniconda|mamba") { "Conda" }
                elseif ($_.FullName -match "pyenv") { "pyenv" }
                elseif ($_.FullName -match "\\(\.?)venv\\") { "venv" }
                else { "Python" }
            }}, FullName
    }

    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("--- Gefundene Python-Installationen & Virtual Environments ---")
    if ($foundEnvs) {
        [void]$sb.AppendLine((($foundEnvs | Sort-Object FullName -Unique | Format-Table -AutoSize | Out-String -Width 4096).TrimEnd()))
    }
    else {
        [void]$sb.AppendLine("Keine lokalen Python-Umgebungen in den Standardordnern gefunden.")
    }

    $primaryPy = Get-Command python -ErrorAction SilentlyContinue
    if ($primaryPy) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("--- Pakete der aktiven 'python'-Umgebung (pip list) ---")
        [void]$sb.AppendLine((Invoke-Utf8Command -FilePath "python" -Arguments @("-m", "pip", "list")).TrimEnd())
    }

    $sb.ToString()
}

$Sections["Docker-Container & Images"] = Invoke-Safe "Docker-Container" {
    $dockerCmd = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $dockerCmd) {
        "Docker CLI ('docker') ist nicht installiert."
    }
    else {
        $sb = New-Object System.Text.StringBuilder
        $psOut = Invoke-Utf8Command -FilePath "docker" -Arguments @("ps", "-a", "--format", "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}")
        if ($LASTEXITCODE -eq 0) {
            [void]$sb.AppendLine("--- Container (alle) ---")
            [void]$sb.AppendLine($psOut.TrimEnd())
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine("--- Images ---")
            $imgOut = Invoke-Utf8Command -FilePath "docker" -Arguments @("images", "--format", "table {{.Repository}}\t{{.Tag}}\t{{.ID}}\t{{.Size}}")
            [void]$sb.AppendLine($imgOut.TrimEnd())
        }
        else {
            [void]$sb.AppendLine("Docker CLI gefunden, aber Docker Daemon/Engine läuft nicht oder ist nicht erreichbar:")
            [void]$sb.AppendLine($psOut.TrimEnd())
        }
        $sb.ToString()
    }
}

$Sections["Ollama-Modelle"] = Invoke-Safe "Ollama-Modelle" {
    if (Get-Command ollama -ErrorAction SilentlyContinue) {
        Invoke-Utf8Command -FilePath "ollama" -Arguments @("list")
    }
    else {
        "ollama CLI nicht gefunden."
    }
}

$Sections["Lokale KI-Ordner & Cache-Größen"] = Invoke-Safe "KI-Ordner" {
    $aiPaths = @(
        "$env:USERPROFILE\.ollama\models",
        "$env:USERPROFILE\.cache\lm-studio",
        "$env:USERPROFILE\.cache\huggingface",
        "$env:USERPROFILE\.cache\torch",
        "$env:LOCALAPPDATA\Programs\LM Studio",
        "$env:LOCALAPPDATA\Ollama",
        "$env:USERPROFILE\Documents\Jan",
        "$env:LOCALAPPDATA\Programs\Jan"
    )
    foreach ($p in $aiPaths) {
        if (Test-Path -Path $p) {
            $sumBytes = (Get-ChildItem -Path $p -Recurse -File -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum).Sum
            $gb = [math]::Round(([double]$sumBytes / 1GB), 2)
            [PSCustomObject]@{
                Pfad       = $p
                Groesse_GB = $gb
            }
        }
    }
}

$Sections["Laufende KI-/Server-Prozesse & Ports"] = Invoke-Safe "KI-Prozesse & Ports" {
    $procs = Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -match "ollama|lm.?studio|python|node|llama|comfy|jan|docker" } |
        Select-Object ProcessName, Id, CPU, @{Name="RAM_MB";Expression={[math]::Round($_.WorkingSet64 / 1MB, 1)}} |
        Sort-Object RAM_MB -Descending

    $ports = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in 11434, 1234, 8000, 8080, 7860, 8188, 3000, 5000, 2375, 2376 } |
        Select-Object LocalAddress, LocalPort, OwningProcess

    $out = New-Object System.Text.StringBuilder
    [void]$out.AppendLine("--- Prozesse ---")
    if ($procs) {
        [void]$out.AppendLine(($procs | Format-Table -AutoSize | Out-String -Width 4096).TrimEnd())
    }
    else {
        [void]$out.AppendLine("Keine passenden Prozesse aktiv.")
    }
    [void]$out.AppendLine("")
    [void]$out.AppendLine("--- Typische KI-/Lokale/Docker Ports (LISTEN) ---")
    if ($ports) {
        [void]$out.AppendLine(($ports | Format-Table -AutoSize | Out-String -Width 4096).TrimEnd())
    }
    else {
        [void]$out.AppendLine("Keine der typischen Ports im LISTEN-Zustand.")
    }
    $out.ToString()
}

$Sections["CLI-Tools & Laufzeitumgebungen"] = Invoke-Safe "CLI-Tools" {
    $tools = @("git", "python", "py", "node", "npm", "npx", "pnpm", "bun", "docker", "wsl", "winget", "scoop", "choco", "ffmpeg", "ollama", "code", "nvidia-smi")
    foreach ($t in $tools) {
        $cmd = Get-Command $t -ErrorAction SilentlyContinue
        [PSCustomObject]@{
            Tool      = $t
            Vorhanden = [bool]$cmd
            Pfad      = if ($cmd) { $cmd.Source } else { "" }
        }
    }
}

$Sections["Scoop- & Chocolatey-Pakete"] = Invoke-Safe "Scoop & Choco" {
    $sb = New-Object System.Text.StringBuilder
    if (Get-Command scoop -ErrorAction SilentlyContinue) {
        [void]$sb.AppendLine("--- Scoop ---")
        [void]$sb.AppendLine((Invoke-Utf8Command -FilePath "scoop" -Arguments @("list")).TrimEnd())
        [void]$sb.AppendLine("")
    }
    if (Get-Command choco -ErrorAction SilentlyContinue) {
        [void]$sb.AppendLine("--- Chocolatey ---")
        [void]$sb.AppendLine((Invoke-Utf8Command -FilePath "choco" -Arguments @("list", "--local-only")).TrimEnd())
    }
    if ($sb.Length -eq 0) {
        "Weder Scoop noch Chocolatey installiert."
    }
    else {
        $sb.ToString()
    }
}

$Sections["PATH-Verzeichnisse"] = Invoke-Safe "PATH" {
    ($env:Path -split ';') |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique |
        ForEach-Object { [PSCustomObject]@{ Pfad = $_ } }
}

$Sections["Relevante Umgebungsvariablen (Namen)"] = Invoke-Safe "Umgebungsvariablen" {
    Get-ChildItem Env: |
        Where-Object { $_.Name -match "PATH|OLLAMA|HF_|CUDA|OPENAI|ANTHROPIC|PYTHON|NODE|DOCKER|WSL|LM|CONDA|VENV" } |
        Sort-Object Name |
        Select-Object Name
}

$Sections["VS-Code-Erweiterungen"] = Invoke-Safe "VS Code Extensions" {
    if (Get-Command code -ErrorAction SilentlyContinue) {
        (Invoke-Utf8Command -FilePath "code" -Arguments @("--list-extensions")).TrimEnd()
    }
    else {
        "VS Code CLI ('code') nicht gefunden."
    }
}

$Sections["Aktive Windows-Dienste"] = Invoke-Safe "Aktive Dienste" {
    Get-Service |
        Where-Object { $_.Status -eq 'Running' } |
        Select-Object Name, DisplayName |
        Sort-Object DisplayName
}

# 5. Text-Log schreiben (UTF-8 mit BOM)
$LogBuilder = New-Object System.Text.StringBuilder
[void]$LogBuilder.AppendLine("==========================================================")
[void]$LogBuilder.AppendLine("SYSTEM-INVENTAR")
[void]$LogBuilder.AppendLine("Zeitstempel : $DisplayStamp")
[void]$LogBuilder.AppendLine("Computer    : $env:COMPUTERNAME")
[void]$LogBuilder.AppendLine("Benutzer    : $env:USERNAME")
[void]$LogBuilder.AppendLine("Log-Ordner  : $LogDir")
[void]$LogBuilder.AppendLine("Alerts      : $($Alerts.Count)")
if ($RetentionDays -gt 0) {
    [void]$LogBuilder.AppendLine("Retention   : $RetentionDays Tage (gelöscht: $($DeletedOldFiles.Count))")
}
[void]$LogBuilder.AppendLine("==========================================================")
[void]$LogBuilder.AppendLine("")

foreach ($key in $Sections.Keys) {
    [void]$LogBuilder.AppendLine("----------------------------------------------------------")
    [void]$LogBuilder.AppendLine($key)
    [void]$LogBuilder.AppendLine("----------------------------------------------------------")
    [void]$LogBuilder.AppendLine($Sections[$key])
    [void]$LogBuilder.AppendLine("")
}

Write-Utf8BomFile -Path $LogFile -Content $LogBuilder.ToString()

# 5b. Eigene Alert-Logdatei schreiben (UTF-8 mit BOM), falls Alerts vorliegen
if ($Alerts.Count -gt 0) {
    $AlertBuilder = New-Object System.Text.StringBuilder
    [void]$AlertBuilder.AppendLine("==========================================================")
    [void]$AlertBuilder.AppendLine("SYSTEM-INVENTAR - ALERTS")
    [void]$AlertBuilder.AppendLine("Zeitstempel : $DisplayStamp")
    [void]$AlertBuilder.AppendLine("Computer    : $env:COMPUTERNAME")
    [void]$AlertBuilder.AppendLine("Benutzer    : $env:USERNAME")
    [void]$AlertBuilder.AppendLine("Anzahl      : $($Alerts.Count)")
    [void]$AlertBuilder.AppendLine("Schwellen   : CPU $CpuWarnPercent%/$CpuCritPercent%, RAM $RamWarnPercent%/$RamCritPercent%, Laufwerk $DiskWarnPercent%/$DiskCritPercent%, Temp $TempWarnCelsius°C/$TempCritCelsius°C")
    [void]$AlertBuilder.AppendLine("==========================================================")
    [void]$AlertBuilder.AppendLine("")

    foreach ($a in $Alerts) {
        [void]$AlertBuilder.AppendLine("[$($a.Zeit)] [$($a.Stufe)] $($a.Quelle): $($a.Meldung)")
    }

    Write-Utf8BomFile -Path $AlertFile -Content $AlertBuilder.ToString()
}

# 6. JSON-Export schreiben (UTF-8 mit BOM)
$JsonPayload = [ordered]@{
    timestamp        = $Now.ToString("o")
    displayTimestamp = $DisplayStamp
    computer         = $env:COMPUTERNAME
    user             = $env:USERNAME
    logFolder        = $LogDir
    alertLogFile     = if ($Alerts.Count -gt 0) { $AlertFile } else { $null }
    retentionDays    = $RetentionDays
    deletedOldFiles  = @($DeletedOldFiles)
    thresholds       = [ordered]@{
        cpuWarnPercent    = $CpuWarnPercent
        cpuCritPercent    = $CpuCritPercent
        ramWarnPercent    = $RamWarnPercent
        ramCritPercent    = $RamCritPercent
        diskWarnPercent   = $DiskWarnPercent
        diskCritPercent   = $DiskCritPercent
        tempWarnCelsius   = $TempWarnCelsius
        tempCritCelsius   = $TempCritCelsius
    }
    alerts           = $Alerts.ToArray()
    sections         = $Sections
}
$JsonString = $JsonPayload | ConvertTo-Json -Depth 6
Write-Utf8BomFile -Path $JsonFile -Content $JsonString

# 7. Visuelle Hardware-Blöcke (mit Balken für CPU & RAM) erzeugen
$CpuBarClass = Get-BarClass -Percent $CPULast -Warn $CpuWarnPercent -Crit $CpuCritPercent
$RamBarClass = Get-BarClass -Percent $RAMProzent -Warn $RamWarnPercent -Crit $RamCritPercent

$OsHtml = if ($OS) {
    "<p><strong>Betriebssystem:</strong> $(HtmlEncode $OS.Caption)</p><p><strong>Version:</strong> $(HtmlEncode $OS.Version)</p><p><strong>Architektur:</strong> $(HtmlEncode $OS.OSArchitecture)</p>"
}
else {
    "<p>Keine Betriebssystemdaten verfügbar.</p>"
}

$CpuHtml = if ($CPU) {
    "<p><strong>CPU:</strong> $(HtmlEncode $CPU.Name)</p>" +
    "<p><strong>Kerne:</strong> $($CPU.NumberOfCores) | <strong>Logische Kerne:</strong> $($CPU.NumberOfLogicalProcessors)</p>" +
    "<div class='label-row'><span>Auslastung (Warn: $CpuWarnPercent% / Krit: $CpuCritPercent%)</span><span>$CPULast %</span></div>" +
    "<div class='balken-wrap'><div class='balken $CpuBarClass' style='width:$CPULast%'></div></div>"
}
else {
    "<p>Keine CPU-Daten verfügbar.</p>"
}

$RamHtml = "<p><strong>Gesamt:</strong> $GesamtRAM GB | <strong>Belegt:</strong> $BelegtRAM GB | <strong>Frei:</strong> $FreiRAM GB</p>" +
           "<div class='label-row'><span>Auslastung (Warn: $RamWarnPercent% / Krit: $RamCritPercent%)</span><span>$RAMProzent %</span></div>" +
           "<div class='balken-wrap'><div class='balken $RamBarClass' style='width:$RAMProzent%'></div></div>"

$DiskHtmlLines = foreach ($L in $Laufwerke) {
    $LGesamt = [math]::Round(([double]$L.Used + [double]$L.Free) / 1GB, 2)
    $LBelegt = [math]::Round(([double]$L.Used) / 1GB, 2)
    $LFrei   = [math]::Round(([double]$L.Free) / 1GB, 2)
    $LProz   = if (($L.Used + $L.Free) -gt 0) { [math]::Round((([double]$L.Used / ([double]$L.Used + [double]$L.Free)) * 100), 1) } else { 0 }
    $dClass  = Get-BarClass -Percent $LProz -Warn $DiskWarnPercent -Crit $DiskCritPercent
    "<div class='sub-item'><p><strong>Laufwerk $(HtmlEncode $L.Name):</strong> | Gesamt: $LGesamt GB | Belegt: $LBelegt GB | Frei: $LFrei GB</p><div class='label-row'><span>Belegt</span><span>$LProz %</span></div><div class='balken-wrap'><div class='balken $dClass' style='width:$LProz%'></div></div></div>"
}
$DiskHtml = if ($DiskHtmlLines) { $DiskHtmlLines -join "`n" } else { "<p>Keine Laufwerke gefunden.</p>" }

$NetHtmlLines = foreach ($N in $Netzwerk) {
    $GW = if ($N.DefaultIPGateway) { $N.DefaultIPGateway[0] } else { "kein Gateway" }
    $IP = if ($N.IPAddress) { $N.IPAddress[0] } else { "" }
    "<div class='sub-item'><p><strong>Adapter:</strong> $(HtmlEncode $N.Description)</p><p><strong>IP:</strong> $(HtmlEncode $IP) | <strong>Gateway:</strong> $(HtmlEncode $GW) | <strong>MAC:</strong> $(HtmlEncode $N.MACAddress)</p></div>"
}
$NetHtml = if ($NetHtmlLines) { $NetHtmlLines -join "`n" } else { "<p>Keine aktiven Netzwerkadapter gefunden.</p>" }

$GpuHtmlLines = foreach ($G in $GPU) {
    $VRAM = [math]::Round(([double]$G.AdapterRAM) / 1GB, 0)
    $drvDate = Format-GpuDriverDate -DriverDate $G.DriverDate -Fallback "k. A."
    "<div class='sub-item'><p><strong>Name:</strong> $(HtmlEncode $G.Name)</p><p><strong>Treiber:</strong> $(HtmlEncode $G.DriverVersion) (Datum: $drvDate)</p><p><strong>Auflösung:</strong> $(Format-GpuResolution -VideoController $G)</p><p><strong>VRAM:</strong> $VRAM GB</p></div>"
}
$GpuHtml = if ($GpuHtmlLines) { $GpuHtmlLines -join "`n" } else { "<p>Keine Grafikkarte gefunden.</p>" }

$AlertBannerHtml = if ($Alerts.Count -gt 0) {
    $critCount = ($Alerts | Where-Object { $_.Stufe -eq "KRITISCH" }).Count
    $warnCount = ($Alerts | Where-Object { $_.Stufe -eq "WARNUNG" }).Count
    $bannerClass = if ($critCount -gt 0) { "alert-banner crit" } else { "alert-banner warn" }
    $itemsHtml = ($Alerts | ForEach-Object {
        $badgeClass = if ($_.Stufe -eq "KRITISCH") { "badge crit" } else { "badge warn" }
        "<li><span class='$badgeClass'>$(HtmlEncode $_.Stufe)</span> <strong>$(HtmlEncode $_.Quelle):</strong> $(HtmlEncode $_.Meldung)</li>"
    }) -join "`n"
    "<div class='$bannerClass'><strong>Meldungen erkannt ($critCount Kritisch, $warnCount Warnung) - Alert-Log: $(HtmlEncode (Split-Path -Leaf $AlertFile)):</strong><ul>$itemsHtml</ul></div>"
}
else {
    "<div class='alert-banner ok'><strong>Alle Schwellenwerte im grünen Bereich.</strong> Keine Warnungen oder kritischen Stufen erreicht.</div>"
}

$VisualSections = [ordered]@{
    "Betriebssystem" = $OsHtml
    "CPU"            = $CpuHtml
    "RAM"            = $RamHtml
    "Laufwerke"      = $DiskHtml
    "Netzwerk"       = $NetHtml
    "Grafikkarte"    = $GpuHtml
}

# 8. HTML-Bericht im Layout erstellen (UTF-8 mit BOM)
$NavItems  = New-Object System.Text.StringBuilder
$CardItems = New-Object System.Text.StringBuilder
$idx = 0

foreach ($key in $VisualSections.Keys) {
    $idx++
    $secId = "sec-$idx"
    $encodedTitle = HtmlEncode $key
    [void]$NavItems.AppendLine("<a href=`"#$secId`">$encodedTitle</a>")
    [void]$CardItems.AppendLine(@"
<section id="$secId" class="card" data-title="$encodedTitle">
  <div class="card-header">
    <h2>$encodedTitle</h2>
    <button type="button" class="toggle-btn" onclick="toggleCard('$secId')">Ein-/Ausklappen</button>
  </div>
  <div class="visual-body">
    $($VisualSections[$key])
  </div>
</section>
"@)
}

foreach ($key in $Sections.Keys) {
    if ($VisualSections.Contains($key)) { continue }
    $idx++
    $secId = "sec-$idx"
    $encodedTitle = HtmlEncode $key
    $encodedBody  = HtmlEncode $Sections[$key]

    [void]$NavItems.AppendLine("<a href=`"#$secId`">$encodedTitle</a>")
    [void]$CardItems.AppendLine(@"
<section id="$secId" class="card" data-title="$encodedTitle">
  <div class="card-header">
    <h2>$encodedTitle</h2>
    <button type="button" class="toggle-btn" onclick="toggleCard('$secId')">Ein-/Ausklappen</button>
  </div>
  <pre class="output">$encodedBody</pre>
</section>
"@)
}

$HtmlDoc = @"
<!DOCTYPE html>
<html lang="de">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>System-Inventar - $(HtmlEncode $env:COMPUTERNAME) - $DisplayStamp</title>
<style>
  :root {
    --bg: #0f172a;
    --surface: #1e293b;
    --surface-2: #0b1120;
    --text: #f1f5f9;
    --muted: #94a3b8;
    --accent: #38bdf8;
    --border: #334155;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
    background: var(--bg);
    color: var(--text);
    line-height: 1.5;
  }
  header {
    background: linear-gradient(135deg, #0f172a 0%, #1e293b 100%);
    border-bottom: 1px solid var(--border);
    padding: 24px 32px;
  }
  header h1 {
    margin: 0 0 8px 0;
    font-size: 1.6rem;
    color: #ffffff;
  }
  .meta {
    display: flex;
    flex-wrap: wrap;
    gap: 16px;
    font-size: 0.9rem;
    color: var(--muted);
  }
  .meta span strong { color: var(--accent); }
  .alert-banner {
    margin-top: 16px;
    padding: 12px 16px;
    border-radius: 8px;
    border: 1px solid var(--border);
    background: rgba(15, 23, 42, 0.7);
  }
  .alert-banner.ok { border-color: #22c55e; }
  .alert-banner.warn { border-color: #f59e0b; background: rgba(245, 158, 11, 0.12); }
  .alert-banner.crit { border-color: #ef4444; background: rgba(239, 68, 68, 0.15); }
  .alert-banner ul { margin: 8px 0 0 18px; padding: 0; }
  .alert-banner li { margin: 4px 0; }
  .badge {
    display: inline-block;
    padding: 2px 7px;
    border-radius: 5px;
    font-size: 0.75rem;
    font-weight: 700;
  }
  .badge.warn { background: #f59e0b; color: #0f172a; }
  .badge.crit { background: #ef4444; color: #ffffff; }
  .toolbar {
    position: sticky;
    top: 0;
    z-index: 10;
    background: rgba(15, 23, 42, 0.95);
    backdrop-filter: blur(8px);
    border-bottom: 1px solid var(--border);
    padding: 12px 32px;
    display: flex;
    flex-wrap: wrap;
    gap: 12px;
    align-items: center;
    justify-content: space-between;
  }
  .search-box {
    flex: 1 1 260px;
    max-width: 420px;
    padding: 8px 12px;
    border-radius: 8px;
    border: 1px solid var(--border);
    background: var(--surface);
    color: var(--text);
    font-size: 0.95rem;
  }
  .search-box:focus {
    outline: 2px solid var(--accent);
    border-color: transparent;
  }
  .nav-links {
    display: flex;
    flex-wrap: wrap;
    gap: 8px;
  }
  .nav-links a {
    color: var(--text);
    text-decoration: none;
    font-size: 0.82rem;
    padding: 5px 10px;
    border-radius: 6px;
    background: var(--surface);
    border: 1px solid var(--border);
  }
  .nav-links a:hover {
    border-color: var(--accent);
    color: var(--accent);
  }
  main {
    max-width: 1400px;
    margin: 24px auto;
    padding: 0 32px 48px 32px;
    display: grid;
    gap: 20px;
  }
  .card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 12px;
    overflow: hidden;
    box-shadow: 0 8px 24px rgba(0, 0, 0, 0.25);
  }
  .card-header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 14px 20px;
    background: rgba(15, 23, 42, 0.45);
    border-bottom: 1px solid var(--border);
  }
  .card-header h2 {
    margin: 0;
    font-size: 1.05rem;
    color: var(--accent);
  }
  .toggle-btn {
    background: transparent;
    color: var(--muted);
    border: 1px solid var(--border);
    border-radius: 6px;
    padding: 4px 10px;
    cursor: pointer;
    font-size: 0.8rem;
  }
  .toggle-btn:hover {
    color: var(--text);
    border-color: var(--accent);
  }
  .visual-body {
    padding: 16px 20px;
    background: var(--surface-2);
  }
  .visual-body p {
    margin: 4px 0;
    color: #e2e8f0;
  }
  .sub-item {
    padding-bottom: 10px;
    margin-bottom: 10px;
    border-bottom: 1px solid var(--border);
  }
  .sub-item:last-child {
    padding-bottom: 0;
    margin-bottom: 0;
    border-bottom: none;
  }
  .balken-wrap {
    background: #334155;
    border-radius: 6px;
    height: 14px;
    width: 100%;
    margin-top: 6px;
    overflow: hidden;
  }
  .balken {
    height: 14px;
    border-radius: 6px;
    background: #38bdf8;
  }
  .balken.warn { background: #f59e0b; }
  .balken.crit { background: #ef4444; }
  .label-row {
    display: flex;
    justify-content: space-between;
    margin-top: 10px;
    font-size: 0.9rem;
    color: var(--muted);
  }
  pre.output {
    margin: 0;
    padding: 16px 20px;
    background: var(--surface-2);
    color: #e2e8f0;
    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    font-size: 0.84rem;
    overflow-x: auto;
    white-space: pre;
  }
  .collapsed .visual-body,
  .collapsed pre.output { display: none; }
  .hidden { display: none; }
</style>
</head>
<body>
  <header>
    <h1>System-Inventar: $(HtmlEncode $env:COMPUTERNAME)</h1>
    <div class="meta">
      <span><strong>Zeitstempel:</strong> $(HtmlEncode $DisplayStamp)</span>
      <span><strong>PC:</strong> $(HtmlEncode $env:COMPUTERNAME)</span>
      <span><strong>Benutzer:</strong> $(HtmlEncode $env:USERNAME)</span>
      <span><strong>Log-Datei:</strong> $(HtmlEncode (Split-Path -Leaf $LogFile))</span>
      <span><strong>JSON-Datei:</strong> $(HtmlEncode (Split-Path -Leaf $JsonFile))</span>
    </div>
    $AlertBannerHtml
  </header>

  <div class="toolbar">
    <input id="filterInput" class="search-box" type="text" placeholder="Nach Begriffen filtern (z. B. KRITISCH, WARNUNG, Sensor, GPU, ollama)..." oninput="filterSections()">
    <div class="nav-links">
      $($NavItems.ToString())
    </div>
  </div>

  <main id="sectionsContainer">
    $($CardItems.ToString())
  </main>

<script>
  function toggleCard(id) {
    const el = document.getElementById(id);
    if (el) el.classList.toggle('collapsed');
  }

  function filterSections() {
    const q = document.getElementById('filterInput').value.trim().toLowerCase();
    const cards = document.querySelectorAll('#sectionsContainer .card');
    cards.forEach(card => {
      if (!q) {
        card.classList.remove('hidden');
        return;
      }
      const text = card.innerText.toLowerCase();
      card.classList.toggle('hidden', !text.includes(q));
    });
  }
</script>
</body>
</html>
"@

Write-Utf8BomFile -Path $HtmlFile -Content $HtmlDoc

# 9. Windows-Benachrichtigung bei Warnung oder Kritisch auslösen
if ($Alerts.Count -gt 0) {
    $critItems = @($Alerts | Where-Object { $_.Stufe -eq "KRITISCH" })
    $topLevel  = if ($critItems.Count -gt 0) { "KRITISCH" } else { "WARNUNG" }
    $title     = "SystemInventar ($topLevel) - $($env:COMPUTERNAME)"
    $summary   = ($Alerts | Select-Object -First 3 | ForEach-Object { "[$($_.Stufe)] $($_.Quelle): $($_.Meldung)" }) -join " | "
    if ($Alerts.Count -gt 3) {
        $summary += " (+$($Alerts.Count - 3) weitere)"
    }
    Send-WindowsAlert -Title $title -Body $summary -Level $topLevel
}

Write-Host ""
Write-Host "Fertig! Dateien gespeichert in: $LogDir" -ForegroundColor Green
Write-Host "Log-Datei : $LogFile"
Write-Host "JSON-Datei: $JsonFile"
Write-Host "HTML-Bericht: $HtmlFile"
if ($Alerts.Count -gt 0) {
    Write-Host "Alert-Datei: $AlertFile" -ForegroundColor Yellow
    Write-Host "Alerts ausgelöst: $($Alerts.Count)" -ForegroundColor Yellow
}
if ($DeletedOldFiles.Count -gt 0) {
    Write-Host "Alte Dateien gelöscht: $($DeletedOldFiles.Count)" -ForegroundColor DarkYellow
}

Start-Process -FilePath $HtmlFile