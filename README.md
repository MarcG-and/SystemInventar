# 🖥️ SystemInventar.ps1

> PowerShell-Tool zur Inventarisierung eines Windows-PCs mit HTML-, JSON- und LOG-Berichten.

## 📋 Beschreibung

SystemInventar.ps1 erfasst Hardware, Software und verfügbare Entwicklungswerkzeuge. Nach dem Lauf öffnet sich der HTML-Bericht im Browser. Alle Berichte werden im Ordner `log/` neben dem Skript gespeichert.

## ⚙️ Funktionen

| Bereich | Erfasste Daten |
| --- | --- |
| Betriebssystem, CPU und RAM | Windows-Version, Architektur, Prozessordaten, Auslastung und Speicherbelegung |
| Laufwerke und Netzwerk | Speicherbelegung, aktive Adapter, IP-Adresse, Gateway und MAC-Adresse |
| Grafikkarten | Von Windows erkannte integrierte und dedizierte GPUs, auch ohne aktives Display. Bei verfügbarem `nvidia-smi` zusätzlich NVIDIA-Auslastung, Temperatur und Speicherwerte. |
| Sensoren | Verfügbare Temperaturen, Lüfter und weitere Messwerte über Windows oder einen unterstützten Hardware-Monitor |
| Software und Werkzeuge | Installierte Programme, unterstützte Paketmanager, CLI-Tools, VS-Code-Erweiterungen und aktive Windows-Dienste |
| Entwicklungs- und KI-Umgebung | Erkannte Python-Umgebungen, Docker-Container und -Images, Ollama-Modelle sowie ausgewählte Prozesse und Ports |

Der HTML-Bericht zeigt Auslastungsbalken, Warnungen und aufklappbare Bereiche mit einer Suchfunktion. Die GPU-Übersicht verwendet den von Windows gemeldeten VRAM-Wert (`AdapterRAM`). Im NVIDIA-Detailabschnitt steht bei verfügbarem `nvidia-smi` zusätzlich der dort gemeldete Gesamtspeicher.

## 🚀 Starten

### Voraussetzungen

- Windows 10 oder 11 mit PowerShell 5.1 oder neuer
- Schreibzugriff auf den Skriptordner für die Berichte
- Für zusätzliche Messwerte optional LibreHardwareMonitor, OpenHardwareMonitor oder `nvidia-smi`, je nach Hardware

### Skript ausführen

In PowerShell den Ordner mit `SystemInventar.ps1` öffnen und das Skript starten.

```powershell
.\SystemInventar.ps1
```

Beispiel mit eigenen CPU-Schwellen, einer Aufbewahrungsdauer von 30 Tagen und deaktivierten Windows-Benachrichtigungen.

```powershell
.\SystemInventar.ps1 -CpuWarnPercent 80 -CpuCritPercent 95 -RetentionDays 30 -NoNotification
```

### Parameter

| Bereich | Warnung | Kritisch |
| --- | --- | --- |
| CPU | `-CpuWarnPercent` (70 %) | `-CpuCritPercent` (90 %) |
| RAM | `-RamWarnPercent` (70 %) | `-RamCritPercent` (90 %) |
| Laufwerke | `-DiskWarnPercent` (70 %) | `-DiskCritPercent` (90 %) |
| Temperatur | `-TempWarnCelsius` (75 °C) | `-TempCritCelsius` (88 °C) |

- `-RetentionDays` löscht passende ältere Berichtsdateien in `log/` anhand des letzten Änderungsdatums. Der Standardwert `0` deaktiviert die Bereinigung.
- `-NoNotification` deaktiviert die Windows-Benachrichtigung. Warnungen werden weiterhin in den Berichten erfasst und bei Bedarf in einer eigenen Alert-Datei protokolliert.

## 📁 Berichtsdateien

Das Skript legt `log/` beim ersten Lauf an. Die Dateinamen enthalten den Computernamen und einen Zeitstempel.

| Datei | Inhalt |
| --- | --- |
| `SystemReport_<Computer>_<Zeitstempel>.html` | Interaktiver Bericht für den Browser |
| `SystemReport_<Computer>_<Zeitstempel>.json` | Inventardaten, Warnungen und Schwellenwerte zur Weiterverarbeitung |
| `SystemReport_<Computer>_<Zeitstempel>.log` | Vollständiger Textbericht |
| `Alerts_<Computer>_<Zeitstempel>.log` | Separate Datei bei Warnungen oder kritischen Meldungen |

Git ignoriert `log/`, weil die Berichte unter anderem Benutzernamen, IP-Adressen und lokale Pfade enthalten können.

## Änderungen in Version 2.0.0

- Der Ausgabeordner heisst neu `log/`. Zum HTML-Bericht kommen ein JSON- und ein Textbericht hinzu.
- Das Inventar berücksichtigt auch Grafikkarten ohne aktives Display und erfasst verfügbare Sensorwerte.
- Konfigurierbare Schwellenwerte für CPU, RAM, Laufwerke und Temperaturen lösen Warnungen und bei Bedarf eine Windows-Benachrichtigung aus.
- Das Inventar erfasst zusätzlich verfügbare Entwicklungswerkzeuge, Python-Umgebungen, Docker und lokale KI-Werkzeuge.

## 🛠️ Verwendete Technologien

- PowerShell für Skriptlogik und Datenerfassung
- CIM, WMI und Windows-Registry für System- und Softwareinformationen
- HTML, CSS und JavaScript für den interaktiven Bericht

## 👤 Autor

Greub Marc. Entwickelt als Portfolio-Projekt im Rahmen der Informatiker-Ausbildung in der Schweiz.
