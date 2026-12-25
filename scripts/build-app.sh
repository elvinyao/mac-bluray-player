#!/usr/bin/env bash
set -euo pipefail

CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
  CONFIG="debug"
elif [[ "${1:-}" == "--release" ]]; then
  CONFIG="release"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
export PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

echo "==> Building MacBluRayPlayer (${CONFIG}) with PKG_CONFIG_PATH=${PKG_CONFIG_PATH}"
swift build -c "${CONFIG}" --product MacBluRayPlayer

BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/MacBluRayPlayer"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: Built executable not found at ${BIN_PATH}" >&2
  exit 1
fi

APP_DIR="${REPO_ROOT}/build/MacBluRayPlayer.app"
rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/MacBluRayPlayer"
cp "${REPO_ROOT}/Sources/MacBluRayPlayerApp/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"

echo "==> Inspecting linked dynamic libraries (otool -L):"
otool -L "${APP_DIR}/Contents/MacOS/MacBluRayPlayer"

echo "==> Inspecting LC_RPATH entries:"
otool -l "${APP_DIR}/Contents/MacOS/MacBluRayPlayer" | awk '/cmd LC_RPATH/{f=2} f{print; f--}' || true

echo "==> Performing bottom-up ad-hoc codesign:"
codesign --force --sign - "${APP_DIR}/Contents/MacOS/MacBluRayPlayer"
codesign --force --sign - "${APP_DIR}"

echo "==> Verifying bundle signature:"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

echo "==> Built successfully: ${APP_DIR}"
