# ISyTask

[![CI](https://github.com/DannyBaanks/ISyTask/actions/workflows/ci.yml/badge.svg)](https://github.com/DannyBaanks/ISyTask/actions/workflows/ci.yml)

Un administrador de tareas **al estilo del de Windows** para GNOME/Linux, escrito en
**Zig 0.16** sobre GTK 4 + libadwaita. Un solo binario nativo, sin Python ni
runtimes: lee `/proc`, `/sys`, X11 y `systemctl` directamente.

![Procesos](docs/screenshots/procs.png)

## Pestañas

| | |
|---|---|
| **Procesos**: agrupados como en Windows (*Aplicaciones* / *Procesos en segundo plano* / *Procesos del sistema*), con el total de la máquina sobre cada columna, mapa de calor y el icono real de cada app. | ![Procesos](docs/screenshots/procs.png) |
| **Rendimiento**: CPU (total o por procesador lógico), memoria, discos (SSD/HDD/NVMe), Ethernet, Wi-Fi y GPU NVIDIA, con gráficas de 60 s. | ![Rendimiento](docs/screenshots/perf.png) |
| **Aplicaciones de inicio**: activa o desactiva el autoarranque. Desactivar crea una copia en `~/.config/autostart` con `X-GNOME-Autostart-enabled=false`; no se borra ningún archivo. | ![Inicio](docs/screenshots/startup.png) |
| **Usuarios**: procesos, CPU y memoria por usuario. Los UID sin entrada en `/etc/passwd` (contenedores, snaps) se muestran por número. | ![Usuarios](docs/screenshots/users.png) |
| **Detalles**: un proceso por fila: PID, estado, usuario, CPU, memoria privada, subprocesos, prioridad y línea de comandos. | ![Detalles](docs/screenshots/details.png) |
| **Servicios**: unidades de systemd del sistema y del usuario; iniciar, detener y reiniciar (de forma asíncrona, sin congelar la ventana). | ![Servicios](docs/screenshots/services.png) |

**Menú contextual** (clic derecho en Procesos o en Detalles): *Finalizar tarea*,
*Forzar cierre*, *Suspender*, *Reanudar*, *Establecer prioridad*, *Abrir
ubicación del archivo* y *Copiar línea de comandos*. Antes de finalizar
procesos críticos de la sesión (`gnome-shell`, `Xorg`, `systemd`…) pide
confirmación. `Ctrl+F` busca por nombre o PID.

## Compilar y ejecutar

Requisitos: Zig **0.16.0**, GTK ≥ 4.14, libadwaita ≥ 1.5, libX11.

```sh
# Ubuntu 24.04 / Debian
sudo apt install libgtk-4-dev libadwaita-1-dev libx11-dev

zig build -Doptimize=ReleaseSafe
./zig-out/bin/isytask
```

La GPU aparece solo si `nvidia-smi` responde. En Wayland, las ventanas se
detectan a través de XWayland: las apps Wayland nativas aparecen en
*Procesos en segundo plano*.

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
