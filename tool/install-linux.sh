#!/usr/bin/env bash
# Builds a release bundle, installs it under ~/.local, and makes it start at
# login, minimised, so a ring can raise it.
#
#   tool/install-linux.sh              install and enable autostart
#   tool/install-linux.sh --no-auto    install only
#   tool/install-linux.sh --uninstall  remove both

set -euo pipefail

APP_ID="reolink-doorbell"
PREFIX="${HOME}/.local"
INSTALL_DIR="${PREFIX}/opt/${APP_ID}"
BIN_LINK="${PREFIX}/bin/${APP_ID}"
DESKTOP_DIR="${PREFIX}/share/applications"
AUTOSTART_DIR="${HOME}/.config/autostart"
DESKTOP_FILE="${DESKTOP_DIR}/${APP_ID}.desktop"
AUTOSTART_FILE="${AUTOSTART_DIR}/${APP_ID}.desktop"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ "${1:-}" == "--uninstall" ]]; then
  rm -rf "${INSTALL_DIR}" "${BIN_LINK}" "${DESKTOP_FILE}" "${AUTOSTART_FILE}"
  echo "Removed ${APP_ID}."
  exit 0
fi

# This machine hard-freezes when two heavy builds run at once, so go through
# the machine-wide build lock when it is present.
FLUTTER_CMD=(flutter)
if [[ -x "${HOME}/bin/android-build-locked" ]]; then
  FLUTTER_CMD=("${HOME}/bin/android-build-locked" flutter)
fi

echo "Building release bundle..."
cd "${REPO_DIR}"
"${FLUTTER_CMD[@]}" build linux --release

BUNDLE="${REPO_DIR}/build/linux/x64/release/bundle"
[[ -d "${BUNDLE}" ]] || { echo "Build produced no bundle at ${BUNDLE}"; exit 1; }

echo "Installing to ${INSTALL_DIR}"
rm -rf "${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}" "${PREFIX}/bin" "${DESKTOP_DIR}"
cp -a "${BUNDLE}/." "${INSTALL_DIR}/"
ln -sfn "${INSTALL_DIR}/reolink_doorbell" "${BIN_LINK}"

ICON_LINE=""
if [[ -f "${REPO_DIR}/assets/icon.png" ]]; then
  cp "${REPO_DIR}/assets/icon.png" "${INSTALL_DIR}/icon.png"
  ICON_LINE="Icon=${INSTALL_DIR}/icon.png"
fi

write_desktop() {
  local path="$1" extra_exec="$2"
  cat > "${path}" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Reolink doorbell
Comment=Watch the front door over the LAN and pop up when the bell rings
Exec=${INSTALL_DIR}/reolink_doorbell${extra_exec}
Path=${INSTALL_DIR}
Terminal=false
Categories=AudioVideo;Video;Utility;
StartupNotify=false
${ICON_LINE}
DESKTOP
  chmod +x "${path}"
}

write_desktop "${DESKTOP_FILE}" ""

if [[ "${1:-}" != "--no-auto" ]]; then
  mkdir -p "${AUTOSTART_DIR}"
  write_desktop "${AUTOSTART_FILE}" " --start-minimized --debug-api"
  # Some desktops honour these; harmless elsewhere.
  cat >> "${AUTOSTART_FILE}" <<DESKTOP
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=8
DESKTOP
  echo "Autostart enabled: ${AUTOSTART_FILE}"
  echo "It starts minimised and raises itself when the bell rings."
  echo "Debug/control API on http://127.0.0.1:8787 (see doc/debug-api.md)."
fi

command -v update-desktop-database >/dev/null && \
  update-desktop-database "${DESKTOP_DIR}" 2>/dev/null || true

echo
echo "Installed. Launch now with:  ${BIN_LINK}"
if ! echo "${PATH}" | tr ':' '\n' | grep -qx "${PREFIX}/bin"; then
  echo "Note: ${PREFIX}/bin is not on your PATH."
fi
