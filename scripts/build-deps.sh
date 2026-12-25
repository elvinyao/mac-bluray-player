#!/usr/bin/env bash
set -euo pipefail

# Builds a custom Apple Silicon libmpv (v0.42.0) with -Ddvdnav=enabled into build/deps.
# Pass --with-bdj to also build libbluray with arm64 JDK 17 + ant so libbluray-j2se-*.jar
# and libbluray-awt-j2se-*.jar are installed for Phase 4 BD-J interactive menus.
#
# Usage:
#   ./scripts/build-deps.sh [--with-bdj]
#   MAC_BLURAY_DEPS_PREFIX="$PWD/build/deps" ./scripts/build-app.sh --release

WITH_BDJ=false
for arg in "$@"; do
  if [[ "$arg" == "--with-bdj" ]]; then
    WITH_BDJ=true
  fi
done

MPV_VERSION="${MPV_VERSION:-0.42.0}"
LIBBLURAY_VERSION="${LIBBLURAY_VERSION:-1.4.0}"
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

mkdir -p "${WORK_DIR}" "${DEPS_PREFIX}/include" "${DEPS_PREFIX}/lib" "${DEPS_PREFIX}/share/java"

if [[ "${WITH_BDJ}" == "true" ]]; then
  echo "==> Building libbluray ${LIBBLURAY_VERSION} with BD-J JARs (requires arm64 JDK 11/17 LTS + ant)..."
  HOMEBREW_NO_AUTO_UPDATE=1 brew install ant freetype fontconfig libxml2
  if [[ -z "${JAVA_HOME:-}" ]]; then
    JAVA_HOME="$(/usr/libexec/java_home -v 17 2>/dev/null || /usr/libexec/java_home -v 11 2>/dev/null || true)"
  fi
  if [[ -z "${JAVA_HOME}" ]]; then
    echo "Error: Could not locate JDK 17 or JDK 11 via /usr/libexec/java_home. Avoid Java 24+ (breaks BD-J)." >&2
    exit 1
  fi
  export JAVA_HOME
  echo "    Using JAVA_HOME=${JAVA_HOME}"

  BD_TARBALL="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}.tar.xz"
  BD_SRC="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}"
  BD_BUILD="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}-build"
  if [[ ! -d "${BD_SRC}" ]]; then
    curl -fsSL "https://download.videolan.org/pub/videolan/libbluray/${LIBBLURAY_VERSION}/libbluray-${LIBBLURAY_VERSION}.tar.xz" -o "${BD_TARBALL}"
    tar -xJf "${BD_TARBALL}" -C "${WORK_DIR}"
  fi
  rm -rf "${BD_BUILD}"
  PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}" \
    meson setup "${BD_BUILD}" "${BD_SRC}" \
      --prefix="${DEPS_PREFIX}" \
      --buildtype=release \
      -Dbdj_jar=enabled
  ninja -C "${BD_BUILD}"
  ninja -C "${BD_BUILD}" install
else
  # Symlink Homebrew libbluray headers & dylib into DEPS_PREFIX.
  ln -sfn "${BREW_PREFIX}/include/libbluray" "${DEPS_PREFIX}/include/libbluray"
  for f in "${BREW_PREFIX}"/lib/libbluray*.dylib; do
    ln -sfn "$f" "${DEPS_PREFIX}/lib/$(basename "$f")"
  done
fi

TARBALL="${WORK_DIR}/mpv-${MPV_VERSION}.tar.gz"
SRC_DIR="${WORK_DIR}/mpv-${MPV_VERSION}"
BUILD_DIR="${WORK_DIR}/mpv-${MPV_VERSION}-build"

if [[ ! -d "${SRC_DIR}" ]]; then
  echo "==> Downloading mpv v${MPV_VERSION}..."
  curl -fsSL "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz" -o "${TARBALL}"
  tar -xzf "${TARBALL}" -C "${WORK_DIR}"
fi

# Include keg-only Homebrew pkg-config directories (e.g., libarchive) and DEPS_PREFIX so meson resolves all deps.
export PKG_CONFIG_PATH="${DEPS_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libarchive/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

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

cat <<EOF

Custom libmpv ${MPV_VERSION} (with libdvdnav enabled) installed to:
  ${DEPS_PREFIX}

Build the app against it with:
  MAC_BLURAY_DEPS_PREFIX="${DEPS_PREFIX}" ./scripts/build-app.sh --release
EOF
