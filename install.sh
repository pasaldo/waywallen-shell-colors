#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Instalador de waywallen-shell-colors
#
# Instala un watcher de Waywallen que regenera la paleta Material You de
# Quickshell (end-4 / ii) a partir del wallpaper activo en el monitor elegido
# (DP-1 por defecto), sin tocar el wallpaper de Hyprland ni lanzar mpvpaper.
#
# Es idempotente y se puede ejecutar desde una copia local o directamente con:
#   curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash
# ---------------------------------------------------------------------------
set -euo pipefail

VERSION="1.0.0"
SELF_SOURCE="${BASH_SOURCE[0]:-}"
ROOT_DIR=""
if [ -n "$SELF_SOURCE" ] && [ -f "$SELF_SOURCE" ]; then
  SCRIPT_PATH="$(readlink -f "$SELF_SOURCE")"
  ROOT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
fi

# Solo se usan si install.sh se ejecuta suelto (p. ej. con curl | bash):
# se descarga el proyecto a un directorio temporal y se relanza su install.sh.
REPO_SLUG="${WAYWALLEN_SHELL_COLORS_REPO:-pasaldo/waywallen-shell-colors}"
ARCHIVE_URL="${WAYWALLEN_SHELL_COLORS_ARCHIVE_URL:-https://github.com/${REPO_SLUG}/archive/HEAD.tar.gz}"
BOOTSTRAP_TMP_DIR=""

DRY_RUN=0
MODE="install"
PURGE=0
NO_START=0

say()  { printf '%s\n' "$*"; }
warn() { printf 'AVISO: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

cleanup_bootstrap() {
  if [ -n "${BOOTSTRAP_TMP_DIR:-}" ] && [ -d "$BOOTSTRAP_TMP_DIR" ]; then
    rm -rf "$BOOTSTRAP_TMP_DIR"
  fi
}

repo_is_ready() {
  [ -n "$ROOT_DIR" ] \
    && [ -f "$ROOT_DIR/install.sh" ] \
    && [ -f "$ROOT_DIR/scripts/waywallen-shell-colors.sh" ] \
    && [ -f "$ROOT_DIR/scripts/waywallen-shell-colors.py" ]
}

download_file() {
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 "$url" -o "$out"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$out" "$url"
  else
    return 127
  fi
}

bootstrap_remote() {
  command -v tar >/dev/null 2>&1 || die "Falta 'tar' para descargar y extraer el proyecto."
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    die "Para instalar con curl/wget hacen falta 'curl' o 'wget' y 'tar'."
  fi

  BOOTSTRAP_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/waywallen-shell-colors.XXXXXX")"
  trap cleanup_bootstrap EXIT
  trap 'exit 130' INT TERM
  local archive="$BOOTSTRAP_TMP_DIR/repo.tar.gz"
  local extracted="$BOOTSTRAP_TMP_DIR/src"

  say "Descargando waywallen-shell-colors desde: $ARCHIVE_URL"
  if ! download_file "$ARCHIVE_URL" "$archive"; then
    die "No se pudo descargar el proyecto desde $ARCHIVE_URL. Revisa tu conexión o define WAYWALLEN_SHELL_COLORS_REPO=usuario/repo (o WAYWALLEN_SHELL_COLORS_ARCHIVE_URL)."
  fi

  mkdir -p "$extracted"
  if ! tar -xzf "$archive" --strip-components=1 -C "$extracted"; then
    die "No se pudo extraer el archivo descargado."
  fi
  [ -f "$extracted/install.sh" ] \
    || die "El archivo descargado no contiene install.sh; ¿es el repositorio correcto?"

  say "Ejecutando el instalador descargado..."
  local rc=0
  bash "$extracted/install.sh" "$@" || rc=$?
  cleanup_bootstrap
  trap - EXIT INT TERM
  return "$rc"
}

usage() {
  cat <<'EOF'
Instalador de waywallen-shell-colors para end-4 (Quickshell "ii") + Hyprland.

Uso: ./install.sh [opciones]

Opciones:
      --dry-run       Muestra qué se haría sin modificar nada
      --no-start      Instala archivos y configuración, pero no inicia el watcher
      --uninstall     Desinstala el watcher, los scripts y la línea de execs.lua
      --purge         Con --uninstall: borra también logs, estado y caché
  -V, --version       Muestra la versión
  -h, --help          Muestra esta ayuda

Requisitos:
  - end-4/dots-hyprland instalado y funcionando en ~/.config/quickshell/ii
  - Waywallen (Flatpak org.waywallen.waywallen) y su base de datos local
  - bash, python3, sqlite3, jq, matugen, flock, busctl
  - ffmpeg/ffprobe recomendados para extraer frames de videos
  - El venv de end-4 (~/.local/state/quickshell/.venv) con Pillow y
    materialyoucolor, usado por generate_colors_material.py

Instalación rápida con curl (sin clonar el repositorio):
  curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash

Simulación previa:
  curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash -s -- --dry-run

Si el script se ejecuta suelto (curl | bash), descarga el resto del proyecto a
un directorio temporal y ejecuta su install.sh con los mismos argumentos.
Para un fork u otro nombre de repo:
  WAYWALLEN_SHELL_COLORS_REPO=usuario/repo bash install.sh
o bien:
  WAYWALLEN_SHELL_COLORS_ARCHIVE_URL=<url-del-tarball> bash install.sh

Tras instalar, el watcher queda iniciado en segundo plano (salvo --no-start).
También se iniciará automáticamente en el próximo arranque de Hyprland.
EOF
}

# ── Argumentos ──────────────────────────────────────────────────────────────
ORIGINAL_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)    DRY_RUN=1 ;;
    --uninstall)  MODE="uninstall" ;;
    --purge)      PURGE=1 ;;
    --no-start)   NO_START=1 ;;
    -V|--version) say "waywallen-shell-colors $VERSION"; exit 0 ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "Opción desconocida: $1 (usa --help para ver la ayuda)." ;;
  esac
  shift
done

if [ "$PURGE" = 1 ] && [ "$MODE" != "uninstall" ]; then
  die "--purge solo se puede usar junto con --uninstall."
fi

# ── Modo suelto (curl | bash): descargar el repo y relanzar ─────────────────
if ! repo_is_ready; then
  rc=0
  bootstrap_remote "${ORIGINAL_ARGS[@]}" || rc=$?
  exit "$rc"
fi

# ── Rutas ───────────────────────────────────────────────────────────────────
XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

HYPR_CUSTOM_DIR="$XDG_CONFIG_HOME/hypr/custom"
EXECS_LUA="$HYPR_CUSTOM_DIR/execs.lua"
DEST_DIR="$HYPR_CUSTOM_DIR/scripts"
LOCK_FILE="$XDG_RUNTIME_DIR/waywallen-shell-colors-watch.lock"
STATE_DIR="$XDG_STATE_HOME/waywallen-shell-colors"
CACHE_DIR="$XDG_CACHE_HOME/waywallen-shell-colors"
BACKUP_DIR="$STATE_DIR/backups/$(date +%Y%m%d-%H%M%S)"
VENV="${ILLOGICAL_IMPULSE_VIRTUAL_ENV:-$XDG_STATE_HOME/quickshell/.venv}"
WAYWALLEN_DB="${WAYWALLEN_DB:-$HOME/.var/app/org.waywallen.waywallen/data/waywallen/waywallen-v2.db}"

SCRIPT_FILES=("waywallen-shell-colors.sh" "waywallen-shell-colors.py")

# ── Comprobaciones ──────────────────────────────────────────────────────────
check_dependencies() {
  local missing=() cmd
  for cmd in bash python3 sqlite3 jq matugen flock busctl; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done

  [ -f "$XDG_CONFIG_HOME/quickshell/ii/scripts/colors/generate_colors_material.py" ] \
    || missing+=("end-4 en $XDG_CONFIG_HOME/quickshell/ii")
  [ -f "$XDG_CONFIG_HOME/illogical-impulse/config.json" ] \
    || missing+=("config.json de end-4")
  [ -x "$VENV/bin/python" ] \
    || missing+=("venv de end-4 en $VENV")
  if [ -x "$VENV/bin/python" ]; then
    if ! "$VENV/bin/python" -c 'import PIL, materialyoucolor' >/dev/null 2>&1; then
      missing+=("Pillow/materialyoucolor en el venv de end-4")
    fi
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    die "Faltan requisitos: ${missing[*]}. Instala end-4/dots-hyprland y sus dependencias antes de continuar."
  fi

  [ -f "$XDG_CONFIG_HOME/matugen/config.toml" ] \
    || warn "No se encontró $XDG_CONFIG_HOME/matugen/config.toml; matugen podría no generar colors.json."
  [ -f "$WAYWALLEN_DB" ] \
    || warn "Todavía no existe la base de datos de Waywallen ($WAYWALLEN_DB); el watcher reintentará cuando aparezca."
  if ! command -v ffmpeg >/dev/null 2>&1; then
    warn "ffmpeg no está instalado: los videos usarán su preview en lugar de un frame real."
  fi
}

install_scripts() {
  local name src dest
  for name in "${SCRIPT_FILES[@]}"; do
    src="$ROOT_DIR/scripts/$name"
    dest="$DEST_DIR/$name"
    [ -f "$src" ] || die "Falta el archivo del proyecto: $src"

    if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
      say "[ok] $dest ya está actualizado"
      if [ "$DRY_RUN" != 1 ] && [ ! -x "$dest" ]; then
        chmod +x "$dest"
      fi
      continue
    fi

    if [ "$DRY_RUN" = 1 ]; then
      if [ -f "$dest" ]; then
        say "[dry-run] actualizaría $dest"
      else
        say "[dry-run] crearía $dest"
      fi
      continue
    fi

    mkdir -p "$DEST_DIR" "$BACKUP_DIR"
    if [ -f "$dest" ]; then
      cp -a "$dest" "$BACKUP_DIR/$name"
      say "[backup] $dest -> $BACKUP_DIR/$name"
    fi
    cp "$src" "$dest"
    chmod +x "$dest"
    say "[ok] instalado $dest"
  done
}

ensure_execs_lua() {
  if [ -f "$EXECS_LUA" ] && grep -q 'waywallen-shell-colors\.sh' "$EXECS_LUA"; then
    say "[ok] $EXECS_LUA ya lanza el watcher"
    return 0
  fi

  if [ "$DRY_RUN" = 1 ]; then
    if [ -f "$EXECS_LUA" ]; then
      say "[dry-run] añadiría el arranque del watcher a $EXECS_LUA"
    else
      say "[dry-run] crearía $EXECS_LUA con el arranque del watcher"
    fi
    return 0
  fi

  mkdir -p "$HYPR_CUSTOM_DIR" "$BACKUP_DIR"
  if [ -f "$EXECS_LUA" ]; then
    cp -a "$EXECS_LUA" "$BACKUP_DIR/execs.lua"
    say "[backup] $EXECS_LUA -> $BACKUP_DIR/execs.lua"
  fi

  python3 - "$EXECS_LUA" <<'PY'
import os
import re
import sys

path = sys.argv[1]
if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
else:
    text = ""

if "waywallen-shell-colors.sh" in text:
    sys.exit(0)

lines = text.splitlines()
insert = [
    "    -- waywallen-shell-colors:begin",
    '    hl.exec_cmd("$HOME/.config/hypr/custom/scripts/waywallen-shell-colors.sh watch")',
    "    -- waywallen-shell-colors:end",
]

start = None
for i, line in enumerate(lines):
    if re.match(r'^\s*hl\.on\(\s*["\']hyprland\.start["\']\s*,\s*function', line):
        start = i
        break

inserted = False
if start is not None:
    for j in range(start + 1, len(lines)):
        if lines[j].strip() == "end)":
            lines[j:j] = insert
            inserted = True
            break

if not inserted:
    if lines and lines[-1].strip() != "":
        lines.append("")
    lines.extend([
        "-- waywallen-shell-colors:begin",
        'hl.on("hyprland.start", function ()',
        '    hl.exec_cmd("$HOME/.config/hypr/custom/scripts/waywallen-shell-colors.sh watch")',
        "end)",
        "-- waywallen-shell-colors:end",
    ])

new_text = "\n".join(lines) + "\n"
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write(new_text)
os.replace(tmp, path)
PY
  say "[ok] arranque del watcher añadido a $EXECS_LUA"
}

remove_execs_lua() {
  [ -f "$EXECS_LUA" ] || { say "[ok] $EXECS_LUA no existe"; return 0; }
  if ! grep -q 'waywallen-shell-colors' "$EXECS_LUA"; then
    say "[ok] $EXECS_LUA no contenía el arranque del watcher"
    return 0
  fi

  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] quitaría el arranque del watcher de $EXECS_LUA"
    return 0
  fi

  mkdir -p "$BACKUP_DIR"
  cp -a "$EXECS_LUA" "$BACKUP_DIR/execs.lua.pre-uninstall"

  python3 - "$EXECS_LUA" <<'PY'
import os
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

out = []
skipping = False
skip_next_blank = False
for i, line in enumerate(lines):
    if "-- waywallen-shell-colors:begin" in line:
        skipping = True
        continue
    if skipping:
        if "-- waywallen-shell-colors:end" in line:
            skipping = False
        continue
    if "waywallen-shell-colors.sh" in line:
        if out and "Paleta de Quickshell derivada" in out[-1]:
            out.pop()
            # La inserción manual añadía una línea en blanco extra alrededor
            # del bloque; quitar una sola para no alterar el resto del archivo.
            if (
                i + 1 < len(lines)
                and lines[i + 1].strip() == ""
                and out
                and out[-1].strip() == ""
            ):
                skip_next_blank = True
        continue
    if skip_next_blank:
        skip_next_blank = False
        if line.strip() == "":
            continue
    out.append(line)

new_text = "".join(out)
if new_text and not new_text.endswith("\n"):
    new_text += "\n"
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    fh.write(new_text)
os.replace(tmp, path)
PY
  say "[ok] arranque del watcher eliminado de $EXECS_LUA"
}

find_watcher_pids() {
  python3 - "$DEST_DIR/waywallen-shell-colors.py" "$LOCK_FILE" <<'PY'
import os
import sys

target = os.path.realpath(sys.argv[1])
lock_file = sys.argv[2]
pids = set()

def inspect(pid):
    try:
        raw = open(f"/proc/{pid}/cmdline", "rb").read()
    except OSError:
        return
    args = [part.decode("utf-8", "replace") for part in raw.split(b"\0") if part]
    if not args:
        return
    if "python" not in os.path.basename(args[0]).lower():
        return
    for arg in args[1:]:
        if arg.startswith("-"):
            continue
        if os.path.realpath(arg) == target:
            pids.add(pid)
            return

lock_pid = None
try:
    with open(lock_file, "r", encoding="utf-8") as fh:
        value = fh.read().strip()
    if value.isdigit():
        lock_pid = int(value)
except OSError:
    pass
if lock_pid is not None and lock_pid != os.getpid():
    inspect(lock_pid)

for entry in os.listdir("/proc"):
    if not entry.isdigit():
        continue
    pid = int(entry)
    if pid != os.getpid() and pid != lock_pid:
        inspect(pid)

print(" ".join(str(pid) for pid in sorted(pids)))
PY
}

stop_watcher() {
  local pids i
  pids="$(find_watcher_pids)"
  if [ -n "$pids" ]; then
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
  fi
  for i in $(seq 1 100); do
    pids="$(find_watcher_pids)"
    [ -z "$pids" ] && return 0
    sleep 0.2
  done
  warn "El watcher anterior sigue terminando; ciérralo o espera a que acabe y vuelve a ejecutar el instalador."
  return 1
}

restart_watcher() {
  if [ "$NO_START" = 1 ]; then
    say "[ok] watcher no iniciado (--no-start); se iniciará en el próximo arranque de Hyprland"
    return 0
  fi

  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] reiniciaría el watcher en segundo plano"
    return 0
  fi

  stop_watcher
  nohup "$DEST_DIR/waywallen-shell-colors.sh" watch >/dev/null 2>&1 </dev/null &
  say "[ok] watcher iniciado en segundo plano (logs en $STATE_DIR/watcher.log)"
}

do_install() {
  say "Instalando waywallen-shell-colors $VERSION..."
  check_dependencies
  install_scripts
  ensure_execs_lua
  restart_watcher
  if [ "$DRY_RUN" = 1 ]; then
    say "Simulación completada: no se modificó nada."
  else
    say "Instalación completada. La paleta se actualizará al detectar el wallpaper activo de Waywallen."
    say "Para reaplicar manualmente: $DEST_DIR/waywallen-shell-colors.sh apply-current"
  fi
}

do_uninstall() {
  say "Desinstalando waywallen-shell-colors..."
  if [ "$DRY_RUN" = 1 ]; then
    say "[dry-run] detendría el watcher y eliminaría $DEST_DIR/waywallen-shell-colors.{sh,py}"
    remove_execs_lua
    if [ "$PURGE" = 1 ]; then
      say "[dry-run] borraría $STATE_DIR y $CACHE_DIR"
    fi
    say "Simulación de desinstalación completada: no se modificó nada."
    return 0
  fi

  stop_watcher

  local name dest
  for name in "${SCRIPT_FILES[@]}"; do
    dest="$DEST_DIR/$name"
    if [ -f "$dest" ]; then
      rm -f "$dest"
      say "[ok] eliminado $dest"
    fi
  done

  remove_execs_lua

  if [ "$PURGE" = 1 ]; then
    rm -rf "$STATE_DIR" "$CACHE_DIR"
    say "[ok] estado y caché eliminados"
  fi

  say "Desinstalación completada."
  say "Si quieres volver a la paleta de tu wallpaper estático:"
  say "  $XDG_CONFIG_HOME/quickshell/ii/scripts/colors/switchwall.sh --noswitch"
}

case "$MODE" in
  install)   do_install ;;
  uninstall) do_uninstall ;;
  *)         die "Modo interno inválido: $MODE" ;;
esac
