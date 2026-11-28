#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-0.1.0}"
BIN="${2:-zig-out/bin/isytask}"
DIST="${3:-dist}"
ARCH_NAME="${ARCH:-x86_64}"

if [[ ! -x "$BIN" ]]; then
    echo "error: binary not found or not executable: $BIN" >&2
    echo "run 'zig build -Doptimize=ReleaseSafe' first" >&2
    exit 1
fi

ICON_SVG="data/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg"
ICON_PNG="data/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png"
DESKTOP_FILE="data/dev.isyco.IsyTask.desktop"

for f in "$ICON_SVG" "$ICON_PNG" "$DESKTOP_FILE"; do
    if [[ ! -f "$f" ]]; then
        echo "error: required asset not found: $f" >&2
        exit 1
    fi
done

mkdir -p "$DIST"
APPDIR="${DIST}/ISyTask.AppDir"
OUT_APPIMAGE="${DIST}/ISyTask-${VERSION}-${ARCH_NAME}.AppImage"
rm -rf "$APPDIR" "$OUT_APPIMAGE"

mkdir -p \
    "${APPDIR}/usr/bin" \
    "${APPDIR}/usr/share/applications" \
    "${APPDIR}/usr/share/icons/hicolor/scalable/apps" \
    "${APPDIR}/usr/share/icons/hicolor/256x256/apps"

install -m 0755 "$BIN" "${APPDIR}/usr/bin/isytask"
install -m 0644 "$DESKTOP_FILE" "${APPDIR}/usr/share/applications/dev.isyco.IsyTask.desktop"
install -m 0644 "$ICON_SVG" "${APPDIR}/usr/share/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg"
install -m 0644 "$ICON_PNG" "${APPDIR}/usr/share/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png"

# Top-level AppDir symlinks required by AppImage spec
ln -s usr/share/applications/dev.isyco.IsyTask.desktop "${APPDIR}/dev.isyco.IsyTask.desktop"
ln -s usr/share/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png "${APPDIR}/dev.isyco.IsyTask.png"
ln -s dev.isyco.IsyTask.png "${APPDIR}/.DirIcon"

cat > "${APPDIR}/AppRun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
APPDIR="$(cd "$(dirname "$0")" && pwd)"
export XDG_DATA_DIRS="${APPDIR}/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "${APPDIR}/usr/bin/isytask" "$@"
EOF
chmod 0755 "${APPDIR}/AppRun"

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "${APPDIR}/dev.isyco.IsyTask.desktop"
fi

# Build AppImage: prefer appimagetool if functional, else assemble type-2 runtime + squashfs
BUILT=0
if [[ -n "${APPIMAGETOOL:-}" ]] || command -v appimagetool >/dev/null 2>&1; then
    TOOL="${APPIMAGETOOL:-$(command -v appimagetool)}"
    if ARCH="$ARCH_NAME" APPIMAGE_EXTRACT_AND_RUN=1 "$TOOL" --no-appstream "$APPDIR" "$OUT_APPIMAGE" >/dev/null 2>&1; then
        BUILT=1
    elif ARCH="$ARCH_NAME" "$TOOL" --no-appstream "$APPDIR" "$OUT_APPIMAGE" >/dev/null 2>&1; then
        BUILT=1
    fi
fi

if [[ "$BUILT" -eq 0 ]]; then
    RUNTIME="${APPIMAGE_RUNTIME:-}"
    if [[ -z "$RUNTIME" ]]; then
        for cand in \
            "${HOME}/.local/bin/appimage-runtime-${ARCH_NAME}" \
            "/home/${USER}/.local/bin/appimage-runtime-${ARCH_NAME}" \
            "/usr/local/share/appimage/runtime-${ARCH_NAME}"; do
            if [[ -f "$cand" ]]; then
                RUNTIME="$cand"
                break
            fi
        done
    fi

    if [[ -z "$RUNTIME" || ! -f "$RUNTIME" ]]; then
        echo "error: neither a working appimagetool nor an AppImage runtime (${ARCH_NAME}) was found." >&2
        echo "hint: install appimagetool or set APPIMAGE_RUNTIME=/path/to/runtime-${ARCH_NAME}" >&2
        rm -rf "$APPDIR"
        exit 1
    fi

    if ! command -v mksquashfs >/dev/null 2>&1; then
        echo "error: mksquashfs not found (install squashfs-tools)" >&2
        rm -rf "$APPDIR"
        exit 1
    fi

    SQUASH="${DIST}/.isytask-${VERSION}.squashfs"
    rm -f "$SQUASH"
    mksquashfs "$APPDIR" "$SQUASH" -root-owned -noappend -comp gzip -no-progress >/dev/null
    cat "$RUNTIME" "$SQUASH" > "$OUT_APPIMAGE"
    rm -f "$SQUASH"
fi

chmod 0755 "$OUT_APPIMAGE"
rm -rf "$APPDIR"

echo "Built AppImage: ${OUT_APPIMAGE} ($(du -h "$OUT_APPIMAGE" | awk '{print $1}'))"
