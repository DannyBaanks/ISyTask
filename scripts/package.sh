#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-0.1.0}"
ARCH="${2:-amd64}"
BIN="${3:-zig-out/bin/isytask}"
DIST="dist"

if [[ ! -x "$BIN" ]]; then
    echo "error: binary not found or not executable: $BIN" >&2
    echo "run 'zig build -Doptimize=ReleaseSafe' first" >&2
    exit 1
fi

rm -rf "$DIST"
mkdir -p "$DIST"

# 1. Portable tarball (.tar.gz) with user-level installer
TAR_NAME="isytask-${VERSION}-linux-x86_64"
TAR_STAGE="${DIST}/${TAR_NAME}"
mkdir -p "$TAR_STAGE"
install -m 0755 "$BIN" "${TAR_STAGE}/isytask"
install -m 0644 data/dev.isyco.IsyTask.desktop "${TAR_STAGE}/dev.isyco.IsyTask.desktop"
install -m 0644 data/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg "${TAR_STAGE}/dev.isyco.IsyTask.svg"
install -m 0644 data/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png "${TAR_STAGE}/dev.isyco.IsyTask.png"
install -m 0644 README.md "${TAR_STAGE}/README.md"

cat > "${TAR_STAGE}/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
PREFIX="${HOME}/.local"
install -Dm 0755 "${DIR}/isytask" "${PREFIX}/bin/isytask"
install -Dm 0644 "${DIR}/dev.isyco.IsyTask.desktop" "${PREFIX}/share/applications/dev.isyco.IsyTask.desktop"
install -Dm 0644 "${DIR}/dev.isyco.IsyTask.svg" "${PREFIX}/share/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg"
install -Dm 0644 "${DIR}/dev.isyco.IsyTask.png" "${PREFIX}/share/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png"
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "${PREFIX}/share/icons/hicolor" >/dev/null 2>&1 || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${PREFIX}/share/applications" >/dev/null 2>&1 || true
fi
echo "ISyTask instalado en ${PREFIX}/bin/isytask"
echo "Asegurate de que ${PREFIX}/bin este en tu PATH."
EOF
chmod 0755 "${TAR_STAGE}/install.sh"

tar -C "$DIST" -czf "${DIST}/${TAR_NAME}.tar.gz" "$TAR_NAME"
rm -rf "$TAR_STAGE"

# 2. Debian/Ubuntu package (.deb)
DEB_NAME="isytask_${VERSION}_${ARCH}"
DEB_STAGE="${DIST}/${DEB_NAME}"
mkdir -p \
    "${DEB_STAGE}/DEBIAN" \
    "${DEB_STAGE}/usr/bin" \
    "${DEB_STAGE}/usr/share/applications" \
    "${DEB_STAGE}/usr/share/icons/hicolor/scalable/apps" \
    "${DEB_STAGE}/usr/share/icons/hicolor/256x256/apps" \
    "${DEB_STAGE}/usr/share/doc/isytask"

install -m 0755 "$BIN" "${DEB_STAGE}/usr/bin/isytask"
install -m 0644 data/dev.isyco.IsyTask.desktop "${DEB_STAGE}/usr/share/applications/dev.isyco.IsyTask.desktop"
install -m 0644 data/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg "${DEB_STAGE}/usr/share/icons/hicolor/scalable/apps/dev.isyco.IsyTask.svg"
install -m 0644 data/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png "${DEB_STAGE}/usr/share/icons/hicolor/256x256/apps/dev.isyco.IsyTask.png"
install -m 0644 README.md "${DEB_STAGE}/usr/share/doc/isytask/README.md"

INSTALLED_KB=$(du -sk "${DEB_STAGE}/usr" | awk '{print $1}')
cat > "${DEB_STAGE}/DEBIAN/control" <<EOF
Package: isytask
Version: ${VERSION}
Section: utils
Priority: optional
Architecture: ${ARCH}
Installed-Size: ${INSTALLED_KB}
Depends: libc6, libgtk-4-1 (>= 4.14), libadwaita-1-0 (>= 1.5), libx11-6
Maintainer: DannyBaanks <danny@isyco.dev>
Homepage: https://github.com/DannyBaanks/ISyTask
Description: Windows-style task manager for GNOME/Linux
 Native task manager written in Zig 0.16 with GTK 4 and libadwaita.
 Monitors processes, CPU, memory, disks, network, AMD/Intel/NVIDIA GPUs,
 startup apps, users, and systemd services without Python or runtimes.
EOF

dpkg-deb --root-owner-group --build "$DEB_STAGE" "${DIST}/${DEB_NAME}.deb" >/dev/null
rm -rf "$DEB_STAGE"

# 3. AppImage (.AppImage)
APPIMAGE_NAME="ISyTask-${VERSION}-x86_64.AppImage"
bash scripts/build_appimage.sh "$VERSION" "$BIN" "$DIST"

# 4. SHA-256 checksums
(cd "$DIST" && sha256sum "${TAR_NAME}.tar.gz" "${DEB_NAME}.deb" "${APPIMAGE_NAME}" > SHA256SUMS.txt)

echo "Packaged release ${VERSION}:"
ls -lh "$DIST"
cat "${DIST}/SHA256SUMS.txt"
