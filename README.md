# ISyTask

[![CI](https://github.com/DannyBaanks/ISyTask/actions/workflows/ci.yml/badge.svg)](https://github.com/DannyBaanks/ISyTask/actions/workflows/ci.yml)

Un administrador de tareas **al estilo del de Windows** para GNOME/Linux, escrito en
**Zig 0.16** sobre GTK 4 + libadwaita. Un solo binario nativo, sin Python ni
runtimes: lee `/proc`, `/sys` (incluido DRM/hwmon y cgroups de systemd), `.desktop`
y `systemctl` directamente. Funciona 100 % en CPU sin requerir GPU ni NVIDIA.

![Procesos](docs/screenshots/procs.png)

## Pestañas

| | |
|---|---|
| **Procesos**: agrupados como en Windows (*Aplicaciones* / *Procesos en segundo plano* / *Procesos del sistema*), con detección nativa vía cgroups de systemd (`/proc/<pid>/cgroup`) + `.desktop` + X11 opcional (funciona en Wayland nativo y X11), total de la máquina sobre cada columna, mapa de calor e icono real de cada app. | ![Procesos](docs/screenshots/procs.png) |
| **Rendimiento**: CPU (total o por procesador lógico), memoria, discos (SSD/HDD/NVMe), Ethernet, Wi-Fi y GPUs (**AMD**, **Intel** y **NVIDIA** vía `/sys/class/drm` + `hwmon`, con `nvidia-smi` opcional), con gráficas de 60 s. Sin GPU o en máquinas virtuales, funciona centrado en CPU/Memoria/Disco/Red. | ![Rendimiento](docs/screenshots/perf.png) |
| **Aplicaciones de inicio**: activa o desactiva el autoarranque. Desactivar crea una copia en `~/.config/autostart` con `X-GNOME-Autostart-enabled=false`; no se borra ningún archivo. | ![Inicio](docs/screenshots/startup.png) |
| **Usuarios**: procesos, CPU y memoria por usuario. Los UID sin entrada en `/etc/passwd` (contenedores, snaps) se muestran por número. | ![Usuarios](docs/screenshots/users.png) |
| **Detalles**: un proceso por fila: PID, estado, usuario, CPU, memoria privada, subprocesos, prioridad y línea de comandos. | ![Detalles](docs/screenshots/details.png) |
| **Servicios**: unidades de systemd del sistema y del usuario; iniciar, detener y reiniciar (de forma asíncrona, sin congelar la ventana). | ![Servicios](docs/screenshots/services.png) |

**Menú contextual** (clic derecho en Procesos o en Detalles): *Finalizar tarea*,
*Forzar cierre*, *Suspender*, *Reanudar*, *Establecer prioridad*, *Abrir
ubicación del archivo* y *Copiar línea de comandos*. Antes de finalizar
procesos críticos de la sesión (`gnome-shell`, `Xorg`, `systemd`…) pide
confirmación. `Ctrl+F` busca por nombre o PID.

## Descargar e instalar (binarios precompilados)

En la página de [**Releases**](https://github.com/DannyBaanks/ISyTask/releases) tienes paquetes listos sin necesidad de compilar ni instalar Zig:

```sh
# AppImage (portable, cualquier distro x86_64)
chmod +x ISyTask-0.1.0-x86_64.AppImage
./ISyTask-0.1.0-x86_64.AppImage

# Ubuntu 24.04 / Debian (.deb)
sudo apt install ./isytask_0.1.0_amd64.deb

# Binario portable (.tar.gz)
tar -xzf isytask-0.1.0-linux-x86_64.tar.gz
cd isytask-0.1.0-linux-x86_64
./install.sh
```

Para generar e instalar el AppImage con entrada e icono de escritorio desde el repositorio:

```sh
zig build -Doptimize=ReleaseSafe
bash scripts/build_appimage.sh 0.1.0
bash scripts/install_appimage.sh dist/ISyTask-0.1.0-x86_64.AppImage
```

## Compilar desde código fuente

Requisitos: Zig **0.16.0**, GTK ≥ 4.14, libadwaita ≥ 1.5, libX11.

```sh
# Ubuntu 24.04 / Debian
sudo apt install libgtk-4-dev libadwaita-1-dev libx11-dev

zig build -Doptimize=ReleaseSafe
./zig-out/bin/isytask
```

### Detección nativa de aplicaciones y GPUs

- **Wayland y X11 sin depender de protocolos de compositor**: las aplicaciones se detectan nativamente leyendo `/proc/<pid>/cgroup` (`app.slice/app-*`, `snap.*`) y el catálogo `.desktop` del sistema (`g_app_info`), filtrando daemons con `NoDisplay=true`, y complementando con `_NET_CLIENT_LIST` de X11 cuando está disponible.
- **CPU-first y multi-GPU (AMD / Intel / NVIDIA / sin GPU)**: el núcleo de ISyTask corre íntegramente en CPU. Las GPUs AMD (`amdgpu`) e Intel (`i915`/`xe`) se muestrean de forma síncrona y nativa desde `/sys/class/drm` y `hwmon` sin binarios externos; `nvidia-smi` solo se consulta de forma asíncrona si hay una GPU NVIDIA presente.

## Métricas sin GUI (`isytask-metrics`, esquema v1)

`zig build` también instala `zig-out/bin/isytask-metrics`: el mismo `Sampler` de la GUI en modo
headless (sin ventana, sin X11, sin discos/red/GPU, sin cmdline). Toma dos muestras separadas por
`--interval-ms` (100..5000, defecto 1000), imprime UN documento JSON y termina. Solo lectura: no abre
puertos ni sockets y nunca envía señales.

```bash
isytask-metrics --sort cpu --limit 10          # top por CPU
isytask-metrics --sort mem --min-mem 100000000 # filtros: --min-cpu --min-mem --min-io --include-kernel
isytask-metrics --pid 1234 --interval-ms 500   # detalle de un PID
```

Contrato (`schema: "isytask.process-metrics"`, `version: 1`):
- `host`: `boot_id`, `btime`, `ncpu`, `clk_tck`, `mem_total_bytes`. La identidad de un proceso es
  `(boot_id, pid, starttime_ticks)`: un PID reciclado cambia `starttime_ticks`.
- `cpu_pct`: % de **toda la máquina** (todos los núcleos = 100) en `interval_ms`.
- `mem_private_bytes`: residente privado (statm resident − shared, ≈ RssAnon); no es RSS total.
- `io_bps`: bytes/s de E/S de almacenamiento (`read_bytes + write_bytes`).
- Desconocido ≠ cero: `cpu_pct: null` + `cpu_unknown: "cold"` cuando no hay muestra previa válida
  (primera vez o PID reciclado); `io_bps: null` + `io_unknown: "cold" | "not_readable"`.
- Nunca emite entorno, argv, ruta del ejecutable, nombre de usuario ni credenciales (solo `uid`).
- `overhead`: ms de cada muestra, CPU propia y procesos recorridos (≈ 20–25 ms y ≈ 45 ms de CPU con ~560 procesos).

Prueba local real con procesos acotados: `scripts/metrics-smoke.sh` (bucle ocupado de 20 s, dormido,
PID salido; compara contra un delta independiente de `/proc/<pid>/stat` con tolerancia ±3 pp porque
no comparten snapshot).

## Tests

```sh
zig build test                 # parsers de /proc (sin GTK)
python3 scripts/check_sort.py  # e2e: la app real bajo Xvfb (necesita xvfb-run)
```

`check_sort.py` arranca la app con `ISYTASK_SORTTEST=1`. La app hace clic en
las cabeceras de Procesos como lo haría una persona (CPU → Memoria → Memoria
otra vez → PID → Nombre) e imprime las primeras filas tras cada clic. El script
comprueba que cada bloque está ordenado en la dirección que dice el modelo,
que el primer clic en una columna numérica ordena de mayor a menor (como en
Windows) y que **el valor por el que se ordena coincide con el texto que se
pinta**. El CI ejecuta ambos tests en cada push.

## Nota técnica: doubles por varargs desde Zig

Pasar un `f64` a `gtk_tree_store_set(...)` (una función variádica de C) desde
Zig 0.16, detrás de varios argumentos enteros o puntero, hacía que el valor
llegara corrupto (≈1e-300), mientras que los enteros y los `i64` llegaban
bien. El texto pintado era correcto, pero la columna CPU se ordenaba sobre
basura. ISyTask escribe los doubles con un `GValue`
(`ui.treeSetDouble` / `ui.listSetDouble`), y el test e2e falla si alguien
vuelve a pasarlos por varargs: se comprobó reintroduciendo el bug a propósito.

## Estructura

```
src/main.zig      ventana, pestañas, procesos, detalles, usuarios, acciones
src/sys.zig       muestreo de /proc y /sys, ventanas X11 (_NET_WM_PID, WM_CLASS)
src/parse.zig     parsers puros de /proc (con tests)
src/graph.zig     gráficas con cairo
src/services.zig  systemd vía systemctl --output=json (GSubprocess asíncrono)
src/startup.zig   autostart (.desktop)
src/ui.zig        helpers de GTK
src/c.h           única unidad de traducción C (GTK, libadwaita, X11, GIO)
```
