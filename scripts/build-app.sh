#!/usr/bin/env bash
set -euo pipefail

CONFIG="release"
BUNDLE_DYLIBS="true"

for arg in "$@"; do
  case "$arg" in
    --debug)
      CONFIG="debug"
      ;;
    --release)
      CONFIG="release"
      ;;
    --no-bundle-dylibs)
      BUNDLE_DYLIBS="false"
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      echo "Usage: $0 [--debug|--release] [--no-bundle-dylibs]" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
DEPS_PREFIX="${MAC_BLURAY_DEPS_PREFIX:-}"

if [[ -n "${DEPS_PREFIX}" ]]; then
  export PKG_CONFIG_PATH="${DEPS_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
else
  export PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
fi

echo "==> Building MacBluRayPlayer (${CONFIG}) with MAC_BLURAY_DEPS_PREFIX=${DEPS_PREFIX:-<none>} PKG_CONFIG_PATH=${PKG_CONFIG_PATH}"
swift build -c "${CONFIG}" --product MacBluRayPlayer

BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/MacBluRayPlayer"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: Built executable not found at ${BIN_PATH}" >&2
  exit 1
fi

APP_DIR="${REPO_ROOT}/build/MacBluRayPlayer.app"
FRAMEWORKS_DIR="${APP_DIR}/Contents/Frameworks"
RESOURCES_DIR="${APP_DIR}/Contents/Resources"
EXECUTABLE_DST="${APP_DIR}/Contents/MacOS/MacBluRayPlayer"

rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${FRAMEWORKS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${EXECUTABLE_DST}"
chmod u+w "${EXECUTABLE_DST}"
cp "${REPO_ROOT}/Sources/MacBluRayPlayerApp/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"

# Bundle BD-J JARs if present in custom DEPS_PREFIX or Homebrew.
for java_dir in "${DEPS_PREFIX:+${DEPS_PREFIX}/share/java}" "${BREW_PREFIX}/share/java"; do
  if [[ -n "${java_dir}" && -d "${java_dir}" ]]; then
    if compgen -G "${java_dir}/libbluray-*.jar" > /dev/null; then
      mkdir -p "${RESOURCES_DIR}/java"
      cp -f "${java_dir}"/libbluray-*.jar "${RESOURCES_DIR}/java/"
      echo "==> Bundled BD-J JARs from ${java_dir} into Contents/Resources/java/"
      break
    fi
  fi
done

if [[ "${BUNDLE_DYLIBS}" == "true" ]]; then
  echo "==> Bundling non-system dynamic libraries into Contents/Frameworks/ and rewriting @rpath..."
  python3 - "${EXECUTABLE_DST}" "${FRAMEWORKS_DIR}" "${DEPS_PREFIX}" "${BREW_PREFIX}" <<'PY'
import glob
import os
import shutil
import subprocess
import sys
from collections import deque

executable = sys.argv[1]
frameworks_dir = sys.argv[2]
deps_prefix = sys.argv[3]
brew_prefix = sys.argv[4]

SYSTEM_PREFIXES = ("/System/Library/", "/usr/lib/")

search_dirs = []
if deps_prefix:
    search_dirs.append(os.path.join(deps_prefix, "lib"))
search_dirs.append(os.path.join(brew_prefix, "lib"))
search_dirs.extend(sorted(glob.glob(os.path.join(brew_prefix, "opt", "*", "lib"))))
search_dirs = [d for d in search_dirs if os.path.isdir(d)]


def run_cmd(args, check=True):
    return subprocess.run(args, check=check, capture_output=True, text=True)


def list_deps(binary_path):
    out = run_cmd(["otool", "-L", binary_path]).stdout.splitlines()
    deps = []
    # Line 0 is "<path>:". For dylibs, line 1 can be its own install_name ID.
    self_id = None
    if binary_path.endswith(".dylib"):
        id_out = run_cmd(["otool", "-D", binary_path]).stdout.splitlines()
        if len(id_out) >= 2:
            self_id = id_out[1].strip()
    for line in out[1:]:
        dep = line.strip().split(" (", 1)[0].strip()
        if not dep or dep == self_id:
            continue
        deps.append(dep)
    return deps


def list_rpaths(binary_path):
    out = run_cmd(["otool", "-l", binary_path]).stdout.splitlines()
    rpaths = []
    in_rpath = False
    for line in out:
        s = line.strip()
        if s == "cmd LC_RPATH":
            in_rpath = True
        elif in_rpath and s.startswith("path "):
            rpath = s[len("path "):].split(" (offset", 1)[0].strip()
            rpaths.append(rpath)
            in_rpath = False
        elif s.startswith("cmd "):
            in_rpath = False
    return rpaths


def resolve_dep(dep, loader_orig_path):
    if dep.startswith(SYSTEM_PREFIXES):
        return None
    if os.path.isabs(dep) and os.path.exists(dep):
        return os.path.realpath(dep)
    basename = os.path.basename(dep)
    candidates = []
    if loader_orig_path:
        loader_dir = os.path.dirname(loader_orig_path)
        if dep.startswith("@loader_path/"):
            candidates.append(os.path.join(loader_dir, dep[len("@loader_path/"):]))
        candidates.append(os.path.join(loader_dir, basename))
    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        for d in search_dirs:
            candidates.append(os.path.join(d, rel))
    for d in search_dirs:
        candidates.append(os.path.join(d, basename))
    for c in candidates:
        if os.path.exists(c):
            return os.path.realpath(c)
    raise RuntimeError(f"Unable to locate dynamic library '{dep}' referenced by '{loader_orig_path}'")


# Map bundled filename -> original realpath so we process each bundled dylib once.
bundled_origin = {}
queue = deque([(executable, executable)])
processed = set()

while queue:
    target_path, orig_path = queue.popleft()
    if target_path in processed:
        continue
    processed.add(target_path)

    deps = list_deps(target_path)
    for dep in deps:
        if dep.startswith(SYSTEM_PREFIXES):
            continue
        resolved = resolve_dep(dep, orig_path)
        if resolved is None:
            continue

        bundled_name = os.path.basename(dep)
        bundled_path = os.path.join(frameworks_dir, bundled_name)

        if bundled_name not in bundled_origin:
            shutil.copy2(resolved, bundled_path)
            os.chmod(bundled_path, 0o755)
            run_cmd(["install_name_tool", "-id", f"@rpath/{bundled_name}", bundled_path])
            bundled_origin[bundled_name] = resolved
            queue.append((bundled_path, resolved))

        new_ref = f"@rpath/{bundled_name}"
        if dep != new_ref:
            run_cmd(["install_name_tool", "-change", dep, new_ref, target_path])

# Normalize LC_RPATH on main executable: ensure @executable_path/../Frameworks and strip host build paths.
existing_rpaths = list_rpaths(executable)
if "@executable_path/../Frameworks" not in existing_rpaths:
    run_cmd(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", executable])

for rp in existing_rpaths:
    if rp != "@executable_path/../Frameworks" and (
        rp.startswith("/opt/homebrew")
        or rp.startswith("/usr/local")
        or (deps_prefix and rp.startswith(deps_prefix))
    ):
        run_cmd(["install_name_tool", "-delete_rpath", rp, executable], check=False)

# Verify zero non-system absolute paths remain in the executable or bundled dylibs.
leaked = []
for check_path in [executable] + sorted(glob.glob(os.path.join(frameworks_dir, "*.dylib"))):
    for dep in list_deps(check_path):
        if dep.startswith("/") and not dep.startswith(SYSTEM_PREFIXES):
            leaked.append((os.path.basename(check_path), dep))

if leaked:
    for owner, dep in leaked:
        print(f"ERROR: Unbundled absolute dylib reference in {owner}: {dep}", file=sys.stderr)
    sys.exit(1)

print(f"    Bundled {len(bundled_origin)} dynamic libraries into Contents/Frameworks/ (0 host paths remaining).")
PY
fi

echo "==> Inspecting linked dynamic libraries (otool -L):"
otool -L "${EXECUTABLE_DST}"

echo "==> Inspecting LC_RPATH entries:"
otool -l "${EXECUTABLE_DST}" | awk '/cmd LC_RPATH/{f=2} f{print; f--}' || true

echo "==> Performing bottom-up ad-hoc codesign:"
if compgen -G "${FRAMEWORKS_DIR}/*.dylib" > /dev/null; then
  for lib in "${FRAMEWORKS_DIR}"/*.dylib; do
    codesign --force --sign - "${lib}"
  done
fi
codesign --force --sign - "${EXECUTABLE_DST}"
codesign --force --sign - "${APP_DIR}"

echo "==> Verifying bundle signature:"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

echo "==> Built successfully: ${APP_DIR}"
