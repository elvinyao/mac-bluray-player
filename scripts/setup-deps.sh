#!/usr/bin/env bash
set -euo pipefail

CI_MODE=false
if [[ "${1:-}" == "--ci" ]]; then
  CI_MODE=true
fi

if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is not installed. Install Apple Silicon Homebrew first: https://brew.sh" >&2
  exit 1
fi

BREW_PREFIX="$(brew --prefix)"
ARCH="$(uname -m)"

echo "==> Detected arch: ${ARCH}, Homebrew prefix: ${BREW_PREFIX}"
if [[ "${ARCH}" != "arm64" ]]; then
  echo "Warning: This project targets Apple Silicon (arm64). Current arch is ${ARCH}." >&2
fi

CORE_PACKAGES=(
  pkg-config
  mpv
  libbluray
  libaacs
  libdvdcss
)

EXTRA_PACKAGES=(
  mkvtoolnix
  ffmpeg
)

echo "==> Installing core packages: ${CORE_PACKAGES[*]}"
HOMEBREW_NO_AUTO_UPDATE=1 brew install "${CORE_PACKAGES[@]}"

if [[ "${CI_MODE}" == "false" ]]; then
  echo "==> Installing optional ripping/transcoding packages: ${EXTRA_PACKAGES[*]}"
  HOMEBREW_NO_AUTO_UPDATE=1 brew install "${EXTRA_PACKAGES[@]}"
fi

export PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
echo "==> Verifying pkg-config resolution:"
echo "    mpv:       $(pkg-config --modversion mpv)"
echo "    libbluray: $(pkg-config --modversion libbluray)"

cat <<EOF

Setup complete!
- CLI build:  ./scripts/build-app.sh --debug
- Swift test: PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig" swift test
- Note: Stock Homebrew mpv does not compile libdvdnav or BD-J .jar files;
  use ./scripts/build-deps.sh (with optional --with-bdj) to build custom libmpv/libbluray into build/deps.
EOF
