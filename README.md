# waywallen-shell-colors

Sincroniza automáticamente la paleta Material You de **Quickshell** (shell
[end-4 / `ii`](https://github.com/end-4/dots-hyprland) sobre Hyprland) con el
wallpaper animado que **Waywallen** está mostrando en un monitor concreto
(`DP-1` por defecto).

El proyecto instala un pequeño watcher en `~/.config/hypr/custom/scripts/` que
escucha el WebSocket local del daemon de Waywallen. Cuando cambia el wallpaper
activo en el monitor configurado, regenera la paleta con la misma lógica de
color de `switchwall.sh` (`matugen` + `generate_colors_material.py` +
`applycolor.sh`) y Quickshell la recarga automáticamente.

> No modifica archivos gestionados por end-4, no cambia
> `background.wallpaperPath` / `background.thumbnailPath`, no lanza `mpvpaper`
> ni toca el wallpaper de Hyprland.

## Instalación con `curl`

Requisitos: end-4 / `ii` ya instalado y funcionando, Waywallen Flatpak
(`org.waywallen.waywallen`) y las dependencias indicadas más abajo.

El valor predeterminado del monitor es `DP-1`; el instalador no identifica
automáticamente cuál considera principal cada usuario. Si el monitor donde
Waywallen muestra el wallpaper tiene otro nombre, consulta la sección
[Elegir el monitor](#elegir-el-monitor) para ajustar el arranque.

```bash
curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash
```

El instalador se puede ejecutar directamente desde la tubería de `curl`: si no
encuentra los archivos del proyecto a su alrededor, descarga el tarball del
repositorio en un directorio temporal, lo extrae y ejecuta su propio
`install.sh`.

### Simulación previa

```bash
curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash -s -- --dry-run
```

### Opciones del instalador

```text
--dry-run       Muestra qué se haría sin modificar nada
--no-start      Instala archivos y configuración, pero no inicia el watcher
--uninstall     Desinstala el watcher, los scripts y el arranque de execs.lua
--purge         Con --uninstall: borra también logs, estado y caché
-V, --version   Muestra la versión
-h, --help      Muestra la ayuda
```

Si publicas este proyecto en otro repositorio (o en un fork), puedes indicar el
slug antes de ejecutar el instalador:

```bash
curl -fsSL https://raw.githubusercontent.com/TU_USUARIO/TU_REPO/main/install.sh \
  | WAYWALLEN_SHELL_COLORS_REPO=TU_USUARIO/TU_REPO bash
```

También se puede sustituir la URL completa del tarball con
`WAYWALLEN_SHELL_COLORS_ARCHIVE_URL`.

### Instalación local desde un clon

```bash
git clone https://github.com/pasaldo/waywallen-shell-colors.git
cd waywallen-shell-colors
./install.sh
```

El instalador es idempotente: ejecutarlo de nuevo actualiza los scripts
instalados, conserva backups de lo reemplazado y reinicia el watcher.

## Uso

Al terminar la instalación el watcher queda corriendo en segundo plano y
también se iniciará solo en el próximo arranque de Hyprland.

```bash
# Reaplicar la paleta del wallpaper que Waywallen muestra ahora en DP-1
~/.config/hypr/custom/scripts/waywallen-shell-colors.sh apply-current

# Aplicar la paleta de un item concreto de la biblioteca de Waywallen
~/.config/hypr/custom/scripts/waywallen-shell-colors.sh apply 61

# Arrancar el watcher manualmente (equivale al arranque de Hyprland)
~/.config/hypr/custom/scripts/waywallen-shell-colors.sh watch
```

Variables de entorno útiles:

| Variable | Valor por defecto | Descripción |
|---|---|---|
| `WAYWALLEN_SHELL_MONITOR` | `DP-1` | Monitor de Waywallen que se vigila |
| `WAYWALLEN_SHELL_DEBOUNCE` | `1.5` | Segundos de espera para agrupar cambios seguidos |
| `WAYWALLEN_DB` | `~/.var/app/org.waywallen.waywallen/data/waywallen/waywallen-v2.db` | Base SQLite de Waywallen |
| `ILLOGICAL_IMPULSE_VIRTUAL_ENV` | `~/.local/state/quickshell/.venv` | Venv de end-4 con Pillow y materialyoucolor |

### Elegir el monitor

El watcher **no detecta automáticamente el monitor principal**. Por defecto
busca el monitor llamado `DP-1` y solo sigue el wallpaper de Waywallen que se
presenta en ese monitor. Para elegir otro, averigua su nombre con:

```bash
hyprctl monitors
```

También puedes consultar los monitores que Waywallen reconoce:

```bash
flatpak run --command=waywallen-switch org.waywallen.waywallen --json display list
```

Usa el valor de `name` del monitor deseado. Para una prueba puntual o para
aplicar la paleta actual en otro monitor:

```bash
WAYWALLEN_SHELL_MONITOR=HDMI-A-1 \
  ~/.config/hypr/custom/scripts/waywallen-shell-colors.sh apply-current
```

Para que el watcher use ese monitor de forma permanente, edita
`~/.config/hypr/custom/execs.lua` y cambia la línea que añadió el instalador:

```lua
hl.exec_cmd("WAYWALLEN_SHELL_MONITOR=HDMI-A-1 $HOME/.config/hypr/custom/scripts/waywallen-shell-colors.sh watch")
```

Después reinicia Hyprland o inicia de nuevo el watcher. Sustituye
`HDMI-A-1` por el nombre real de tu monitor. Esta selección se hace por nombre,
no por su índice ni por una detección automática de “pantalla principal”.

## Cómo funciona

1. `waywallen-shell-colors.py` consulta el puerto `WsPort` del daemon de
   Waywallen por D-Bus y se conecta a su WebSocket local.
2. Escucha los eventos `DisplaySnapshot`, `DisplayChanged` y
   `WallpaperPresentationSnapshot` para resolver el `display_id` real del
   monitor por nombre y obtener el `wallpaper_id` que está presentando.
3. Con un debounce de 1,5 s ejecuta `waywallen-shell-colors.sh apply <id>`.
4. El script consulta la base SQLite de Waywallen, resuelve las rutas del
   portal Flatpak (`/run/flatpak/doc/...` → `/run/user/<uid>/doc/...`) y elige
   una imagen representativa:
   - **video**: extrae un fotograma real con `ffmpeg` (si falla, usa el preview)
   - **scene / web**: usa `preview_path`
   - **image**: usa el archivo original
5. Normaliza la imagen a JPEG RGB estático y genera la paleta respetando
   `appearance.palette.type` (`auto` incluido), `accentColor`, modo claro/oscuro,
   `enableAppsAndShell`, `enableQtApps`, `enableTerminal` y
   `terminalGenerationProps`.
6. Escribe `colors.json`, `material_colors.scss`, `color.txt`, las plantillas
   de `matugen` y ejecuta `applycolor.sh` y los wrappers de KDE/VSCode. El
   `MaterialThemeLoader.qml` de Quickshell observa `colors.json` y recarga la
   paleta sin reiniciar `qs`.

El watcher reintenta conectarse si Waywallen aún no está disponible o si el
daemon se reinicia, y usa un lock para evitar instancias duplicadas.

## Logs y estado

```text
~/.local/state/waywallen-shell-colors/watcher.log     # watcher y reconexiones
~/.local/state/waywallen-shell-colors/apply.log       # matugen, generación y wrappers
~/.local/state/waywallen-shell-colors/last-applied-id
~/.local/state/waywallen-shell-colors/last-applied-at
~/.local/state/waywallen-shell-colors/backups/        # backups de scripts/execs.lua
~/.cache/waywallen-shell-colors/                      # imagen normalizada y frames de video
```

Es normal ver en `apply.log` un traceback de `kde-material-you-colors` por
`org.kde.KWin` inexistente cuando se usa Hyprland en lugar de KDE; es el mismo
comportamiento que produce `switchwall.sh` y no afecta a la paleta de
Quickshell.

## Desinstalación

Con `curl`:

```bash
curl -fsSL https://raw.githubusercontent.com/pasaldo/waywallen-shell-colors/main/install.sh | bash -s -- --uninstall
```

Desde un clon local:

```bash
./uninstall.sh          # o ./install.sh --uninstall
./uninstall.sh --purge  # borra también logs, estado, backups y caché
```

Para volver a la paleta del wallpaper estático configurado en Quickshell:

```bash
~/.config/quickshell/ii/scripts/colors/switchwall.sh --noswitch
```

La desinstalación elimina únicamente los scripts instalados y el bloque del
watcher en `~/.config/hypr/custom/execs.lua`; deja un backup previo en
`~/.local/state/waywallen-shell-colors/backups/`.

## Requisitos

- Linux con Hyprland y end-4 / `ii` operativo.
- Waywallen Flatpak `org.waywallen.waywallen` (probado con v0.7.1).
- `bash`, `python3`, `sqlite3`, `jq`, `matugen`, `flock`, `busctl`.
- `Pillow` y `materialyoucolor` en el venv de end-4.
- `ffmpeg` / `ffprobe` recomendados para extraer fotogramas de videos.
- `gsettings` opcional para detectar el modo claro/oscuro del sistema.

## Estructura del repositorio

```text
waywallen-shell-colors/
├── .gitignore
├── LICENSE
├── README.md
├── install.sh
├── uninstall.sh
└── scripts/
    ├── waywallen-shell-colors.py
    └── waywallen-shell-colors.sh
```

## Notas y limitaciones

- Si se ejecuta `switchwall.sh` manualmente o se cambia el modo claro/oscuro
  desde el shell, la paleta puede regenerarse a partir de
  `background.wallpaperPath` hasta el siguiente cambio de wallpaper en
  Waywallen o hasta ejecutar `apply-current`.
- La paleta se calcula para el wallpaper del monitor configurado (`DP-1` por
  defecto). El monitor principal no se detecta automáticamente; se puede
  seleccionar otro con `WAYWALLEN_SHELL_MONITOR` como se explica arriba. No se
  combinan los wallpapers de varios monitores.
- Si Waywallen usa una ubicación distinta para su base de datos, define
  `WAYWALLEN_DB`.
- El proyecto no reinstala ni modifica end-4, Waywallen, Quickshell ni
  Hyprland; solo añade scripts en `~/.config/hypr/custom/` y una línea de
  arranque en `~/.config/hypr/custom/execs.lua`.

## Licencia

[MIT](LICENSE)
