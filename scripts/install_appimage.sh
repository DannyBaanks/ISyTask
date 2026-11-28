#!/usr/bin/env bash
set -euo pipefail

APPIMAGE="${1:-}"
if [[ -z "$APPIMAGE" ]]; then
    APPIMAGE="$(ls -t dist/ISyTask-*-x86_64.AppImage 2>/dev/null | head -n 1 || true)"
fi

if [[ -z "$APPIMAGE" || ! -f "$APPIMAGE" ]]; then
    echo "error: AppImage not found. Pass path as first argument or run scripts/build_appimage.sh first." >&2
    exit 1
fi

TARGET_HOME="${TARGET_HOME:-$HOME}"
APPS_DIR="${TARGET_HOME}/Applications"
DESKTOP_DIR="${TARGET_HOME}/.local/share/applications"
ICONS_DIR="${TARGET_HOME}/.local/share/icons/hicolor"
BIN_DIR="${TARGET_HOME}/.local/bin"

mkdir -p \
    "$APPS_DIR" \
    "$DESKTOP_DIR" \
    "${ICONS_DIR}/scalable/apps" \
    "${ICONS_DIR}/256x256/apps" \
    "$BIN_DIR"

DEST_APPIMAGE="${APPS_DIR}/ISyTask-x86_64.AppImage"
install -m 0755 "$APPIMAGE" "$DEST_APPIMAGE"
ln -sf "$DEST_APPIMAGE" "${BIN_DIR}/isytask"

# Install icons from repo (if run from repo) or extract from AppImage
if [[ -f "data/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg" ]]; then
    install -m 0644 data/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg \
        "${ICONS_DIR}/scalable/apps/dev.isyco.IsyTask.svg"
fi
if [[ -f "data/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png" ]]; then
    install -m 0644 data/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png \
        "${ICONS_DIR}/256x256/apps/dev.isyco.IsyTask.png"
fi

cat > "${DESKTOP_DIR}/dev.isyco.IsyTask.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=ISyTask
GenericName=Administrador de tareas
Comment=Administrador de tareas al estilo de Windows para GNOME/Linux
Exec=${DEST_APPIMAGE}
Icon=dev.isyco.IsyTask
Terminal=false
Categories=System;Monitor;
Keywords=task;manager;processes;cpu;memory;gpu;systemd;monitor;administrador;tareas;
StartupWMClass=dev.isyco.IsyTask
StartupNotify=true
EOF
chmod 0644 "${DESKTOP_DIR}/dev.isyco.IsyTask.desktop"

if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$ICONS_DIR" >/dev/null 2>&1 || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
fi

echo "ISyTask AppImage instalado:"
echo "  AppImage: ${DEST_APPIMAGE}"
echo "  Symlink:  ${BIN_DIR}/isytask"
echo "  Desktop:  ${DESKTOP_DIR}/dev.isyco.IsyTask.desktop"
echo "  Icons:    ${ICONS_DIR}/{scalable,256x256}/apps/dev.isyco.IsyTask.{svg,png}"
