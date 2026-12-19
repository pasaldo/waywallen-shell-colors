#!/usr/bin/env bash
# Genera la paleta Material You de Quickshell a partir del wallpaper activo
# en Waywallen para un monitor (por defecto DP-1).
#
# No modifica background.wallpaperPath/thumbnailPath de Quickshell, no lanza
# mpvpaper y no toca archivos gestionados por end-4: reutiliza los scripts y
# plantillas de color existentes (matugen + generate_colors_material.py +
# applycolor.sh + wrappers KDE/VSCode).
set -euo pipefail

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
WATCHER_PY="$SCRIPT_DIR/waywallen-shell-colors.py"

XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
XDG_CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"

QS_CONFIG_NAME="ii"
COLORS_DIR="$XDG_CONFIG_HOME/quickshell/$QS_CONFIG_NAME/scripts/colors"
SHELL_CONFIG_FILE="$XDG_CONFIG_HOME/illogical-impulse/config.json"
STATE_DIR="$XDG_STATE_HOME/quickshell"
GENERATED_DIR="$STATE_DIR/user/generated"
MATUGEN_TEMPLATES="$XDG_CONFIG_HOME/matugen/templates"
TERMINAL_SCHEME="$COLORS_DIR/terminal/scheme-base.json"
VENV="${ILLOGICAL_IMPULSE_VIRTUAL_ENV:-$STATE_DIR/.venv}"
WAYWALLEN_DB="${WAYWALLEN_DB:-$HOME/.var/app/org.waywallen.waywallen/data/waywallen/waywallen-v2.db}"
OWN_STATE_DIR="$XDG_STATE_HOME/waywallen-shell-colors"
CACHE_DIR="$XDG_CACHE_HOME/waywallen-shell-colors"
MONITOR="${WAYWALLEN_SHELL_MONITOR:-DP-1}"
DEBOUNCE="${WAYWALLEN_SHELL_DEBOUNCE:-1.5}"

# El wrapper de KDE y otros procesos hijos lo releen al arrancar.
export ILLOGICAL_IMPULSE_VIRTUAL_ENV="$VENV"
export XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME

log() {
    printf '[waywallen-shell-colors] %s\n' "$*" >&2
}

usage() {
    cat <<'EOF'
Uso:
  waywallen-shell-colors.sh watch          Vigila Waywallen y actualiza la paleta al cambiar DP-1.
  waywallen-shell-colors.sh apply <id>     Aplica la paleta del item <id> de Waywallen.
  waywallen-shell-colors.sh apply-current  Consulta el item activo en DP-1 y aplica su paleta.
EOF
}

# Traduce una ruta de item de Waywallen (relativa a la librería) a una ruta
# legible en el host. Waywallen ve /run/flatpak/doc/<doc>; en el host el
# document portal está en /run/user/<uid>/doc/<doc>.
resolve_waywallen_path() {
    local item_path="$1" library_path="${2:-}" joined candidate uid
    [[ -n "$item_path" ]] || return 1

    uid="$(id -u)"
    if [[ "$item_path" == /* ]]; then
        joined="$item_path"
    elif [[ -n "$library_path" ]]; then
        joined="${library_path%/}/$item_path"
    else
        joined="$item_path"
    fi

    candidate="${joined/\/run\/flatpak\/doc\//\/run\/user\/$uid\/doc\/}"
    if [[ -e "$candidate" ]]; then
        printf '%s\n' "$candidate"
        return 0
    fi

    if [[ -e "$joined" ]]; then
        printf '%s\n' "$joined"
        return 0
    fi

    # Fallback por si la librería no trae la ruta del portal.
    if [[ "$item_path" != /* ]]; then
        candidate="/run/user/$uid/doc/$item_path"
        if [[ -e "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
        candidate="/run/media/$USER/$item_path"
        if [[ -e "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    return 1
}

require_apply_deps() {
    local missing=()
    command -v sqlite3 >/dev/null 2>&1 || missing+=(sqlite3)
    command -v jq >/dev/null 2>&1 || missing+=(jq)
    command -v matugen >/dev/null 2>&1 || missing+=(matugen)
    if [[ ! -x "$VENV/bin/python" ]]; then
        missing+=("venv:$VENV")
    fi
    if [[ ! -f "$SHELL_CONFIG_FILE" ]]; then
        missing+=("$SHELL_CONFIG_FILE")
    fi
    if [[ ! -f "$WAYWALLEN_DB" ]]; then
        missing+=("$WAYWALLEN_DB")
    fi
    if (( ${#missing[@]} > 0 )); then
        log "faltan dependencias/archivos: ${missing[*]}"
        return 1
    fi
}

apply_palette() {
    local wallpaper_id="${1:-}"
    if [[ ! "$wallpaper_id" =~ ^[0-9]+$ ]]; then
        log "id de wallpaper inválido: '$wallpaper_id'"
        return 2
    fi
    require_apply_deps || return 1

    mkdir -p "$GENERATED_DIR" "$GENERATED_DIR/wallpaper" "$GENERATED_DIR/terminal" \
        "$OWN_STATE_DIR" "$CACHE_DIR"
    touch "$OWN_STATE_DIR/apply.log"

    # Serializa generaciones (watcher + ejecuciones manuales).
    exec 9>"$OWN_STATE_DIR/apply.lock"
    if ! flock -w 60 9; then
        log "no se pudo obtener el lock de generación en 60s"
        return 1
    fi

    local row item_type item_path preview_path library_path
    row="$(sqlite3 -readonly -separator $'\t' "$WAYWALLEN_DB" \
        "SELECT i.type, i.path, COALESCE(i.preview_path, ''), COALESCE(l.path, '') \
         FROM item i LEFT JOIN library l ON l.id = i.library_id \
         WHERE i.id = $wallpaper_id LIMIT 1;")" || {
        log "no se pudo consultar la base de Waywallen para id=$wallpaper_id"
        return 1
    }
    if [[ -z "$row" ]]; then
        log "item de Waywallen no encontrado: id=$wallpaper_id"
        return 1
    fi
    IFS=$'\t' read -r item_type item_path preview_path library_path <<<"$row"

    local item_real="" preview_real=""
    item_real="$(resolve_waywallen_path "$item_path" "$library_path" || true)"
    preview_real="$(resolve_waywallen_path "$preview_path" "$library_path" || true)"

    local candidate=""
    if [[ "$item_type" == "image" && -f "$item_real" ]]; then
        candidate="$item_real"
    elif [[ "$item_type" == "video" && -f "$item_real" ]] && command -v ffmpeg >/dev/null 2>&1; then
        # Para videos animados, un frame real del video suele representar
        # mejor los colores que el GIF de preview (cuadrado y pequeño).
        local frame="$CACHE_DIR/video-$wallpaper_id.jpg" seek="4" duration=""
        if command -v ffprobe >/dev/null 2>&1; then
            duration="$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$item_real" 2>/dev/null || true)"
            if [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                seek="$(awk -v d="$duration" 'BEGIN { t = d * 0.25; if (t > 10) t = 10; if (t < 0.5) t = 0.5; printf "%.2f", t }')"
            fi
        fi
        ffmpeg -v error -ss "$seek" -i "$item_real" -frames:v 1 -q:v 2 -y "$frame" 2>/dev/null \
            || ffmpeg -v error -i "$item_real" -frames:v 1 -q:v 2 -y "$frame" 2>/dev/null \
            || true
        [[ -s "$frame" ]] && candidate="$frame"
    fi
    if [[ -z "$candidate" && -f "$preview_real" ]]; then
        # Scene/web (y videos sin frame extraíble): el preview del taller es
        # la única imagen representativa disponible.
        candidate="$preview_real"
    fi
    if [[ -z "$candidate" && -f "$item_real" && "$item_type" == "image" ]]; then
        candidate="$item_real"
    fi

    if [[ -z "$candidate" || ! -f "$candidate" ]]; then
        log "sin imagen utilizable para id=$wallpaper_id (tipo=$item_type, path=$item_path, preview=$preview_path)"
        return 1
    fi

    # Normaliza a un JPEG RGB estático (GIF -> frame intermedio; sin alpha ni
    # paletas indexadas) para que matugen y generate_colors_material.py usen
    # exactamente la misma fuente.
    local source_image="$CACHE_DIR/current.jpg"
    if ! "$VENV/bin/python" - "$candidate" "$source_image" <<'PY'
import sys
from PIL import Image, ImageOps

src, dst = sys.argv[1], sys.argv[2]
with Image.open(src) as image:
    if getattr(image, "is_animated", False) and getattr(image, "n_frames", 1) > 1:
        image.seek(image.n_frames // 2)
    image = ImageOps.exif_transpose(image).convert("RGB")
    image.thumbnail((512, 512), Image.Resampling.LANCZOS)
    image.save(dst, "JPEG", quality=92)
PY
    then
        log "no se pudo preparar la imagen fuente desde $candidate"
        return 1
    fi

    local enable_shell accent type_flag mode_flag current_mode
    enable_shell="$(jq -r '.appearance.wallpaperTheming.enableAppsAndShell // true' "$SHELL_CONFIG_FILE")"
    if [[ "$enable_shell" != "true" ]]; then
        log "enableAppsAndShell=false en config.json; no se regenera la paleta"
        return 0
    fi

    accent="$(jq -r '.appearance.palette.accentColor // ""' "$SHELL_CONFIG_FILE" | tr -d '\r\n')"
    type_flag="$(jq -r '.appearance.palette.type // "auto"' "$SHELL_CONFIG_FILE" | tr -d '\r\n')"

    # Determina el modo igual que switchwall.sh cuando no recibe --mode.
    current_mode="$(gsettings get org.gnome.desktop.interface color-scheme 2>/dev/null | tr -d "'" || true)"
    if [[ "$current_mode" == "prefer-dark" ]]; then
        mode_flag="dark"
    else
        mode_flag="light"
    fi

    local allowed_types=(scheme-content scheme-expressive scheme-fidelity scheme-fruit-salad scheme-monochrome scheme-neutral scheme-rainbow scheme-tonal-spot auto)
    local valid=0 t
    for t in "${allowed_types[@]}"; do
        if [[ "$type_flag" == "$t" ]]; then
            valid=1
            break
        fi
    done
    if (( valid == 0 )); then
        log "tipo de paleta inválido '$type_flag'; usando auto"
        type_flag="auto"
    fi

    if [[ "$type_flag" == "auto" ]]; then
        local detected
        detected="$("$VENV/bin/python" "$COLORS_DIR/scheme_for_image.py" "$source_image" 2>/dev/null | tr -d '\r\n' || true)"
        valid=0
        for t in "${allowed_types[@]}"; do
            if [[ "$detected" == "$t" && "$detected" != "auto" ]]; then
                valid=1
                break
            fi
        done
        if (( valid == 1 )); then
            type_flag="$detected"
        else
            type_flag="scheme-tonal-spot"
        fi
    fi

    local -a matugen_args=(--mode "$mode_flag" --type "$type_flag" --source-color-index 0)
    local -a gen_args=(--termscheme "$TERMINAL_SCHEME" --blend_bg_fg --cache "$GENERATED_DIR/color.txt")
    local normalized_accent=""
    if [[ "$accent" =~ ^#?[A-Fa-f0-9]{6}$ ]]; then
        # switchwall.sh respeta appearance.palette.accentColor como override.
        normalized_accent="#${accent#\#}"
        matugen_args+=(color hex "$normalized_accent")
        gen_args+=(--color "$normalized_accent")
    else
        matugen_args+=(image "$source_image")
        gen_args+=(--path "$source_image")
    fi

    local gen_mode="$mode_flag"
    if [[ "$(jq -r '.appearance.wallpaperTheming.terminalGenerationProps.forceDarkMode // false' "$SHELL_CONFIG_FILE")" == "true" ]]; then
        gen_mode="dark"
    fi
    gen_args+=(--mode "$gen_mode" --scheme "$type_flag")

    local harmony harmonize_threshold term_fg_boost
    harmony="$(jq -r '.appearance.wallpaperTheming.terminalGenerationProps.harmony // empty' "$SHELL_CONFIG_FILE")"
    harmonize_threshold="$(jq -r '.appearance.wallpaperTheming.terminalGenerationProps.harmonizeThreshold // empty' "$SHELL_CONFIG_FILE")"
    term_fg_boost="$(jq -r '.appearance.wallpaperTheming.terminalGenerationProps.termFgBoost // empty' "$SHELL_CONFIG_FILE")"
    [[ -n "$harmony" ]] && gen_args+=(--harmony "$harmony")
    [[ -n "$harmonize_threshold" ]] && gen_args+=(--harmonize_threshold "$harmonize_threshold")
    [[ -n "$term_fg_boost" ]] && gen_args+=(--term_fg_boost "$term_fg_boost")

    log "aplicando item=$wallpaper_id tipo=$item_type modo=$mode_flag esquema=$type_flag fuente=$candidate"

    # matugen escribe colors.json (lo observa MaterialThemeLoader.qml), además
    # de colors.lua, hyprlock, fuzzel, GTK, KDE y color.txt.
    if ! matugen "${matugen_args[@]}" >>"$OWN_STATE_DIR/apply.log" 2>&1; then
        log "matugen falló; revisa $OWN_STATE_DIR/apply.log"
        return 1
    fi

    local tmp_scss="$GENERATED_DIR/material_colors.scss.tmp.$$"
    if ! "$VENV/bin/python" "$COLORS_DIR/generate_colors_material.py" "${gen_args[@]}" \
        >"$tmp_scss" 2>>"$OWN_STATE_DIR/apply.log"; then
        rm -f "$tmp_scss"
        log "generate_colors_material.py falló; revisa $OWN_STATE_DIR/apply.log"
        return 1
    fi
    mv -f "$tmp_scss" "$GENERATED_DIR/material_colors.scss"

    # Cierra el fd del lock en hijos en segundo plano para no retenerlo.
    "$COLORS_DIR/applycolor.sh" >/dev/null 2>>"$OWN_STATE_DIR/apply.log" 9>&- || \
        log "applycolor.sh devolvió error (revisa $OWN_STATE_DIR/apply.log)"

    local enable_qt kde_scheme_variant
    enable_qt="$(jq -r '.appearance.wallpaperTheming.enableQtApps // true' "$SHELL_CONFIG_FILE")"
    kde_scheme_variant="scheme-tonal-spot"
    case "$type_flag" in
        scheme-content|scheme-expressive|scheme-fidelity|scheme-fruit-salad|scheme-monochrome|scheme-neutral|scheme-rainbow|scheme-tonal-spot)
            kde_scheme_variant="$type_flag"
            ;;
    esac
    if [[ "$enable_qt" == "true" && -x "$MATUGEN_TEMPLATES/kde/kde-material-you-colors-wrapper.sh" ]]; then
        "$MATUGEN_TEMPLATES/kde/kde-material-you-colors-wrapper.sh" \
            --scheme-variant "$kde_scheme_variant" >>"$OWN_STATE_DIR/apply.log" 2>&1 9>&- &
    fi
    if [[ -x "$COLORS_DIR/code/material-code-set-color.sh" ]]; then
        "$COLORS_DIR/code/material-code-set-color.sh" >>"$OWN_STATE_DIR/apply.log" 2>&1 9>&- &
    fi

    printf '%s\n' "$wallpaper_id" >"$OWN_STATE_DIR/last-applied-id"
    date --iso-8601=seconds >"$OWN_STATE_DIR/last-applied-at"
    log "paleta actualizada para item=$wallpaper_id"
}

watch_waywallen() {
    exec python3 "$WATCHER_PY" \
        --monitor "$MONITOR" \
        --debounce "$DEBOUNCE" \
        --apply-script "$SCRIPT_PATH" \
        --log-dir "$OWN_STATE_DIR"
}

print_current_id() {
    python3 "$WATCHER_PY" \
        --monitor "$MONITOR" \
        --apply-script "$SCRIPT_PATH" \
        --log-dir "$OWN_STATE_DIR" \
        --print-current
}

main() {
    local cmd="${1:-watch}"
    case "$cmd" in
        watch)
            shift || true
            watch_waywallen "$@"
            ;;
        apply)
            if [[ $# -ne 2 ]]; then
                usage >&2
                exit 2
            fi
            apply_palette "$2"
            ;;
        apply-current)
            local current_id
            current_id="$(print_current_id)" || exit $?
            apply_palette "$current_id"
            ;;
        -h|--help|help)
            usage
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
}

main "$@"
