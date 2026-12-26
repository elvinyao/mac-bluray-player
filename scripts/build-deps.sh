#!/usr/bin/env bash
set -euo pipefail

# Builds a custom Apple Silicon libmpv (v0.42.0) with -Ddvdnav=enabled (and Vulkan/MoltenVK
# support prepared for future vo=gpu-next work; current app playback uses vo=libmpv OpenGL
# CAOpenGLLayer and does not apply a CAMetalLayer wid patch) into build/deps.
# Pass --with-bdj to also build libbluray with arm64 JDK 11-23 (11/17 LTS recommended) + ant
# so libbluray-j2se-*.jar and libbluray-awt-j2se-*.jar are installed for BD-J interactive menus.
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

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

MPV_VERSION="${MPV_VERSION:-0.42.0}"
LIBBLURAY_VERSION="${LIBBLURAY_VERSION:-1.4.0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEPS_PREFIX="${DEPS_PREFIX:-${REPO_ROOT}/build/deps}"
WORK_DIR="${REPO_ROOT}/build/src-deps"

BREW_PREFIX="$(brew --prefix)"
echo "==> Ensuring build tools & native libraries via Homebrew (${BREW_PREFIX})..."
echo "    MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET}"
HOMEBREW_NO_AUTO_UPDATE=1 brew install \
  meson ninja pkg-config \
  ffmpeg libbluray libdvdnav libdvdread libdvdcss \
  libplacebo molten-vk libass luajit uchardet mujs libarchive

mkdir -p "${WORK_DIR}" "${DEPS_PREFIX}/include" "${DEPS_PREFIX}/lib" "${DEPS_PREFIX}/share/java"

if [[ "${WITH_BDJ}" == "true" ]]; then
  echo "==> Building libbluray ${LIBBLURAY_VERSION} with BD-J JARs (requires arm64 JDK 11-23 + ant)..."
  HOMEBREW_NO_AUTO_UPDATE=1 brew install ant freetype fontconfig libxml2
  if [[ -z "${JAVA_HOME:-}" ]]; then
    JAVA_HOME="$(
      /usr/libexec/java_home -a arm64 -v 17 2>/dev/null \
      || /usr/libexec/java_home -a arm64 -v 11 2>/dev/null \
      || /usr/libexec/java_home -v 17 2>/dev/null \
      || /usr/libexec/java_home -v 11 2>/dev/null \
      || true
    )"
  fi
  if [[ -z "${JAVA_HOME}" || ! -x "${JAVA_HOME}/bin/java" ]]; then
    echo "Error: Could not locate a valid arm64 JDK (11-23) via JAVA_HOME or /usr/libexec/java_home. Avoid Java 24+ (breaks BD-J)." >&2
    exit 1
  fi

  JAVA_BIN="${JAVA_HOME}/bin/java"
  JAVA_ARCHS="$(lipo -archs "${JAVA_BIN}" 2>/dev/null || file "${JAVA_BIN}" 2>/dev/null || true)"
  if [[ "${JAVA_ARCHS}" != *"arm64"* ]]; then
    echo "Error: JAVA_HOME=${JAVA_HOME} is not an arm64 JDK (detected: ${JAVA_ARCHS:-unknown}). BD-J requires native arm64 libjvm.dylib." >&2
    exit 1
  fi

  JAVA_VER_LINE="$("${JAVA_BIN}" -version 2>&1 | head -n 1)"
  JAVA_MAJOR="$(printf '%s\n' "${JAVA_VER_LINE}" | sed -nE 's/.*"([0-9]+)(\.[0-9]+)?.*/\1/p')"
  if [[ ! "${JAVA_MAJOR}" =~ ^[0-9]+$ ]] || (( JAVA_MAJOR < 11 || JAVA_MAJOR > 23 )); then
    echo "Error: Unsupported JDK major version '${JAVA_MAJOR:-unknown}' from ${JAVA_BIN} (${JAVA_VER_LINE}). BD-J requires JDK 11-23 (recommend 11/17 LTS; Java 24+ removes SecurityManager)." >&2
    exit 1
  fi

  export JAVA_HOME
  echo "    Using verified arm64 JDK ${JAVA_MAJOR}: JAVA_HOME=${JAVA_HOME}"

  BD_TARBALL="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}.tar.xz"
  BD_SRC="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}"
  BD_BUILD="${WORK_DIR}/libbluray-${LIBBLURAY_VERSION}-build"
  if [[ ! -d "${BD_SRC}" ]]; then
    curl -fsSL "https://download.videolan.org/pub/videolan/libbluray/${LIBBLURAY_VERSION}/libbluray-${LIBBLURAY_VERSION}.tar.xz" -o "${BD_TARBALL}"
    tar -xJf "${BD_TARBALL}" -C "${WORK_DIR}"
  fi

  # Remove any stale Homebrew symlinks so ninja install never clobbers Homebrew targets.
  rm -rf "${DEPS_PREFIX}/include/libbluray"
  rm -f "${DEPS_PREFIX}"/lib/libbluray*.dylib "${DEPS_PREFIX}/lib/pkgconfig/libbluray.pc"

  rm -rf "${BD_BUILD}"
  PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libxml2/lib/pkgconfig:${PKG_CONFIG_PATH:-}" \
    meson setup "${BD_BUILD}" "${BD_SRC}" \
      --prefix="${DEPS_PREFIX}" \
      --buildtype=release \
      -Dbdj_jar=enabled
  ninja -C "${BD_BUILD}"
  ninja -C "${BD_BUILD}" install
else
  # Clean prior custom-built libbluray artifacts before symlinking Homebrew libbluray headers & dylibs.
  rm -rf "${DEPS_PREFIX}/include/libbluray"
  rm -f "${DEPS_PREFIX}"/lib/libbluray*.dylib "${DEPS_PREFIX}/lib/pkgconfig/libbluray.pc"
  rm -f "${DEPS_PREFIX}"/share/java/libbluray-*.jar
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

# Include keg-only Homebrew pkg-config directories (libarchive, libxml2) and DEPS_PREFIX so meson resolves all deps.
export PKG_CONFIG_PATH="${DEPS_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libarchive/lib/pkgconfig:${BREW_PREFIX}/opt/libxml2/lib/pkgconfig:${PKG_CONFIG_PATH:-}"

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
