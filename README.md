# RB-TFT3.2 V2 am Raspberry Pi 3B+

Installation des Joy-IT **RB-TFT3.2 V2** (3,2 Zoll, 320×240, Controller SSD1289, Touch XPT2046) an einem Raspberry Pi 3B+ mit Raspberry Pi OS Trixie (Kernel 6.18). Der HDMI-Desktop bleibt parallel nutzbar.

## Status

| Funktion | Status |
|---|---|
| Display (`/dev/fb1`, 320×240) | funktioniert |
| Modus Desktop-Spiegel | funktioniert |
| Modus Dashboard mit Seiten | Seiten getestet, Installation auf dem Pi offen |
| Taste GPIO 18 (Seitenwechsel) | funktioniert im Test |
| Tasten GPIO 12 und 16 | nicht angeschlossen oder ohne Signal |
| Touch (PENIRQ auf GPIO 17) | kein Signal vom Controller, Ursache offen |

## Seiten im Dashboard

| Seite | Inhalt | Quelle |
|---|---|---|
| System | CPU gesamt und je Kern, Temperatur, Takt, Last, RAM, Speicher | lokal |
| Wetter | Wettersymbol, Temperatur, gefühlt, Wind, Feuchte, Tageswerte, Stundenstrip und Vorschau für morgen | Open-Meteo (ohne Schlüssel) |
| Abfahrten | nächste Abfahrten einer Haltestelle, Verspätung, Ausfall | BVG über transport.rest (ohne Schlüssel) |
| Kubernetes | Live: CPU und RAM des gesamten Clusters, dann Nodes mit Status, CPU und RAM, Pods je Namespace, Problem-Pods (Aktualisierung alle 5 s) | kubectl mit Leserechten, Metriken über metrics-server |
| Desktop | Spiegel des HDMI-Desktops, Seitenpunkte im Eck | `grim` als Desktop-Benutzer |
| Terminal | Echte Anmeldung (`login`) mit Benutzer und Passwort, Eingabe über USB-Tastatur (deutsches Layout), Verlauf mit Shift+Bild ↑/↓ | lokal, Sitzung nach 5 Minuten ohne Eingabe beendet |

**Taste GPIO 18:** Tipp = nächste Seite, halten (≥ 1 s) = Display aus/an.

## Installation

```
sudo bash rb-tft32-setup.sh install                    # fragt den Modus ab
sudo bash rb-tft32-setup.sh install --mode mirror      # Desktop-Spiegel
sudo bash rb-tft32-setup.sh install --mode dashboard   # Dashboard mit Seiten
sudo bash rb-tft32-setup.sh status
sudo bash rb-tft32-setup.sh uninstall
```

Danach den Pi neu starten: `sudo reboot`

Das Skript lädt das Joy-IT-Overlay selbst herunter. Schlägt der Download fehl, die Datei von [joy-it.net](https://joy-it.net/de/products/RB-TFT3.2V2) holen und angeben:

```
sudo OVERLAY_FILE=/pfad/joy-IT-Display-Driver-32b-overlay.zip bash rb-tft32-setup.sh install
```

Das Overlay ist nicht im Repository enthalten.

## Kubernetes-Seite einrichten

Auf dem K3s-Master (als root):

```
sudo bash tools/k8s-readonly-kubeconfig.sh
```

Das Skript legt einen ServiceAccount mit Leserechten (ClusterRole `view`) an und schreibt eine kubeconfig nach `/root/rb-tft32-kubeconfig.yaml`. Auf dem Pi:

```
sudo mkdir -p /etc/rb-tft32
sudo scp root@192.168.10.3:/root/rb-tft32-kubeconfig.yaml /etc/rb-tft32/kubeconfig
sudo systemctl restart rb-tft32
```

Zeigt die Seite `x509: certificate ...`, enthält das K3s-Zertifikat die IP nicht. Dann auf dem Master in `/etc/rancher/k3s/config.yaml` den Eintrag `tls-san: ["192.168.10.3"]` setzen, `sudo systemctl restart k3s` ausführen und die Datei neu erzeugen.

## Repository

| Pfad | Inhalt |
|---|---|
| `rb-tft32-setup.sh` | Installer, fertig zum Ausführen (wird aus `src/` gebaut) |
| `src/rb-template.sh` | Installer-Vorlage: Konfiguration, Dienste, Modi |
| `src/dash.py` | Dashboard mit Seiten, Taste und Datenquellen |
| `src/mirror.py` | Desktop-Spiegel über `grim` in den Framebuffer |
| `src/build.py` | Baut `rb-tft32-setup.sh` aus den Teilen in `src/` |
| `tools/k8s-readonly-kubeconfig.sh` | Erzeugt die Lese-kubeconfig auf dem Master |
| `tools/rb-tft32-test.sh` | Geführter Test für Tasten und Touch, Bericht als `rb-tft32-test.txt` |
| `tools/rb-tft32-diag.sh` | Systemdiagnose, Bericht als `rb-tft32-diag.txt` |

Änderungen nur in `src/` vornehmen und danach neu bauen:

```
python3 src/build.py
```
