#!/usr/bin/env bash
set -euo pipefail

# Builds a custom Apple Silicon libmpv (v0.42.0) with -Ddvdnav=enabled into build/deps.
# Stock Homebrew mpv omits libdvdnav/libdvdread, so use this script when full dvd://
# playback is needed, then build with:
#   MAC_BLURAY_DEPS_PREFIX="$PWD/build/deps" ./scripts/build-app.sh --release

MPV_VERSION="${MPV_VERSION:-0.42.0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEPS_PREFIX="${DEPS_PREFIX:-${REPO_ROOT}/build/deps}"
WORK_DIR="${REPO_ROOT}/build/src-deps"

BREW_PREFIX="$(brew --prefix)"
echo "==> Ensuring build tools & native libraries via Homebrew (${BREW_PREFIX})..."
HOMEBREW_NO_AUTO_UPDATE=1 brew install \
  meson ninja pkg-config \
  ffmpeg libbluray libdvdnav libdvdread libdvdcss \
  libplacebo molten-vk libass luajit uchardet mujs libarchive

mkdir -p "${WORK_DIR}" "${DEPS_PREFIX}"

TARBALL="${WORK_DIR}/mpv-${MPV_VERSION}.tar.gz"
SRC_DIR="${WORK_DIR}/mpv-${MPV_VERSION}"
BUILD_DIR="${WORK_DIR}/mpv-${MPV_VERSION}-build"

if [[ ! -d "${SRC_DIR}" ]]; then
  echo "==> Downloading mpv v${MPV_VERSION}..."
  curl -fsSL "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" -o "${TARBALL}"
  tar -xzf "${TARBALL}" -C "${WORK_DIR}"
fi

# Include keg-only Homebrew pkg-config directories (e.g., libarchive) so meson resolves all deps.
export PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libarchive/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

echo "==> Configuring libmpv ${MPV_VERSION} with -Ddvdnav=enabled -Dlibmpv=true..."
rm -rf "${BUILD_DIR}"
meson setup "${BUILD_DIR}" "${SRC_DIR}" \
  --prefix="${DEPS_PREFIX}" \
  --buildtype=release \
  -Dlibmpv=true \
  -Dcplayer=false \
  -Ddvdnav=enabled \
  -Dlibbluray=enabled \
  -Dvideotoolbox-gl=enabled \
  -Dvideotoolbox-pl=enabled \
  -Dvulkan=enabled

echo "==> Compiling & installing libmpv into ${DEPS_PREFIX}..."
ninja -C "${BUILD_DIR}"
ninja -C "${BUILD_DIR}" install

# Symlink libbluray headers & dylib into DEPS_PREFIX so MAC_BLURAY_DEPS_PREFIX resolves both mpv and libbluray.
ln -sfn "${BREW_PREFIX}/include/libbluray" "${DEPS_PREFIX}/include/libbluray"
for f in "${BREW_PREFIX}"/lib/libbluray*.dylib; do
  ln -sfn "$f" "${DEPS_PREFIX}/lib/$(basename "$f")"
done

cat <<EOF

Custom libmpv ${MPV_VERSION} (with libdvdnav enabled) installed to:
  ${DEPS_PREFIX}

Build the app against it with:
  MAC_BLURAY_DEPS_PREFIX="${DEPS_PREFIX}" ./scripts/build-app.sh --release
EOF
