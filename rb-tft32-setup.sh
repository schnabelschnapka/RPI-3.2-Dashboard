#!/usr/bin/env bash
# rb-tft32-setup.sh - richtet das Joy-IT RB-TFT3.2 V2 (3,2 Zoll, 320x240, SSD1289, Touch XPT2046) ein.
# Raeumt vorherige Versuche auf (Dienste, piscreen/joy-IT/fkms-Overlays, udev-Regel, Konfig-Bloecke)
# und installiert alles neu. Die Variante wird abgefragt: Dashboard oder Desktop-Spiegel.
#
#   sudo bash rb-tft32-setup.sh install                  (fragt die Variante ab)
#   sudo bash rb-tft32-setup.sh install --mode dashboard|mirror
#   sudo bash rb-tft32-setup.sh status
#   sudo bash rb-tft32-setup.sh uninstall                (entfernt alles, was dieses Skript angelegt hat)
#
# Falls der Download nicht klappt: Datei von https://joy-it.net/de/products/RB-TFT3.2V2 holen und
#   sudo OVERLAY_FILE=/pfad/joy-IT-Display-Driver-32b-overlay.zip bash rb-tft32-setup.sh install
set -uo pipefail

BOOT="${BOOT_DIR:-/boot/firmware}"
CFG="$BOOT/config.txt"
CMDLINE="$BOOT/cmdline.txt"
OVL_DIR="$BOOT/overlays"
OVL_NAME="joy-IT-Display-Driver-32b-overlay"
OVL_LINE="$OVL_NAME:rotate=270,swapxy=1"
PY_DASH="${PY_DASH:-/usr/local/bin/rb-tft32-dash.py}"
PY_MIRROR="${PY_MIRROR:-/usr/local/bin/rb-tft32-mirror.py}"
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
UNIT="$UNIT_DIR/rb-tft32.service"
TS="$(date +%Y%m%d-%H%M%S)"
TMPD=""
MODE=""
OVL_FOUND=""
TARGET_USER="${TARGET_USER:-}"

trap '[[ -n "$TMPD" ]] && rm -rf "$TMPD"' EXIT

die()  { echo "FEHLER: $*" >&2; exit 1; }
ok()   { echo "  [ok] $*"; }
warn() { echo "  [!!] $*"; }
info() { echo; echo "==> $*"; }

usage() { sed -n '2,12p' "$0"; }

need_root() { [[ $EUID -eq 0 ]] || die "Bitte mit sudo ausfuehren."; }

check_platform() {
  if [[ "${FORCE:-0}" == 1 ]]; then warn "FORCE=1: Plattformpruefung uebersprungen"; return 0; fi
  [[ "$(uname -m)" == aarch64 ]] || die "Kein 64-bit-System erkannt (uname -m: $(uname -m))."
  local model
  model=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
  [[ "$model" == *"Raspberry Pi"* ]] || die "Kein Raspberry Pi erkannt."
  ok "System: $model"
}

resolve_user() {
  [[ -n "$TARGET_USER" ]] || TARGET_USER="${SUDO_USER:-}"
  [[ -n "$TARGET_USER" && "$TARGET_USER" != root ]] || TARGET_USER=$(getent passwd 1000 | cut -d: -f1)
  [[ -n "$TARGET_USER" ]] || die "Desktop-Benutzer nicht gefunden. Mit TARGET_USER=<name> starten."
  ok "Desktop-Benutzer: $TARGET_USER"
}

choose_mode() {
  if [[ -z "$MODE" ]]; then
    if [[ -t 0 ]]; then
      echo "Welche Variante soll auf dem 3,2-Zoll-Display laufen?"
      echo "  1) Dashboard  - System, Wetter, Abfahrten, Kubernetes, Desktop, Terminal (Taste wechselt)"
      echo "  2) Desktop    - Spiegel des HDMI-Desktops (langsam, etwa 1-2 Bilder pro Sekunde)"
      local ans=""
      read -r -p "Auswahl [1/2]: " ans
      case "$ans" in 2) MODE=mirror ;; *) MODE=dashboard ;; esac
    else
      MODE=dashboard
      warn "Kein Terminal: Variante 'dashboard' (andere mit --mode mirror)"
    fi
  fi
  case "$MODE" in
    dashboard|mirror) ;;
    *) die "Unbekannte Variante: $MODE (erlaubt: dashboard, mirror)" ;;
  esac
  ok "Variante: $MODE"
}

install_packages() {
  info "Pakete installieren"
  if [[ -n "${SKIP_APT:-}" ]]; then warn "SKIP_APT gesetzt: keine Paketinstallation"; return 0; fi
  export DEBIAN_FRONTEND=noninteractive
  local pk=(python3-pil python3-numpy fonts-dejavu-core unzip curl ca-certificates)
  pk+=(grim)
  mkdir -p /etc/rb-tft32
  apt-get update -qq >/dev/null 2>&1 || warn "Paketlisten konnten nicht aktualisiert werden, versuche Installation trotzdem"
  if apt-get install -y -qq "${pk[@]}" >/dev/null 2>&1; then
    ok "Pakete installiert: ${pk[*]}"
  else
    die "Paketinstallation fehlgeschlagen (Internet pruefen). Manuell: sudo apt-get install ${pk[*]}"
  fi
  if [[ "$MODE" == dashboard ]] && ! command -v kubectl >/dev/null 2>&1; then
    if apt-get install -y -qq kubernetes-client >/dev/null 2>&1; then
      ok "kubectl installiert"
    else
      warn "kubectl nicht installierbar: Seite Kubernetes zeigt dann einen Hinweis"
    fi
  fi
  if [[ "$MODE" == mirror ]]; then
    command -v grim >/dev/null 2>&1 || die "grim ist nach der Installation nicht verfuegbar."
  fi
}

fetch_overlay() {
  info "Treiber-Overlay besorgen"
  TMPD=$(mktemp -d) || die "mktemp fehlgeschlagen"
  local src="$TMPD/download" dtb="" got=""
  if [[ -n "${OVERLAY_FILE:-}" ]]; then
    cp "$OVERLAY_FILE" "$src" || die "OVERLAY_FILE nicht lesbar: $OVERLAY_FILE"
    got="lokale Datei $OVERLAY_FILE"
  else
    local urls=(
      "https://joy-it.net/files/files/Produkte/RB-TFT3.2-V2/joy-IT-Display-Driver-32b-overlay.zip"
      "http://joy-it.net/files/files/Produkte/RB-TFT3.2-V2/joy-IT-Display-Driver-32b-overlay.zip"
      "http://anleitung.joy-it.net/upload/joy-IT-Display-Driver-32b-overlay.dtb"
    )
    local u
    for u in "${urls[@]}"; do
      if curl -fsSL --max-time 90 -o "$src" "$u" 2>/dev/null && [[ -s "$src" ]]; then
        got="$u"
        break
      fi
    done
    [[ -n "$got" ]] || die "Overlay nicht herunterladbar. Datei manuell von https://joy-it.net/de/products/RB-TFT3.2V2 holen und mit OVERLAY_FILE=/pfad starten."
  fi
  ok "Quelle: $got"
  if [[ "$(head -c 2 "$src")" == "PK" ]]; then
    unzip -o -q "$src" -d "$TMPD/x" || die "ZIP konnte nicht entpackt werden."
    dtb=$(find "$TMPD/x" -type f \( -iname '*.dtbo' -o -iname '*.dtb' \) | head -n 1)
  else
    dtb="$src"
  fi
  [[ -n "$dtb" && -f "$dtb" ]] || die "Im Paket liegt keine .dtbo/.dtb-Datei."
  if [[ "$(od -An -tx1 -N4 "$dtb" | tr -d ' \n')" != "d00dfeed" ]]; then
    die "$(basename "$dtb") ist kein gueltiges Device-Tree-Overlay."
  fi
  OVL_FOUND="$dtb"
  ok "Overlay geprueft (gueltige Device-Tree-Datei)"
}

cleanup_old() {
  local action="$1"
  info "Alte Versuche aufraeumen"
  local s f
  if command -v systemctl >/dev/null 2>&1; then
    for s in spi-dash.service rb-tft32.service; do
      if systemctl disable --now "$s" >/dev/null 2>&1; then ok "Dienst gestoppt: $s"; fi
    done
  fi
  for f in "$UNIT_DIR/spi-dash.service" "$UNIT" /usr/local/bin/spi-dash.py "$PY_DASH" "$PY_MIRROR" /etc/udev/rules.d/99-tft35-touch.rules; do
    if [[ -e "$f" ]]; then
      rm -f "$f" && ok "entfernt: $f"
    fi
  done
  if command -v systemctl >/dev/null 2>&1; then systemctl daemon-reload >/dev/null 2>&1; fi
  if command -v udevadm >/dev/null 2>&1; then udevadm control --reload-rules >/dev/null 2>&1; fi

  if [[ -f "$CMDLINE" && ! -f "$CMDLINE.rb-tft32-orig" ]]; then
    cp -a "$CMDLINE" "$CMDLINE.rb-tft32-orig"
  fi
  cp -a "$CFG" "$CFG.rb-tft32-bak-$TS" && ok "config.txt gesichert: $CFG.rb-tft32-bak-$TS"

  python3 - "$CFG" "$OVL_LINE" "$action" <<'PYCFG'
import re, sys
path, ovl, action = sys.argv[1], sys.argv[2], sys.argv[3]
raw = open(path, encoding="utf-8", errors="replace").read().splitlines()

# 1) Eigene Bloecke aus frueheren Laeufen entfernen
out, skip = [], False
for line in raw:
    s = line.strip()
    if s.startswith(("# >>> spi-dash", "# >>> rb-tft32")):
        skip = True
        continue
    if s.startswith(("# <<< spi-dash", "# <<< rb-tft32")):
        skip = False
        continue
    if not skip:
        out.append(line)

# 2) Display- und SPI-Zeilen aus alten Versuchen entfernen (aktiv oder auskommentiert)
conflict = re.compile(r"^\s*#?\s*(dtoverlay\s*=\s*(vc4-fkms-v3d|piscreen|joy-?it|ads7846|fbtft|flexfb|pitft|waveshare|rpi-display|tft35)|dtparam\s*=\s*spi\s*=)", re.I)
hdmi_ign = re.compile(r"^\s*hdmi_ignore_edid\b")
kept, removed = [], []
for line in out:
    if conflict.match(line) or hdmi_ign.match(line):
        removed.append(line.strip())
        continue
    kept.append(line)

# 3) vc4-kms-v3d sicherstellen (fuer den HDMI-Desktop)
has_kms = any(re.match(r"^\s*dtoverlay\s*=\s*vc4-kms-v3d\b", l) for l in kept)
if not has_kms:
    for i, l in enumerate(kept):
        if re.match(r"^\s*#\s*dtoverlay\s*=\s*vc4-kms-v3d\b", l):
            kept[i] = "dtoverlay=vc4-kms-v3d"
            has_kms = True
            break

# 4) Ende aufraeumen
while kept and not kept[-1].strip():
    kept.pop()
if kept and kept[-1].strip() == "[all]":
    kept.pop()
    while kept and not kept[-1].strip():
        kept.pop()

if action == "install":
    body = ["dtparam=spi=on", f"dtoverlay={ovl}"]
    if not has_kms:
        body.insert(0, "dtoverlay=vc4-kms-v3d")
    block = ["# >>> rb-tft32 (rb-tft32-setup.sh) >>>"] + body + ["# <<< rb-tft32 (rb-tft32-setup.sh) <<<"]
    result = kept + ["", "[all]"] + block
else:
    result = kept
    if not has_kms:
        # Ins globale Segment (vor dem ersten [Abschnitt]), sonst gilt die Zeile nur fuer ein Modell
        idx = next((i for i, l in enumerate(kept) if l.strip().startswith("[")), len(kept))
        result = kept[:idx] + ["dtoverlay=vc4-kms-v3d"] + kept[idx:]

open(path, "w", encoding="utf-8").write("\n".join(result) + "\n")
for r in removed:
    print(f"  entfernt: {r}")
print(f"  vc4-kms-v3d: {'vorhanden' if has_kms else 'ergaenzt'}")
if action == "install":
    print(f"  gesetzt: dtoverlay={ovl}")
PYCFG

  if [[ -f "$CMDLINE" ]]; then
    python3 - "$CMDLINE" <<'PYCMD'
import re, sys
p = sys.argv[1]
tokens = open(p, encoding="utf-8").read().split()
new = [t for t in tokens if not re.match(r"^fbcon=", t)]
if new != tokens:
    open(p, "w", encoding="utf-8").write(" ".join(new) + "\n")
    print("  fbcon-Eintraege aus cmdline.txt entfernt")
else:
    print("  cmdline.txt unveraendert")
PYCMD
  fi
}

write_mode_files() {
  local uid sock
  uid=$(id -u "$TARGET_USER" 2>/dev/null) || die "Benutzer $TARGET_USER unbekannt."
  sock=$(ls "/run/user/$uid" 2>/dev/null | grep -E '^wayland-[0-9]+$' | head -n 1)
  sock="${sock:-wayland-0}"
  if [[ "$MODE" == dashboard ]]; then
    cat > "$PY_DASH" <<'PYDASH'
#!/usr/bin/env python3
# rb-tft32-dash.py - Seiten auf dem 3,2-Zoll-Display: System, Wetter, BVG-Abfahrten, Kubernetes, Desktop, Terminal.
# Taste an GPIO 18: Tipp = naechste Seite, halten = Display aus/an.
import codecs, datetime, fcntl, glob, io, json, math, mmap, os, pty, select, shutil, signal, socket, struct, subprocess, termios, threading, time, urllib.request
from PIL import Image, ImageDraw, ImageFont

try:
    import numpy as np
except ImportError:
    np = None

FB_DEV = os.environ.get("FB_DEV", "")
FB_IDX = os.environ.get("FB_IDX", "1")
FB_SYS = os.environ.get("FB_SYS", "/sys/class/graphics")
ROTATE = int(os.environ.get("ROTATE", "0"))
INTERVAL = float(os.environ.get("INTERVAL", "1"))
PAGES = [p for p in os.environ.get("PAGES", "system,wetter,bvg,k8s,desktop,terminal").split(",") if p]
WETTER_LAT = os.environ.get("WETTER_LAT", "52.5416")
WETTER_LON = os.environ.get("WETTER_LON", "13.3495")
WETTER_ORT = os.environ.get("WETTER_ORT", "Wedding 13353")
BVG_STOP = os.environ.get("BVG_STOP", "900009105")
BVG_NAME = os.environ.get("BVG_NAME", "Seestr./Amrumer Str.")
K8S_CONFIG = os.environ.get("K8S_CONFIG", "/etc/rb-tft32/kubeconfig")
BTN_PIN = int(os.environ.get("BTN_PIN", "18"))
GPIO_DEV = os.environ.get("GPIOMEM", "/dev/gpiomem")
LONG_PRESS = float(os.environ.get("LONG_PRESS", "1.0"))
DESK_USER = os.environ.get("DESK_USER", "")
GRIM = os.environ.get("GRIM", "grim")
GRIM_SCALE = os.environ.get("GRIM_SCALE", "0.5")
FC_HOURS = (6, 9, 12, 15, 18, 21)
PREVIEW = os.environ.get("PREVIEW", "")
PREVIEW_PAGE = os.environ.get("PREVIEW_PAGE", "system")
MAX_FRAMES = int(os.environ.get("MAX_FRAMES", "0"))

BG = (12, 16, 24)
GRID = (40, 50, 64)
DIM = (120, 135, 150)
WHITE = (235, 240, 245)
ACCENT = (90, 170, 255)
BAR_BG = (30, 38, 50)
GREEN = (60, 200, 120)
YELLOW = (240, 190, 60)
RED = (230, 80, 70)
FONT_PATHS = ["/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"]
FONT_BOLD = ["/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"]
FONT_MONO = ["/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"]
TITLES = {"system": "System", "wetter": "Wetter", "bvg": "Abfahrten", "k8s": "Kubernetes",
          "desktop": "Desktop", "terminal": "Terminal"}
WMO = {0: "Klar", 1: "Überwiegend klar", 2: "Teils bewölkt", 3: "Bedeckt", 45: "Nebel", 48: "Reifnebel",
       51: "Leichter Nieselregen", 53: "Nieselregen", 55: "Starker Nieselregen", 61: "Leichter Regen",
       63: "Regen", 65: "Starker Regen", 71: "Leichter Schnee", 73: "Schnee", 75: "Starker Schnee",
       80: "Regenschauer", 81: "Regenschauer", 82: "Starke Schauer", 95: "Gewitter",
       96: "Gewitter mit Hagel", 99: "Gewitter mit Hagel"}

_fonts = {}
_prev = {}


def log(msg):
    print(datetime.datetime.now().strftime("%H:%M:%S"), msg, flush=True)


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def font(size, bold=False, mono=False):
    key = (size, bold, mono)
    if key not in _fonts:
        f = None
        for p in (FONT_MONO if mono else FONT_BOLD if bold else []) + FONT_PATHS:
            if os.path.exists(p):
                f = ImageFont.truetype(p, size)
                break
        _fonts[key] = f or ImageFont.load_default()
    return _fonts[key]


def lh(f):
    return f.getbbox("Ag")[3] + 3


def fit(d, text, f, maxw):
    if d.textlength(text, font=f) <= maxw:
        return text
    while text and d.textlength(text + "…", font=f) > maxw:
        text = text[:-1]
    return text + "…"


def color_pct(p):
    return GREEN if p < 60 else YELLOW if p < 85 else RED


def color_temp(t):
    return GREEN if t < 60 else YELLOW if t < 70 else RED


def bar(d, x, y, w, h, pct):
    pct = max(0.0, min(100.0, pct))
    d.rectangle([x, y, x + w, y + h], fill=BAR_BG)
    fill = int((w - 2) * pct / 100)
    if fill > 0:
        d.rectangle([x + 1, y + 1, x + 1 + fill, y + h - 1], fill=color_pct(pct))


# ---------- Daten ----------

def http_json(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": "rb-tft32-dash/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


class Src:
    # Holt Daten im Hintergrund, damit das Display bei Netzausfall nicht haengt
    def __init__(self, fn, interval):
        self.fn, self.interval = fn, interval
        self.data, self.err, self.ts, self.busy = None, None, 0.0, False

    def get(self):
        if not self.busy and time.time() - self.ts >= self.interval:
            self.busy = True
            threading.Thread(target=self._run, daemon=True).start()
        return self.data, self.err, self.ts

    def _run(self):
        try:
            self.data, self.err = self.fn(), None
        except Exception as e:
            self.err = (str(e) or type(e).__name__)[:80]
        self.ts = time.time()
        self.busy = False


def fetch_wetter():
    url = (f"https://api.open-meteo.com/v1/forecast?latitude={WETTER_LAT}&longitude={WETTER_LON}"
           "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m"
           "&hourly=temperature_2m,precipitation_probability"
           "&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max,weather_code,sunrise,sunset"
           "&forecast_days=2&timezone=Europe%2FBerlin")
    data = http_json(url)
    c = data["current"]
    hz, dl = data.get("hourly", {}), data.get("daily", {})
    temps, regen = hz.get("temperature_2m", []), hz.get("precipitation_probability", [])

    def day(key, i):
        vals = dl.get(key) or []
        return vals[i] if i < len(vals) else None

    def at(lst, i):
        return lst[i] if i < len(lst) else None

    def tag(i):
        sr, ss = day("sunrise", i), day("sunset", i)
        return {"min": day("temperature_2m_min", i), "max": day("temperature_2m_max", i),
                "regen": day("precipitation_probability_max", i), "code": day("weather_code", i),
                "sonne": (sr[11:16] if sr else None, ss[11:16] if ss else None)}

    return {"temp": c["temperature_2m"], "gefuehlt": c["apparent_temperature"],
            "feuchte": c["relative_humidity_2m"], "wind": c["wind_speed_10m"],
            "code": c["weather_code"], "text": WMO.get(c["weather_code"], "Unbekannt"),
            "tag": tag(0), "morgen": tag(1),
            "stunden": [{"h": h, "temp": at(temps, h), "regen": at(regen, h)} for h in FC_HOURS]}


def fetch_desktop():
    cmd = [GRIM, "-s", GRIM_SCALE, "-t", "ppm", "-"]
    if DESK_USER and os.geteuid() == 0:
        env = [f"XDG_RUNTIME_DIR={os.environ.get('XDG_RUNTIME_DIR', '')}",
               f"WAYLAND_DISPLAY={os.environ.get('WAYLAND_DISPLAY', '')}"]
        cmd = ["runuser", "-u", DESK_USER, "--", "env", *env, *cmd]
    try:
        res = subprocess.run(cmd, capture_output=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise RuntimeError(f"grim nicht ausfuehrbar: {e}")
    if res.returncode or not res.stdout:
        msg = res.stderr.decode(errors="replace").strip().splitlines()
        raise RuntimeError((msg[-1] if msg else f"grim Exit-Code {res.returncode}")[:80])
    return Image.open(io.BytesIO(res.stdout)).convert("RGB")


def fetch_bvg():
    url = f"https://v6.bvg.transport.rest/stops/{BVG_STOP}/departures?duration=60&results=10"
    data = http_json(url)
    deps = data.get("departures", []) if isinstance(data, dict) else data
    now = datetime.datetime.now(datetime.timezone.utc)
    out = []
    for d in deps:
        when = d.get("when") or d.get("plannedWhen")
        if not when:
            continue
        t = datetime.datetime.fromisoformat(when)
        if t.tzinfo is None:
            t = t.replace(tzinfo=datetime.timezone.utc)
        secs = (t - now).total_seconds()
        if secs < -30:
            continue
        delay = d.get("delay")
        out.append({
            "linie": (d.get("line") or {}).get("name") or "?",
            "ziel": d.get("direction") or "",
            "min": max(0, int(secs // 60)),
            "zeit": t.astimezone().strftime("%H:%M"),
            "verspaetung": round(delay / 60) if delay else 0,
            "ausfall": bool(d.get("cancelled")),
        })
    return out[:7]


def kubectl(*args):
    if not os.path.exists(K8S_CONFIG):
        raise RuntimeError(f"keine kubeconfig: {K8S_CONFIG}")
    kc = shutil.which("kubectl")
    if not kc:
        raise RuntimeError("kubectl nicht installiert")
    res = subprocess.run([kc, "--kubeconfig", K8S_CONFIG, "--request-timeout=8s", *args],
                         capture_output=True, text=True, timeout=25)
    if res.returncode:
        raise RuntimeError((res.stderr.strip() or "kubectl-Fehler").splitlines()[-1][:80])
    return res.stdout


QTY_UNITS = [("Ki", 1024), ("Mi", 1024 ** 2), ("Gi", 1024 ** 3), ("Ti", 1024 ** 4),
             ("k", 1e3), ("M", 1e6), ("G", 1e9), ("T", 1e12), ("m", 1e-3), ("u", 1e-6), ("n", 1e-9)]


def qty(s):
    # Kubernetes-Mengen: "250m", "1234567n", "3880000Ki", "4" -> Zahl in Basiseinheit
    if s in (None, ""):
        return None
    s = str(s)
    for suf, mul in QTY_UNITS:
        if s.endswith(suf):
            return float(s[:-len(suf)]) * mul
    return float(s)


def k8s_totals(nodes_json, metrics_json):
    usage = {}
    if metrics_json:
        for it in metrics_json.get("items", []):
            u = it.get("usage", {})
            usage[it["metadata"]["name"]] = (qty(u.get("cpu")), qty(u.get("memory")))
    nodes, uc_sum, ac_sum, um_sum, am_sum = [], 0.0, 0.0, 0.0, 0.0
    for n in nodes_json.get("items", []):
        name = n["metadata"]["name"]
        ready = any(c.get("type") == "Ready" and c.get("status") == "True"
                    for c in n["status"].get("conditions", []))
        a = n["status"].get("allocatable", {})
        ac, am = qty(a.get("cpu")), qty(a.get("memory"))
        uc, um = usage.get(name, (None, None))
        cpu = 100.0 * uc / ac if uc is not None and ac else None
        ram = 100.0 * um / am if um is not None and am else None
        nodes.append({"name": name, "ready": ready, "cpu": cpu, "ram": ram})
        if uc is not None and ac:
            uc_sum, ac_sum = uc_sum + uc, ac_sum + ac
        if um is not None and am:
            um_sum, am_sum = um_sum + um, am_sum + am
    nodes.sort(key=lambda x: x["name"])
    cluster = {
        "cpu": 100.0 * uc_sum / ac_sum if ac_sum else None,
        "ram": 100.0 * um_sum / am_sum if am_sum else None,
        "cpu_txt": f"{uc_sum:.1f} von {ac_sum:.0f} Kernen" if ac_sum else "",
        "ram_txt": f"{um_sum / 1024 ** 3:.1f} von {am_sum / 1024 ** 3:.1f} GB" if am_sum else "",
    }
    return nodes, cluster


def fetch_k8s():
    nodes_json = json.loads(kubectl("get", "nodes", "-o", "json"))
    try:
        metrics = json.loads(kubectl("get", "--raw", "/apis/metrics.k8s.io/v1beta1/nodes"))
    except (RuntimeError, ValueError):
        metrics = None
    nodes, cluster = k8s_totals(nodes_json, metrics)
    pods = json.loads(kubectl("get", "pods", "-A", "-o", "json"))["items"]
    per_ns, problems = {}, []
    for p in pods:
        ns = p["metadata"]["namespace"]
        per_ns[ns] = per_ns.get(ns, 0) + 1
        phase = p["status"].get("phase", "?")
        restarts, reason = 0, ""
        for cs in p["status"].get("containerStatuses", []) or []:
            restarts += cs.get("restartCount", 0)
            w = (cs.get("state") or {}).get("waiting") or {}
            reason = w.get("reason") or reason
        if phase in ("Failed", "Unknown", "Pending") or reason:
            problems.append({"name": f"{ns}/{p['metadata']['name']}", "why": reason or phase, "restarts": restarts})
    ns_top = sorted(per_ns.items(), key=lambda kv: (-kv[1], kv[0]))[:4]
    return {"nodes": nodes, "cluster": cluster, "total": len(pods), "ns": ns_top,
            "problems": problems[:3], "nprob": len(problems)}


SOURCES = {
    "wetter": Src(fetch_wetter, 600),
    "bvg": Src(fetch_bvg, 30),
    "k8s": Src(fetch_k8s, 5),
    "desktop": Src(fetch_desktop, 0.5),
}


def cpu_usage():
    res = {}
    with open("/proc/stat") as f:
        for line in f:
            if not line.startswith("cpu"):
                break
            p = line.split()
            v = [int(x) for x in p[1:]]
            total, idle = sum(v), v[3] + v[4]
            if p[0] in _prev:
                pt, pi = _prev[p[0]]
                dt, di = total - pt, idle - pi
                res[p[0]] = 100.0 * (1 - di / dt) if dt > 0 else 0.0
            else:
                res[p[0]] = 0.0
            _prev[p[0]] = (total, idle)
    total_pct = res.pop("cpu", 0.0)
    cores = [res[k] for k in sorted(res, key=lambda s: int(s[3:]))]
    return total_pct, cores


def ip_addr():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.connect(("10.255.255.255", 1))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "-"


def metrics():
    cpu, cores = cpu_usage()
    mem = {}
    for line in read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        if v.strip():
            mem[k] = int(v.split()[0])
    total = mem.get("MemTotal", 1)
    avail = mem.get("MemAvailable", 0)
    st = os.statvfs("/")
    temp = int(read("/sys/class/thermal/thermal_zone0/temp", "0") or 0) / 1000
    freq = int(read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", "0") or 0) / 1000
    up = int(float((read("/proc/uptime", "0").split() or ["0"])[0]))
    days, rem = divmod(up, 86400)
    hours, rem = divmod(rem, 3600)
    uptime = f"{days}d {hours}h {rem // 60}m" if days else f"{hours}h {rem // 60}m"
    return {
        "host": socket.gethostname(), "cpu": cpu, "cores": cores, "temp": temp, "freq": freq,
        "load": os.getloadavg(), "ram": 100.0 * (1 - avail / max(1, total)),
        "ram_txt": f"{(total - avail) / 1024:.0f}/{total / 1024:.0f} MB",
        "disk": 100.0 * (1 - st.f_bavail / max(1, st.f_blocks)),
        "disk_txt": f"{st.f_bavail * st.f_frsize / 1e9:.1f} GB frei",
        "uptime": uptime, "ip": ip_addr(),
    }


# ---------- Seiten ----------

def chrome(d, W, H, title, idx, n):
    # Kopfzeile und Fusszeile mit Seitenpunkten; gibt den Inhaltsbereich zurueck
    pad = max(4, W // 60)
    f_m = font(max(11, H // 17))
    f_s = font(max(9, H // 23))
    d.text((pad, pad), title, font=f_m, fill=ACCENT)
    clock = datetime.datetime.now().strftime("%H:%M:%S")
    d.text((W - pad - d.textlength(clock, font=f_m), pad), clock, font=f_m, fill=WHITE)
    y = pad + lh(f_m)
    d.line([pad, y, W - pad, y], fill=GRID)
    fy = H - pad - lh(f_s)
    d.line([pad, fy - pad // 2, W - pad, fy - pad // 2], fill=GRID)
    gap = 10
    for i in range(n):
        cx = W - pad - (n - 1 - i) * gap - 3
        cy = fy + lh(f_s) // 2 - 1
        d.ellipse([cx - 3, cy - 3, cx + 3, cy + 3], fill=WHITE if i == idx else GRID)
    return y + pad, fy - pad


def page_system(d, W, H, top, bot):
    m = metrics()
    pad = max(4, W // 60)
    x0, x1 = pad, W - pad
    f_s = font(max(9, H // 23))
    f_m = font(max(11, H // 17))
    f_l = font(max(16, H // 7))
    y = top
    d.text((x0, y), "CPU", font=f_m, fill=ACCENT)
    txt = f"{m['cpu']:.0f} %"
    d.text((x1 - d.textlength(txt, font=f_l), y), txt, font=f_l, fill=color_pct(m["cpu"]))
    y += lh(f_l)
    bh = max(6, H // 36)
    bar(d, x0, y, x1 - x0, bh, m["cpu"])
    y += bh + pad // 2
    cw = (x1 - x0 - pad) // 2
    lw = int(d.textlength("C0 ", font=f_s)) + 2
    tw = int(d.textlength("100%", font=f_s))
    for i, c in enumerate(m["cores"]):
        cx = x0 + (i % 2) * (cw + pad)
        cy = y + (i // 2) * (lh(f_s) + 2)
        d.text((cx, cy), f"C{i}", font=f_s, fill=DIM)
        bar(d, cx + lw, cy + 3, cw - lw - tw - pad, lh(f_s) - 6, c)
        p = f"{c:.0f}%"
        d.text((cx + cw - d.textlength(p, font=f_s), cy), p, font=f_s, fill=WHITE)
    y += ((len(m["cores"]) + 1) // 2) * (lh(f_s) + 2) + pad // 2
    rows = [("Temperatur", f"{m['temp']:.1f} °C", color_temp(m["temp"])),
            ("Takt", f"{m['freq']:.0f} MHz", WHITE),
            ("Last", " ".join(f"{v:.2f}" for v in m["load"]), WHITE),
            ("Laufzeit", m["uptime"], WHITE)]
    for i in range(0, len(rows), 2):
        for j, (lab, val, col) in enumerate(rows[i:i + 2]):
            x = x0 + j * (cw + pad)
            d.text((x, y), lab, font=f_s, fill=DIM)
            d.text((x + cw - d.textlength(val, font=f_s), y), val, font=f_s, fill=col)
        y += lh(f_s)
    y += pad // 2
    for lab, pct, det in [("RAM", m["ram"], m["ram_txt"]), ("Speicher", m["disk"], m["disk_txt"])]:
        d.text((x0, y), lab, font=f_s, fill=DIM)
        d.text((x1 - d.textlength(det, font=f_s), y), det, font=f_s, fill=WHITE)
        y += lh(f_s)
        bar(d, x0, y, x1 - x0, max(5, bh // 2 + 1), pct)
        y += max(5, bh // 2 + 1) + pad // 2
    return f"IP {m['ip']}"


def ctext(d, cx, cw, y, txt, f, fill):
    d.text((cx + (cw - d.textlength(txt, font=f)) / 2, y), txt, font=f, fill=fill)


def ell(d, cx, cy, r, fill):
    d.ellipse([int(cx - r), int(cy - r), int(cx + r), int(cy + r)], fill=fill)


def wolke(d, x, y, s, col=(190, 200, 212)):
    def c(cx, cy, r):
        ell(d, x + cx * s, y + cy * s, r * s, col)
    c(0.32, 0.55, 0.20)
    c(0.55, 0.42, 0.27)
    c(0.78, 0.58, 0.18)
    d.rectangle([int(x + 0.14 * s), int(y + 0.55 * s), int(x + 0.82 * s), int(y + 0.76 * s)], fill=col)


def sonne(d, cx, cy, r):
    ell(d, cx, cy, r, YELLOW)
    for k in range(8):
        a = k * math.pi / 4
        d.line([cx + math.cos(a) * (r + 2), cy + math.sin(a) * (r + 2),
                cx + math.cos(a) * (r + 2 + r * 0.6), cy + math.sin(a) * (r + 2 + r * 0.6)],
               fill=YELLOW, width=2)


REGEN_CODES = set(range(51, 68)) | {80, 81, 82}
SCHNEE_CODES = set(range(71, 78)) | {85, 86}
GEWITTER_CODES = set(range(95, 100))


def wetter_icon(d, x, y, s, code):
    code = code or 0
    w = max(2, s // 16)
    if code in (0, 1):
        sonne(d, x + s / 2, y + s / 2, s * 0.22)
    elif code == 2:
        sonne(d, x + s * 0.36, y + s * 0.36, s * 0.16)
        wolke(d, x, y + s * 0.06, s)
    elif code in (45, 48):
        wolke(d, x, y - s * 0.12, s)
        for k in range(2):
            yy = y + s * (0.76 + 0.12 * k)
            d.line([x + s * 0.18, yy, x + s * 0.82, yy], fill=DIM, width=w)
    elif code in REGEN_CODES:
        wolke(d, x, y - s * 0.12, s)
        for xx in (0.3, 0.5, 0.7):
            d.line([x + xx * s, y + s * 0.70, x + (xx - 0.07) * s, y + s * 0.92], fill=ACCENT, width=w)
    elif code in SCHNEE_CODES:
        wolke(d, x, y - s * 0.12, s)
        for xx in (0.3, 0.5, 0.7):
            ell(d, x + xx * s, y + s * 0.84, max(2, s // 14), WHITE)
    elif code in GEWITTER_CODES:
        wolke(d, x, y - s * 0.12, s)
        blitz = [(0.52, 0.62), (0.40, 0.80), (0.50, 0.80), (0.44, 0.97), (0.62, 0.74), (0.51, 0.74)]
        d.polygon([(x + bx * s, y + by * s) for bx, by in blitz], fill=YELLOW)
    else:
        wolke(d, x, y, s)


def page_wetter(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    f_m = font(max(11, H // 17))
    f_xl = font(max(20, H // 4))
    isz = max(40, H // 5)
    data, err, ts = SOURCES["wetter"].get()
    if data is None:
        d.text((pad, top), fit(d, err or "lade Wetterdaten …", f_s, W - 2 * pad), font=f_s, fill=RED if err else DIM)
        return f"{WETTER_ORT}  ·  Stand --:--"
    wetter_icon(d, W - pad - isz, top, isz, data.get("code"))
    t = f"{data['temp']:.0f} °C"
    d.text((pad, top), t, font=f_xl, fill=color_temp(data["temp"]))
    x = pad + d.textlength(t, font=f_xl) + pad
    maxw = W - pad - isz - pad - x
    y = top + pad // 2
    d.text((x, y), fit(d, data["text"], f_m, maxw), font=f_m, fill=WHITE)
    y += lh(f_m)
    for line in (f"gefühlt {data['gefuehlt']:.0f} °C", f"Wind {data['wind']:.0f} km/h",
                 f"Feuchte {data['feuchte']:.0f} %"):
        d.text((x, y), fit(d, line, f_s, maxw), font=f_s, fill=DIM)
        y += lh(f_s)
    ysep = max(y, top + lh(f_xl), top + isz) + pad // 2
    d.line([pad, ysep, W - pad, ysep], fill=GRID)
    tag = data.get("tag", {})
    y = ysep + pad // 2
    if tag.get("min") is not None:
        summ = f"Heute {tag['min']:.0f} – {tag['max']:.0f} °C"
        if tag.get("regen") is not None:
            summ += f"  ·  Regen bis {tag['regen']:.0f} %"
        d.text((pad, y), fit(d, summ, f_m, W - 2 * pad), font=f_m, fill=WHITE)
        y += lh(f_m)
        sonne_t = tag.get("sonne") or (None, None)
        if sonne_t[0] and sonne_t[1]:
            d.text((pad, y), f"Sonne {sonne_t[0]} bis {sonne_t[1]}", font=f_s, fill=DIM)
        y += lh(f_s) + 2
    stunden = data.get("stunden", [])
    if stunden:
        colw = (W - 2 * pad) // len(stunden)
        for i, st in enumerate(stunden):
            cx = pad + i * colw
            ctext(d, cx, colw, y, f"{st['h']:02d}", f_s, DIM)
            tt = "–" if st["temp"] is None else f"{st['temp']:.0f}°"
            ctext(d, cx, colw, y + lh(f_s), tt, f_m, WHITE)
            pr = "–" if st["regen"] is None else f"{st['regen']:.0f}%"
            ctext(d, cx, colw, y + lh(f_s) + lh(f_m), pr, f_s, ACCENT if (st["regen"] or 0) >= 40 else DIM)
        y += lh(f_s) + lh(f_m) + lh(f_s)
    morgen = data.get("morgen", {})
    if morgen.get("min") is not None and morgen.get("max") is not None:
        ym = y + 2
        d.line([pad, ym, W - pad, ym], fill=GRID)
        ym += 4
        isz2 = max(18, H // 12)
        wetter_icon(d, pad, ym, isz2, morgen.get("code"))
        txt = f"Morgen {morgen['min']:.0f} – {morgen['max']:.0f} °C"
        if morgen.get("regen") is not None:
            txt += f"  ·  Regen {morgen['regen']:.0f} %"
        d.text((pad + isz2 + 6, ym + (isz2 - lh(f_m)) // 2), fit(d, txt, f_m, W - 2 * pad - isz2 - 6),
               font=f_m, fill=WHITE)
    if err:
        d.text((pad, bot - lh(f_s)), fit(d, f"Fehler: {err}", f_s, W - 2 * pad), font=f_s, fill=RED)
    stand = datetime.datetime.fromtimestamp(ts).strftime("%H:%M") if ts else "--:--"
    return f"{WETTER_ORT}  ·  Stand {stand}"


def page_bvg(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    f_m = font(max(11, H // 17))
    f_b = font(max(11, H // 17), True)
    data, err, ts = SOURCES["bvg"].get()
    if data is None:
        d.text((pad, top), fit(d, err or "lade Abfahrten …", f_s, W - 2 * pad), font=f_s, fill=RED if err else DIM)
        return f"{BVG_NAME}  ·  Stand --:--"
    if not data:
        d.text((pad, top), "keine Abfahrten in den nächsten 60 min", font=f_s, fill=DIM)
    y = top
    lw = 44
    for dep in data:
        if y + lh(f_m) > bot:
            break
        d.text((pad, y), fit(d, dep["linie"], f_b, lw), font=f_b, fill=ACCENT)
        if dep["ausfall"]:
            status, col = "fällt aus", RED
        elif dep["verspaetung"] > 0:
            status, col = f"+{dep['verspaetung']}", YELLOW
        else:
            status, col = "", DIM
        when = "jetzt" if dep["min"] == 0 else f"{dep['min']} min"
        right = when + (f"  {status}" if status else "")
        rw = d.textlength(right, font=f_m)
        d.text((W - pad - rw, y), right, font=f_m, fill=col if status else WHITE)
        d.text((pad + lw, y), fit(d, dep["ziel"], f_m, W - 2 * pad - lw - rw - 6), font=f_m, fill=WHITE)
        y += lh(f_m)
    stand = datetime.datetime.fromtimestamp(ts).strftime("%H:%M") if ts else "--:--"
    return f"{BVG_NAME}  ·  Stand {stand}"


def page_k8s(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    f_m = font(max(11, H // 17))
    data, err, ts = SOURCES["k8s"].get()
    if data is None:
        d.text((pad, top), fit(d, err or "lade Cluster-Daten …", f_s, W - 2 * pad), font=f_s, fill=RED if err else DIM)
        d.text((pad, top + lh(f_s)), fit(d, f"erwartet: {K8S_CONFIG}", f_s, W - 2 * pad), font=f_s, fill=DIM)
        return "Cluster"
    cl = data["cluster"]
    bh = max(6, H // 36)
    colw = (W - 2 * pad - pad) // 2
    y = top
    for i, (lab, pct, txt) in enumerate((("CPU", cl["cpu"], cl["cpu_txt"]), ("RAM", cl["ram"], cl["ram_txt"]))):
        x = pad + i * (colw + pad)
        head = f"{lab}  {pct:.0f} %" if pct is not None else f"{lab}  –"
        d.text((x, y), head, font=f_m, fill=color_pct(pct) if pct is not None else DIM)
        bar(d, x, y + lh(f_m), colw, bh, pct or 0)
        d.text((x, y + lh(f_m) + bh + 2), fit(d, txt or "keine Metriken", f_s, colw), font=f_s, fill=DIM)
    y += lh(f_m) + bh + lh(f_s) + 6
    d.line([pad, y - 3, W - pad, y - 3], fill=GRID)
    for n in data["nodes"]:
        if y + lh(f_m) > bot:
            break
        d.ellipse([pad, y + 5, pad + 7, y + 12], fill=GREEN if n["ready"] else RED)
        val = (f"CPU {n['cpu']:.0f}%  RAM {n['ram']:.0f}%"
               if n["cpu"] is not None and n["ram"] is not None else "keine Metriken")
        vw = d.textlength(val, font=f_s)
        d.text((pad + 14, y), fit(d, n["name"], f_m, W - 2 * pad - 14 - vw - 6), font=f_m, fill=WHITE)
        d.text((W - pad - vw, y + 2), val, font=f_s, fill=DIM)
        y += lh(f_m)
    pr = RED if data["nprob"] else GREEN
    if y + lh(f_s) <= bot:
        d.text((pad, y), f"Pods gesamt {data['total']}   Probleme {data['nprob']}", font=f_s, fill=pr)
        y += lh(f_s) + 2
    colw2 = (W - 2 * pad) // 2
    for i, (ns, cnt) in enumerate(data["ns"]):
        yy = y + (i // 2) * lh(f_s)
        if yy + lh(f_s) > bot:
            break
        d.text((pad + (i % 2) * colw2, yy), fit(d, f"{ns} {cnt}", f_s, colw2 - 6), font=f_s, fill=DIM)
    y += ((len(data["ns"]) + 1) // 2) * lh(f_s) + 2
    for p in data["problems"]:
        if y + lh(f_s) > bot:
            break
        txt = f"{p['name']}  {p['why']}  R{p['restarts']}"
        d.text((pad, y), fit(d, txt, f_s, W - 2 * pad), font=f_s, fill=YELLOW)
        y += lh(f_s)
    stand = datetime.datetime.fromtimestamp(ts).strftime("%H:%M:%S") if ts else "--:--:--"
    return f"Cluster live  ·  Stand {stand}"


# ---------- Terminal mit Anmeldung (USB-Tastatur) ----------

TERM_IDLE = float(os.environ.get("TERM_IDLE", "300"))
LOGIN_CMD = os.environ.get("LOGIN_CMD", "")
KBD_DEV = os.environ.get("KBD_DEV", "")
EV_KEY, EV_FMT = 1, "llHHi"
EV_SIZE = struct.calcsize(EV_FMT)
DEF_FG = WHITE
ANSI = [(0, 0, 0), (205, 49, 49), (13, 188, 121), (229, 229, 16), (36, 114, 200), (188, 63, 188),
        (17, 168, 205), (229, 229, 229), (102, 102, 102), (241, 76, 76), (35, 209, 139),
        (245, 245, 67), (59, 142, 234), (214, 112, 214), (41, 184, 219), (255, 255, 255)]
CUR = {"page": ""}
SHELL = None
KEYS = None


class Emu:
    # Kleiner VT100/xterm-Emulator: Schrift, Cursor, Loeschen, Scrollen, Farben, Verlauf
    def __init__(self, cols, rows):
        self.hist, self.view, self.reply = [], 0, bytearray()
        self.resize(cols, rows)

    def resize(self, cols, rows):
        # Inhalt bleibt erhalten; ueberzaehlige Zeilen oben wandern in den Verlauf
        old = getattr(self, "grid", None)
        self.cols, self.rows = max(20, cols), max(5, rows)
        if old is None:
            self.grid = [self._blank() for _ in range(self.rows)]
            self.x = self.y = 0
        else:
            while len(old) > self.rows:
                self.hist.append(old.pop(0))
                self.y = max(0, self.y - 1)
            for row in old:
                row[:] = (row + [(" ", DEF_FG)] * self.cols)[:self.cols]
            self.grid = old + [self._blank() for _ in range(self.rows - len(old))]
            self.x = min(self.x, self.cols - 1)
            self.y = min(self.y, self.rows - 1)
        self.fg, self.wrap, self.state, self.buf, self.priv = DEF_FG, False, "n", "", False
        self.saved = (0, 0)

    def _blank(self):
        return [(" ", DEF_FG)] * self.cols

    def visible(self):
        if self.view <= 0:
            return self.grid
        allr = self.hist + self.grid
        end = len(allr) - self.view
        part = allr[max(0, end - self.rows):max(0, end)]
        return [self._blank()] * (self.rows - len(part)) + part

    def feed(self, text):
        for ch in text:
            getattr(self, "_" + self.state)(ch)

    def _n(self, ch):
        if ch == "\x1b":
            self.state = "esc"
        elif ch == "\r":
            self.x, self.wrap = 0, False
        elif ch in "\n\x0b\x0c":
            self.lf()
        elif ch == "\b":
            self.x, self.wrap = max(0, self.x - 1), False
        elif ch == "\t":
            self.x, self.wrap = min(self.cols - 1, (self.x // 8 + 1) * 8), False
        elif ch >= " " and ch != "\x7f":
            self.put(ch)

    def _esc(self, ch):
        self.state = "n"
        if ch == "[":
            self.state, self.buf, self.priv = "csi", "", False
        elif ch == "]":
            self.state = "osc"
        elif ch in "()":
            self.state = "skip"
        elif ch == "7":
            self.saved = (self.x, self.y)
        elif ch == "8":
            self.x, self.y = self.saved
        elif ch == "M":
            self.ri()
        elif ch == "c":
            self.resize(self.cols, self.rows)

    def _skip(self, ch):
        self.state = "n"

    def _osc(self, ch):
        if ch == "\x07":
            self.state = "n"
        elif ch == "\x1b":
            self.state = "oscesc"

    def _oscesc(self, ch):
        self.state = "n"

    def _csi(self, ch):
        if ch in "?>=!" and not self.buf:
            self.priv = True
        elif ch.isdigit() or ch in ";:":
            self.buf += ch
        elif "@" <= ch <= "~":
            self.state = "n"
            self.csi(ch)
        elif ch == "\x1b":
            self.state = "esc"

    def csi(self, f):
        ps = [int(p) if p.isdigit() else 0 for p in self.buf.split(";")] if self.buf else []

        def p(i, d=1):
            v = ps[i] if i < len(ps) else 0
            return v if v else d

        if f == "A":
            self.y = max(0, self.y - p(0))
        elif f == "B":
            self.y = min(self.rows - 1, self.y + p(0))
        elif f == "C":
            self.x = min(self.cols - 1, self.x + p(0))
        elif f == "D":
            self.x = max(0, self.x - p(0))
        elif f in "Hf":
            self.y = min(self.rows - 1, p(0) - 1)
            self.x = min(self.cols - 1, p(1) - 1)
        elif f == "G":
            self.x = min(self.cols - 1, p(0) - 1)
        elif f == "d":
            self.y = min(self.rows - 1, p(0) - 1)
        elif f == "J":
            self.erase_display(ps[0] if ps else 0)
        elif f == "K":
            self.erase_line(ps[0] if ps else 0)
        elif f == "m":
            self.sgr(ps or [0])
        elif f == "@":
            row = self.grid[self.y]
            row[self.x:self.x] = [(" ", DEF_FG)] * p(0)
            del row[self.cols:]
        elif f == "P":
            row = self.grid[self.y]
            del row[self.x:self.x + p(0)]
            row += [(" ", DEF_FG)] * (self.cols - len(row))
        elif f == "X":
            row = self.grid[self.y]
            for i in range(self.x, min(self.cols, self.x + p(0))):
                row[i] = (" ", DEF_FG)
        elif f == "L":
            for _ in range(min(p(0), self.rows - self.y)):
                self.grid.pop()
                self.grid.insert(self.y, self._blank())
        elif f == "M":
            for _ in range(min(p(0), self.rows - self.y)):
                self.grid.pop(self.y)
                self.grid.append(self._blank())
        elif f == "S":
            for _ in range(p(0)):
                self.scroll()
        elif f == "n" and ps and ps[0] == 6:
            self.reply += f"\x1b[{self.y + 1};{self.x + 1}R".encode()
        elif f == "c":
            self.reply += b"\x1b[?6c"
        elif f == "s":
            self.saved = (self.x, self.y)
        elif f == "u":
            self.x, self.y = self.saved

    def erase_display(self, m):
        if m == 0:
            self.erase_line(0)
            for r in range(self.y + 1, self.rows):
                self.grid[r] = self._blank()
        elif m == 1:
            for r in range(0, self.y):
                self.grid[r] = self._blank()
            self.erase_line(1)
        else:
            for r in range(self.rows):
                self.grid[r] = self._blank()

    def erase_line(self, m):
        row = self.grid[self.y]
        a, b = {0: (self.x, self.cols), 1: (0, self.x + 1), 2: (0, self.cols)}.get(m, (self.x, self.cols))
        for i in range(a, b):
            row[i] = (" ", DEF_FG)

    def sgr(self, ps):
        i = 0
        while i < len(ps):
            v = ps[i]
            if v in (0, 39):
                self.fg = DEF_FG
            elif 30 <= v <= 37:
                self.fg = ANSI[v - 30]
            elif 90 <= v <= 97:
                self.fg = ANSI[v - 82]
            elif v in (38, 48):
                if i + 1 < len(ps) and ps[i + 1] == 5:
                    n = ps[i + 2] if i + 2 < len(ps) else 0
                    if v == 38 and n < 16:
                        self.fg = ANSI[n]
                    i += 2
                elif i + 1 < len(ps) and ps[i + 1] == 2:
                    i += 4
            i += 1

    def put(self, ch):
        if self.wrap:
            self.wrap = False
            self.x = 0
            self.lf()
        self.grid[self.y][self.x] = (ch, self.fg)
        if self.x >= self.cols - 1:
            self.wrap = True
        else:
            self.x += 1

    def lf(self):
        self.wrap = False
        if self.y >= self.rows - 1:
            self.scroll()
        else:
            self.y += 1

    def ri(self):
        if self.y == 0:
            self.grid.pop()
            self.grid.insert(0, self._blank())
        else:
            self.y -= 1

    def scroll(self):
        self.hist.append(self.grid.pop(0))
        if len(self.hist) > 1000:
            del self.hist[:len(self.hist) - 1000]
        self.grid.append(self._blank())


def _kill(pid):
    # erst SIGHUP, dann SIGKILL an die ganze Sitzung, danach einsammeln
    for sig in (signal.SIGHUP, signal.SIGKILL):
        try:
            os.killpg(pid, sig)
        except OSError:
            pass
        t_end = time.time() + 1.0
        while time.time() < t_end:
            try:
                if os.waitpid(pid, os.WNOHANG)[0]:
                    return
            except ChildProcessError:
                return
            time.sleep(0.05)


class Shell:
    # Startet login im Pseudo-Terminal, haelt die Sitzung und wiederholt den Start nach Ende
    def __init__(self):
        self.lock = threading.Lock()
        self.emu, self.fd, self.pid = None, None, None
        self.cols = self.rows = 0
        self.last_key = time.time()
        threading.Thread(target=self._loop, daemon=True).start()

    def size(self, cols, rows):
        with self.lock:
            if (cols, rows) == (self.cols, self.rows) and self.emu is not None:
                return
            self.cols, self.rows = cols, rows
            if self.emu is None:
                self.emu = Emu(cols, rows)
            else:
                self.emu.resize(cols, rows)
            self._winsize()

    def _winsize(self):
        if self.fd is not None:
            try:
                fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", self.rows, self.cols, 0, 0))
            except OSError:
                pass

    def _spawn(self):
        cmd = LOGIN_CMD or shutil.which("login") or "/bin/login"
        cols, rows = self.cols, self.rows
        pid, fd = pty.fork()
        if pid == 0:
            try:
                fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
                os.closerange(3, 256)
                os.environ["TERM"] = "vt100"
                os.execvp(cmd, [cmd])
            finally:
                os._exit(127)
        return pid, fd

    def _loop(self):
        while True:
            if self.emu is None:
                time.sleep(0.2)
                continue
            pid, fd = self._spawn()
            with self.lock:
                self.pid, self.fd = pid, fd
                self._winsize()
            self.last_key = time.time()
            dec = codecs.getincrementaldecoder("utf-8")("replace")
            why = "Sitzung beendet"
            while True:
                try:
                    ready, _, _ = select.select([fd], [], [], 1.0)
                except (OSError, ValueError):
                    break
                if TERM_IDLE and time.time() - self.last_key > TERM_IDLE:
                    why = "Gesperrt nach Inaktivität"
                    break
                if not ready:
                    continue
                try:
                    data = os.read(fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                with self.lock:
                    self.emu.feed(dec.decode(data))
                    if self.emu.reply:
                        try:
                            os.write(fd, bytes(self.emu.reply))
                        except OSError:
                            pass
                        self.emu.reply.clear()
            with self.lock:
                self.emu.feed(f"\r\n[{why}]\r\n")
                self.pid, self.fd = None, None
            _kill(pid)
            try:
                os.close(fd)
            except OSError:
                pass
            time.sleep(1)

    def write(self, data):
        self.last_key = time.time()
        with self.lock:
            if self.fd is not None:
                try:
                    os.write(self.fd, data)
                except OSError:
                    pass
            if self.emu is not None:
                self.emu.view = 0

    def page_scroll(self, up):
        with self.lock:
            if self.emu is None:
                return
            step = max(1, self.rows // 2) * (1 if up else -1)
            self.emu.view = max(0, min(len(self.emu.hist), self.emu.view + step))


SPECIAL = {1: b"\x1b", 14: b"\x7f", 15: b"\t", 28: b"\r", 96: b"\r", 111: b"\x1b[3~", 110: b"\x1b[2~",
           102: b"\x1b[H", 107: b"\x1b[F", 104: b"\x1b[5~", 109: b"\x1b[6~", 103: b"\x1b[A",
           108: b"\x1b[B", 106: b"\x1b[C", 105: b"\x1b[D"}
LETTERS = {16: "q", 17: "w", 18: "e", 19: "r", 20: "t", 21: "z", 22: "u", 23: "i", 24: "o", 25: "p",
           30: "a", 31: "s", 32: "d", 33: "f", 34: "g", 35: "h", 36: "j", 37: "k", 38: "l",
           44: "y", 45: "x", 46: "c", 47: "v", 48: "b", 49: "n", 50: "m"}
ALTGR_LETTER = {16: "@", 18: "€"}
# Deutsches Tastaturlayout (QWERTZ): Linux-Taste -> (normal, Shift, AltGr)
DE = {2: ("1", "!"), 3: ("2", '"', "²"), 4: ("3", "§", "³"), 5: ("4", "$"), 6: ("5", "%"),
      7: ("6", "&"), 8: ("7", "/", "{"), 9: ("8", "(", "["), 10: ("9", ")", "]"), 11: ("0", "=", "}"),
      12: ("ß", "?", "\\"), 13: ("´", "`"), 26: ("ü", "Ü"), 27: ("+", "*", "~"), 39: ("ö", "Ö"),
      40: ("ä", "Ä"), 41: ("^", "°"), 43: ("#", "'"), 51: (",", ";"), 52: (".", ":"), 53: ("-", "_"),
      57: (" ", " "), 86: ("<", ">", "|")}


def translate(code, shift, ctrl, altgr, caps):
    if code in SPECIAL:
        return SPECIAL[code]
    if code in LETTERS:
        if altgr and code in ALTGR_LETTER:
            return ALTGR_LETTER[code].encode("utf-8")
        ch = LETTERS[code]
        ch = ch.upper() if shift != caps else ch
    elif code in DE:
        e = DE[code]
        if altgr and len(e) > 2:
            ch = e[2]
        elif shift and len(e) > 1:
            ch = e[1]
        else:
            ch = e[0]
    else:
        return b""
    if ctrl and len(ch) == 1 and ch.isascii() and ch.isalpha():
        return bytes([ord(ch.upper()) - 64])
    return ch.encode("utf-8")


def find_kbd():
    try:
        txt = open("/proc/bus/input/devices", encoding="utf-8").read()
    except OSError:
        return None
    for block in txt.split("\n\n"):
        for line in block.splitlines():
            if line.startswith("H: Handlers="):
                hs = line.split("=", 1)[1].split()
                if "kbd" in hs:
                    ev = [h for h in hs if h.startswith("event")]
                    if ev:
                        return f"/dev/input/{ev[0]}"
    return None


class Keys(threading.Thread):
    # Liest die USB-Tastatur und schickt die Zeichen an die Shell (nur auf der Terminal-Seite)
    def __init__(self, shell, active):
        super().__init__(daemon=True)
        self.shell, self.active = shell, active
        self.mods, self.caps, self.status = set(), False, ""

    def run(self):
        while True:
            dev = KBD_DEV or find_kbd()
            if not dev:
                self.status = "keine USB-Tastatur"
                time.sleep(3)
                continue
            try:
                with open(dev, "rb", buffering=0) as f:
                    self.status = ""
                    while True:
                        raw = f.read(EV_SIZE)
                        if len(raw) < EV_SIZE:
                            break
                        _, _, typ, code, val = struct.unpack(EV_FMT, raw)
                        if typ == EV_KEY:
                            self.key(code, val)
            except OSError as e:
                self.status = f"Tastatur: {e.strerror or e}"
            time.sleep(2)

    def key(self, code, val):
        if code in (42, 54, 29, 97, 56, 100):
            if val == 1:
                self.mods.add(code)
            elif val == 0:
                self.mods.discard(code)
            return
        if code == 58 and val == 1:
            self.caps = not self.caps
            return
        if val not in (1, 2):
            return
        shift = bool(self.mods & {42, 54})
        if code in (104, 109) and shift:
            self.shell.page_scroll(code == 104)
            return
        if not self.active():
            return
        data = translate(code, shift, bool(self.mods & {29, 97}), 100 in self.mods, self.caps)
        if data:
            self.shell.write(data)


def page_terminal(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    f = font(max(10, H // 22), mono=True)
    if SHELL is None:
        d.text((pad, top), "Terminal wird gestartet …", font=f_s, fill=DIM)
        return "Terminal"
    try:
        asc, desc = f.getmetrics()
        ch_h = asc + desc
    except AttributeError:
        ch_h = lh(f)
    cw = d.textlength("M", font=f)
    cols = max(20, int((W - 2 * pad) // cw))
    rows = max(5, int((bot - top) // ch_h))
    SHELL.size(cols, rows)
    with SHELL.lock:
        emu = SHELL.emu
        grid = emu.visible()
        cx, cy, live = emu.x, emu.y, emu.view == 0
    for r, row in enumerate(grid[:rows]):
        y = top + r * ch_h
        c = 0
        while c < len(row):
            col = row[c][1]
            j, s = c, ""
            while j < len(row) and row[j][1] == col:
                s += row[j][0]
                j += 1
            if s.strip():
                d.text((pad + c * cw, y), s, font=f, fill=col)
            c = j
    if live and cy < len(grid) and cx < len(grid[cy]):
        x0, y0 = pad + cx * cw, top + cy * ch_h
        d.rectangle([x0, y0, x0 + cw - 1, y0 + ch_h - 1], fill=WHITE)
        d.text((x0, y0), grid[cy][cx][0], font=f, fill=BG)
    status = KEYS.status if KEYS is not None and KEYS.status else "Tastatur ok"
    return f"{status}  ·  Shift+Bild ↑↓ = Verlauf"


def page_desktop(d, W, H, top, bot):
    # Wird in frame_for direkt als Spiegelbild gezeichnet; diese Funktion nur als Platzhalter
    return "Desktop"


PAGE_FUNCS = {"system": page_system, "wetter": page_wetter, "bvg": page_bvg, "k8s": page_k8s,
              "desktop": page_desktop, "terminal": page_terminal}


def render(name, W, H, idx, n):
    img = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(img)
    fn = PAGE_FUNCS.get(name)
    top, bot = chrome(d, W, H, TITLES.get(name, name), idx, n)
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    fy = H - pad - lh(f_s)
    if fn is None:
        d.text((pad, top), f"Seite '{name}' gibt es nicht", font=f_s, fill=RED)
        footer = "unbekannte Seite"
    else:
        footer = fn(d, W, H, top, bot)
    d.text((pad, fy), fit(d, footer, f_s, W - 2 * pad - n * 10 - 6), font=f_s, fill=DIM)
    return img


def desktop_frame(fw, fh, idx, n):
    data, err, ts = SOURCES["desktop"].get()
    img = Image.new("RGB", (fw, fh), (0, 0, 0))
    if data is None:
        dd = ImageDraw.Draw(img)
        f_s = font(max(9, fh // 23))
        dd.text((4, 4), fit(dd, err or "Desktop wird geladen …", f_s, fw - 8), font=f_s,
                fill=RED if err else DIM)
    else:
        src = data.rotate(ROTATE, expand=True) if ROTATE in (90, 270) else data
        scale = min(fw / src.width, fh / src.height)
        nw, nh = max(1, round(src.width * scale)), max(1, round(src.height * scale))
        img.paste(src.resize((nw, nh), Image.BILINEAR), ((fw - nw) // 2, (fh - nh) // 2))
    dd = ImageDraw.Draw(img)
    for i in range(n):
        cx = fw - 6 - (n - 1 - i) * 7
        dd.ellipse([cx - 2, fh - 8, cx + 2, fh - 4], fill=WHITE if i == idx else GRID)
    return img


def frame_for(name, fw, fh, idx, n):
    if name == "desktop":
        return desktop_frame(fw, fh, idx, n)
    if ROTATE in (90, 270):
        img = render(name, fh, fw, idx, n).rotate(ROTATE, expand=True)
    else:
        img = render(name, fw, fh, idx, n)
    if img.size != (fw, fh):
        img = img.resize((fw, fh))
    return img


# ---------- Taste ----------

class Button(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.events = []
        self.lock = threading.Lock()

    def push(self, ev):
        with self.lock:
            self.events.append(ev)

    def pop(self):
        with self.lock:
            ev, self.events = self.events, []
        return ev

    def run(self):
        for cmd in (["pinctrl", "set", str(BTN_PIN), "ip", "pu"], ["raspi-gpio", "set", str(BTN_PIN), "pu"]):
            try:
                if subprocess.run(cmd, capture_output=True).returncode == 0:
                    break
            except OSError:
                pass
        try:
            fd = os.open(GPIO_DEV, os.O_RDWR | os.O_SYNC)
            gm = mmap.mmap(fd, 4096, mmap.MAP_SHARED, mmap.PROT_READ)
        except OSError as e:
            log(f"Taste: kein GPIO-Zugriff ({e}). Seitenwechsel per Taste deaktiviert.")
            return
        bit = 1 << BTN_PIN
        down, quiet = None, 0.0
        log(f"Taste an GPIO {BTN_PIN}: Tipp = naechste Seite, halten = Display aus/an")
        while True:
            pressed = not (struct.unpack_from("<I", gm, 0x34)[0] & bit)
            now = time.time()
            if down is None:
                if pressed and now >= quiet:
                    down = now
            elif not pressed:
                dur = now - down
                down, quiet = None, now + 0.05
                if dur >= 0.03:
                    self.push("long" if dur >= LONG_PRESS else "tap")
            time.sleep(0.01)


# ---------- Framebuffer ----------

def find_fb():
    if FB_DEV:
        return FB_DEV, f"{FB_SYS}/fb{FB_IDX}"
    for sysdir in sorted(glob.glob(f"{FB_SYS}/fb*")):
        name = read(f"{sysdir}/name")
        if name and "vc4" not in name.lower():
            return f"/dev/fb{os.path.basename(sysdir)[2:]}", sysdir
    return None, None


def fb_geometry(sysdir):
    try:
        w, h = [int(v) for v in read(f"{sysdir}/virtual_size", "").split(",")]
    except ValueError:
        w, h = 320, 240
    bpp = int(read(f"{sysdir}/bits_per_pixel", "16") or 16)
    return w, h, bpp


def to_bytes(img, bpp):
    if bpp == 32:
        r, g, b = img.split()
        return Image.merge("RGBA", (b, g, r, Image.new("L", img.size, 255))).tobytes()
    if np is not None:
        a = np.asarray(img, dtype=np.uint16)
        v = ((a[..., 0] >> 3) << 11) | ((a[..., 1] >> 2) << 5) | (a[..., 2] >> 3)
        return v.astype("<u2").tobytes()
    data = img.tobytes()
    out = bytearray(len(data) // 3 * 2)
    for i in range(len(data) // 3):
        r, g, b = data[3 * i], data[3 * i + 1], data[3 * i + 2]
        v = ((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3)
        out[2 * i] = v & 0xFF
        out[2 * i + 1] = v >> 8
    return bytes(out)


def run_fb(dev, sysdir, btn):
    fw, fh, bpp = fb_geometry(sysdir)
    size = fw * fh * bpp // 8
    log(f"Framebuffer {dev}: {fw}x{fh}, {bpp} bpp, Seiten: {', '.join(PAGES)}")
    idx, on, off_drawn, n = 0, True, False, 0
    CUR["page"] = PAGES[0]
    with open(dev, "r+b", buffering=0) as f:
        try:
            mm = mmap.mmap(f.fileno(), size)
            log("Schreibweg: mmap")
        except (OSError, ValueError) as e:
            mm = None
            log(f"mmap nicht moeglich ({e}), nutze write()")
        try:
            while True:
                for ev in btn.pop():
                    if ev == "tap":
                        idx = (idx + 1) % len(PAGES)
                        CUR["page"] = PAGES[idx]
                        log(f"Seite: {PAGES[idx]}")
                    elif ev == "long":
                        on = not on
                        log(f"Display {'an' if on else 'aus'}")
                data = None
                if on:
                    data = to_bytes(frame_for(PAGES[idx], fw, fh, idx, len(PAGES)), bpp)
                    off_drawn = False
                elif not off_drawn:
                    data = bytes(size)
                    off_drawn = True
                if data is not None:
                    if mm is not None:
                        mm[:len(data)] = data
                        mm.flush()
                    else:
                        f.seek(0)
                        f.write(data)
                n += 1
                if MAX_FRAMES and n >= MAX_FRAMES:
                    return
                time.sleep(INTERVAL)
        finally:
            if mm is not None:
                mm.close()


def preview():
    W = int(os.environ.get("PREVIEW_W", "320"))
    H = int(os.environ.get("PREVIEW_H", "240"))
    names = [p for p in PAGES if p in PAGE_FUNCS] or ["system"]
    name = PREVIEW_PAGE if PREVIEW_PAGE in PAGE_FUNCS else names[0]
    idx = names.index(name) if name in names else 0
    frame_for(name, W, H, idx, len(names)).save(PREVIEW)
    log(f"Vorschau gespeichert: {PREVIEW} ({name})")


def main():
    if PREVIEW:
        preview()
        return
    for p in PAGES:
        if p not in PAGE_FUNCS:
            log(f"Unbekannte Seite ignoriert: {p}")
    PAGES[:] = [p for p in PAGES if p in PAGE_FUNCS]
    if not PAGES:
        log("Keine gueltigen Seiten konfiguriert.")
        return
    global SHELL, KEYS
    if "terminal" in PAGES:
        SHELL = Shell()
        KEYS = Keys(SHELL, lambda: CUR["page"] == "terminal")
        KEYS.start()
    btn = Button()
    btn.start()
    log("Dashboard startet")
    while True:
        dev, sysdir = find_fb()
        if dev and os.path.exists(dev) and os.path.isdir(sysdir):
            try:
                run_fb(dev, sysdir, btn)
            except OSError as e:
                log(f"Schreibfehler auf {dev}: {e}. Neuer Versuch in 5 s.")
        else:
            log("Kein SPI-Framebuffer gefunden (fb1). Neuer Versuch in 5 s.")
        if MAX_FRAMES:
            return
        time.sleep(5)


if __name__ == "__main__":
    main()
PYDASH
    chmod 755 "$PY_DASH"
    cat > "$UNIT" <<EOF
[Unit]
Description=RB-TFT3.2 Systemdashboard (rb-tft32-setup.sh)
After=multi-user.target

[Service]
Environment=ROTATE=0
Environment=INTERVAL=1
Environment=PAGES=system,wetter,bvg,k8s,desktop,terminal
Environment=TERM_IDLE=300
Environment=DESK_USER=$TARGET_USER
Environment=XDG_RUNTIME_DIR=/run/user/$uid
Environment=WAYLAND_DISPLAY=$sock
Environment=GRIM_SCALE=0.5
Environment="WETTER_LAT=52.5416"
Environment="WETTER_LON=13.3495"
Environment="WETTER_ORT=Wedding 13353"
Environment=BVG_STOP=900009105
Environment="BVG_NAME=Seestr./Amrumer Str."
Environment=K8S_CONFIG=/etc/rb-tft32/kubeconfig
ExecStart=/usr/bin/python3 $PY_DASH
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    ok "Dashboard geschrieben: $PY_DASH"
  else
    cat > "$PY_MIRROR" <<'PYMIRROR'
#!/usr/bin/env python3
# rb-tft32-mirror.py - spiegelt den Wayland-Desktop (labwc) per grim in den SPI-Framebuffer.
import datetime, glob, io, mmap, os, subprocess, time
from PIL import Image

FB_DEV = os.environ.get("FB_DEV", "")
FB_SYS = os.environ.get("FB_SYS", "/sys/class/graphics")
FB_SYSDIR = os.environ.get("FB_SYSDIR", "")
ROTATE = int(os.environ.get("ROTATE", "0"))
SCALE = os.environ.get("GRIM_SCALE", "0.5")
INTERVAL = float(os.environ.get("INTERVAL", "0.5"))
MAX_FRAMES = int(os.environ.get("MAX_FRAMES", "0"))
GRIM = os.environ.get("GRIM", "grim")

try:
    import numpy as np
except ImportError:
    np = None


def log(msg):
    print(datetime.datetime.now().strftime("%H:%M:%S"), msg, flush=True)


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def find_fb():
    if FB_DEV:
        return FB_DEV, FB_SYSDIR or os.path.join(FB_SYS, "fb" + FB_DEV[-1])
    for sysdir in sorted(glob.glob(f"{FB_SYS}/fb*")):
        name = read(f"{sysdir}/name")
        if name and "vc4" not in name.lower():
            return f"/dev/fb{os.path.basename(sysdir)[2:]}", sysdir
    return None, None


def geometry(sysdir):
    try:
        w, h = [int(v) for v in read(f"{sysdir}/virtual_size", "").split(",")]
    except ValueError:
        w, h = 320, 240
    bpp = int(read(f"{sysdir}/bits_per_pixel", "16") or 16)
    return w, h, bpp


def to_bytes(img, bpp):
    if bpp == 32:
        r, g, b = img.split()
        return Image.merge("RGBA", (b, g, r, Image.new("L", img.size, 255))).tobytes()
    if np is not None:
        a = np.asarray(img, dtype=np.uint16)
        v = ((a[..., 0] >> 3) << 11) | ((a[..., 1] >> 2) << 5) | (a[..., 2] >> 3)
        return v.astype("<u2").tobytes()
    data = img.tobytes()
    out = bytearray(len(data) // 3 * 2)
    for i in range(len(data) // 3):
        r, g, b = data[3 * i], data[3 * i + 1], data[3 * i + 2]
        v = ((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3)
        out[2 * i] = v & 0xFF
        out[2 * i + 1] = v >> 8
    return bytes(out)


def capture():
    try:
        res = subprocess.run([GRIM, "-s", SCALE, "-t", "ppm", "-"], capture_output=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise RuntimeError(f"grim nicht ausfuehrbar: {e}")
    if res.returncode != 0 or not res.stdout:
        msg = res.stderr.decode(errors="replace").strip() or f"Exit-Code {res.returncode}"
        raise RuntimeError(f"grim fehlgeschlagen: {msg}")
    return Image.open(io.BytesIO(res.stdout)).convert("RGB")


def fit(img, W, H):
    if ROTATE in (90, 270):
        img = img.rotate(ROTATE, expand=True)
    # Seitenverhaeltnis erhalten, auch vergroessern (thumbnail() wuerde nur verkleinern)
    scale = min(W / img.width, H / img.height)
    nw = max(1, round(img.width * scale))
    nh = max(1, round(img.height * scale))
    img = img.resize((nw, nh), Image.BILINEAR)
    canvas = Image.new("RGB", (W, H), (0, 0, 0))
    canvas.paste(img, ((W - nw) // 2, (H - nh) // 2))
    return canvas


def main():
    dev, sysdir = find_fb()
    while not dev:
        log("Kein SPI-Framebuffer gefunden. Neuer Versuch in 5 s.")
        time.sleep(5)
        dev, sysdir = find_fb()
    W, H, bpp = geometry(sysdir)
    size = W * H * bpp // 8
    log(f"Desktop-Spiegel auf {dev}: {W}x{H}, {bpp} bpp, Drehung {ROTATE}, grim-Skalierung {SCALE}")
    n = 0
    errs = 0
    with open(dev, "r+b", buffering=0) as f:
        mm = mmap.mmap(f.fileno(), size)
        try:
            while True:
                try:
                    frame = fit(capture(), W, H)
                    mm[:size] = to_bytes(frame, bpp)
                    mm.flush()
                    errs = 0
                except Exception as e:
                    errs += 1
                    if errs in (1, 10) or errs % 60 == 0:
                        log(f"Fehler ({errs}x): {e}")
                    time.sleep(5 if errs > 1 else 1)
                    continue
                n += 1
                if MAX_FRAMES and n >= MAX_FRAMES:
                    break
                time.sleep(INTERVAL)
        finally:
            mm.close()


if __name__ == "__main__":
    main()
PYMIRROR
    chmod 755 "$PY_MIRROR"
    cat > "$UNIT" <<EOF
[Unit]
Description=RB-TFT3.2 Desktop-Spiegel (rb-tft32-setup.sh)
After=multi-user.target

[Service]
User=$TARGET_USER
Group=video
Environment=XDG_RUNTIME_DIR=/run/user/$uid
Environment=WAYLAND_DISPLAY=$sock
Environment=GRIM_SCALE=0.5
Environment=INTERVAL=0.5
ExecStart=/usr/bin/python3 $PY_MIRROR
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    ok "Desktop-Spiegel geschrieben: $PY_MIRROR (Benutzer $TARGET_USER, Socket $sock)"
  fi
  ok "Dienst geschrieben: $UNIT"
}

cmd_install() {
  need_root
  [[ -f "$CFG" ]] || die "$CFG nicht gefunden."
  [[ -d "$OVL_DIR" ]] || die "$OVL_DIR nicht gefunden."
  info "System pruefen"
  check_platform
  choose_mode
  resolve_user
  install_packages
  fetch_overlay
  cleanup_old install
  info "Overlay und Dienst einrichten"
  cp -f "$OVL_FOUND" "$OVL_DIR/$OVL_NAME.dtbo" && ok "Overlay installiert: $OVL_DIR/$OVL_NAME.dtbo"
  write_mode_files
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable rb-tft32.service >/dev/null 2>&1 && ok "Dienst aktiviert (startet nach dem Neustart)"
  fi
  info "Fertig"
  echo "  Variante:          $MODE"
  echo "  Jetzt neu starten: sudo reboot"
  echo "  Danach pruefen:    sudo bash $0 status"
}

cmd_uninstall() {
  need_root
  info "Entfernen"
  cleanup_old uninstall
  rm -f "$OVL_DIR/$OVL_NAME.dtbo" && ok "Overlay entfernt"
  echo "  Bitte neu starten: sudo reboot"
}

cmd_status() {
  info "Framebuffer"
  local f
  for f in /sys/class/graphics/fb*; do
    [[ -e "$f" ]] || continue
    echo "  $(basename "$f"): name=$(cat "$f/name" 2>/dev/null) size=$(cat "$f/virtual_size" 2>/dev/null) bpp=$(cat "$f/bits_per_pixel" 2>/dev/null)"
  done
  info "config.txt"
  grep -n -E '^(dtoverlay|dtparam=spi|hdmi_ignore)' "$CFG" 2>/dev/null | sed 's/^/  /' || true
  info "Overlay"
  ls -l "$OVL_DIR/$OVL_NAME.dtbo" 2>&1 | sed 's/^/  /'
  info "Dienst"
  if [[ -f "$UNIT" ]]; then
    systemctl --no-pager status rb-tft32.service 2>/dev/null | head -n 12 || true
  else
    echo "  nicht installiert"
  fi
  info "Letzte Logzeilen"
  journalctl -u rb-tft32.service -b --no-pager 2>/dev/null | tail -n 8 | sed 's/^/  /' || true
  info "Kernel-Meldungen"
  dmesg 2>/dev/null | grep -i -E 'fb_|fbtft|ssd1289|joy|flexfb|xpt|ads7846|spi0' | tail -n 12 | sed 's/^/  /' || true
}

case "${1:-}" in
  install)
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --mode) MODE="${2:-}"; shift 2 ;;
        *) die "Unbekannte Option: $1" ;;
      esac
    done
    cmd_install
    ;;
  status)    cmd_status ;;
  uninstall) cmd_uninstall ;;
  -h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
