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
import datetime, glob, io, json, mmap, os, shlex, shutil, socket, struct, subprocess, threading, time, urllib.request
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
TERM_CMD = os.environ.get("TERM_CMD", "journalctl -n 200 --no-pager -o cat")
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
           "&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset"
           "&forecast_days=1&timezone=Europe%2FBerlin")
    data = http_json(url)
    c = data["current"]
    hz, dl = data.get("hourly", {}), data.get("daily", {})
    temps, regen = hz.get("temperature_2m", []), hz.get("precipitation_probability", [])

    def first(key):
        vals = dl.get(key) or [None]
        return vals[0]

    def at(lst, i):
        return lst[i] if i < len(lst) else None

    def hhmm(iso):
        return iso[11:16] if iso else None

    return {"temp": c["temperature_2m"], "gefuehlt": c["apparent_temperature"],
            "feuchte": c["relative_humidity_2m"], "wind": c["wind_speed_10m"],
            "text": WMO.get(c["weather_code"], "Unbekannt"),
            "tag": {"min": first("temperature_2m_min"), "max": first("temperature_2m_max"),
                    "regen": first("precipitation_probability_max"),
                    "sonne": (hhmm(first("sunrise")), hhmm(first("sunset")))},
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


def fetch_term():
    try:
        res = subprocess.run(shlex.split(TERM_CMD), capture_output=True, text=True, timeout=15)
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        raise RuntimeError(f"Befehl nicht ausfuehrbar: {e}")
    if res.returncode:
        raise RuntimeError((res.stderr.strip() or f"Exit-Code {res.returncode}").splitlines()[-1][:80])
    return res.stdout.splitlines()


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


def fetch_k8s():
    nodes = []
    for n in json.loads(kubectl("get", "nodes", "-o", "json"))["items"]:
        ready = next((c["status"] for c in n["status"]["conditions"] if c["type"] == "Ready"), "?")
        nodes.append({"name": n["metadata"]["name"], "ready": ready == "True", "cpu": "", "ram": ""})
    try:
        top = {}
        for line in kubectl("top", "nodes", "--no-headers").splitlines():
            p = line.split()
            if len(p) >= 5:
                top[p[0]] = (p[2], p[4])
        for n in nodes:
            if n["name"] in top:
                n["cpu"], n["ram"] = top[n["name"]]
    except RuntimeError:
        pass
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
    return {"nodes": nodes, "total": len(pods), "ns": ns_top, "problems": problems[:3], "nprob": len(problems)}


SOURCES = {
    "wetter": Src(fetch_wetter, 600),
    "bvg": Src(fetch_bvg, 30),
    "k8s": Src(fetch_k8s, 30),
    "desktop": Src(fetch_desktop, 0.5),
    "terminal": Src(fetch_term, 5),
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


def page_wetter(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 23))
    f_m = font(max(11, H // 17))
    f_xl = font(max(20, H // 4))
    data, err, ts = SOURCES["wetter"].get()
    if data is None:
        d.text((pad, top), fit(d, err or "lade Wetterdaten …", f_s, W - 2 * pad), font=f_s, fill=RED if err else DIM)
        return f"{WETTER_ORT}  ·  Stand --:--"
    t = f"{data['temp']:.0f} °C"
    d.text((pad, top), t, font=f_xl, fill=color_temp(data["temp"]))
    x = pad + d.textlength(t, font=f_xl) + pad
    maxw = W - x - pad
    y = top + pad // 2
    d.text((x, y), fit(d, data["text"], f_m, maxw), font=f_m, fill=WHITE)
    y += lh(f_m)
    for line in (f"gefühlt {data['gefuehlt']:.0f} °C", f"Wind {data['wind']:.0f} km/h",
                 f"Feuchte {data['feuchte']:.0f} %"):
        d.text((x, y), line, font=f_s, fill=DIM)
        y += lh(f_s)
    ysep = max(y, top + lh(f_xl)) + pad // 2
    d.line([pad, ysep, W - pad, ysep], fill=GRID)
    tag = data.get("tag", {})
    y = ysep + pad // 2
    if tag.get("min") is not None:
        regen = tag.get("regen")
        summ = f"Heute {tag['min']:.0f} – {tag['max']:.0f} °C"
        if regen is not None:
            summ += f"  ·  Regen bis {regen:.0f} %"
        d.text((pad, y), fit(d, summ, f_m, W - 2 * pad), font=f_m, fill=WHITE)
        y += lh(f_m)
        sonne = tag.get("sonne") or (None, None)
        if sonne[0] and sonne[1]:
            d.text((pad, y), f"Sonne {sonne[0]} bis {sonne[1]}", font=f_s, fill=DIM)
        y += lh(f_s) + 2
    stunden = data.get("stunden", [])
    if stunden:
        colw = (W - 2 * pad) // len(stunden)
        for i, s in enumerate(stunden):
            cx = pad + i * colw
            ctext(d, cx, colw, y, f"{s['h']:02d}", f_s, DIM)
            t = "–" if s["temp"] is None else f"{s['temp']:.0f}°"
            ctext(d, cx, colw, y + lh(f_s), t, f_m, WHITE)
            p = "–" if s["regen"] is None else f"{s['regen']:.0f}%"
            ctext(d, cx, colw, y + lh(f_s) + lh(f_m), p, f_s, ACCENT if (s["regen"] or 0) >= 40 else DIM)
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
    y = top
    for n in data["nodes"]:
        if y + lh(f_m) > bot:
            break
        d.ellipse([pad, y + 5, pad + 7, y + 12], fill=GREEN if n["ready"] else RED)
        val = f"CPU {n['cpu'] or '-'}  RAM {n['ram'] or '-'}"
        vw = d.textlength(val, font=f_s)
        d.text((pad + 14, y), fit(d, n["name"], f_m, W - 2 * pad - 14 - vw - 6), font=f_m, fill=WHITE)
        d.text((W - pad - vw, y + 2), val, font=f_s, fill=DIM)
        y += lh(f_m)
    pr = RED if data["nprob"] else GREEN
    d.text((pad, y), f"Pods gesamt {data['total']}   Probleme {data['nprob']}", font=f_s, fill=pr)
    y += lh(f_s) + 2
    colw = (W - 2 * pad) // 2
    for i, (ns, cnt) in enumerate(data["ns"]):
        x = pad + (i % 2) * colw
        d.text((x, y + (i // 2) * lh(f_s)), fit(d, f"{ns} {cnt}", f_s, colw - 6), font=f_s, fill=DIM)
    y += ((len(data["ns"]) + 1) // 2) * lh(f_s) + 2
    for p in data["problems"]:
        if y + lh(f_s) > bot:
            break
        txt = f"{p['name']}  {p['why']}  R{p['restarts']}"
        d.text((pad, y), fit(d, txt, f_s, W - 2 * pad), font=f_s, fill=YELLOW)
        y += lh(f_s)
    stand = datetime.datetime.fromtimestamp(ts).strftime("%H:%M") if ts else "--:--"
    return f"Cluster  ·  Stand {stand}"


def page_terminal(d, W, H, top, bot):
    pad = max(4, W // 60)
    f_s = font(max(9, H // 24), mono=True)
    f_m = font(max(11, H // 17))
    step = lh(f_s)
    data, err, ts = SOURCES["terminal"].get()
    d.text((pad, top), fit(d, f"$ {TERM_CMD}", f_s, W - 2 * pad), font=f_s, fill=GREEN)
    if data is None:
        d.text((pad, top + step), fit(d, err or "lade Ausgabe …", f_s, W - 2 * pad), font=f_s,
               fill=RED if err else DIM)
        return "Terminal"
    rows = max(0, (bot - top) // step - 1)
    y = top + step
    for ln in data[-rows:] if rows else []:
        d.text((pad, y), fit(d, ln, f_s, W - 2 * pad), font=f_s, fill=WHITE)
        y += step
    stand = datetime.datetime.fromtimestamp(ts).strftime("%H:%M:%S") if ts else "--:--:--"
    return f"{len(data)} Zeilen  ·  Stand {stand}"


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
