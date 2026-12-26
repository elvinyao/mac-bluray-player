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
  export PKG_CONFIG_PATH="${DEPS_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libxml2/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
else
  export PKG_CONFIG_PATH="${BREW_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/opt/libxml2/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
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
ENTITLEMENTS_PATH="${REPO_ROOT}/Sources/MacBluRayPlayerApp/Resources/MacBluRayPlayer.entitlements"

if [[ ! -f "${ENTITLEMENTS_PATH}" ]]; then
  echo "Error: Entitlements file not found at ${ENTITLEMENTS_PATH}" >&2
  exit 1
fi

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
  python3 - "${EXECUTABLE_DST}" "${FRAMEWORKS_DIR}" "${RESOURCES_DIR}" "${DEPS_PREFIX}" "${BREW_PREFIX}" <<'PY'
import glob
import json
import os
import shutil
import struct
import subprocess
import sys
from collections import deque

executable = sys.argv[1]
frameworks_dir = sys.argv[2]
resources_dir = sys.argv[3]
deps_prefix = sys.argv[4]
brew_prefix = sys.argv[5]

SYSTEM_PREFIXES = ("/System/Library/", "/usr/lib/")
MACHO_DIRECT_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # MH_MAGIC / MH_CIGAM (32-bit)
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64 / MH_CIGAM_64 (64-bit)
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",  # FAT_MAGIC_64 / FAT_CIGAM_64
}
MACHO_FAT32_MAGICS = {b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}

search_dirs = []
if deps_prefix:
    search_dirs.append(os.path.join(deps_prefix, "lib"))
search_dirs.append(os.path.join(brew_prefix, "lib"))
search_dirs.extend(sorted(glob.glob(os.path.join(brew_prefix, "opt", "*", "lib"))))
search_dirs = [d for d in search_dirs if os.path.isdir(d)]


def run_cmd(args, check=True):
    return subprocess.run(args, check=check, capture_output=True, text=True)


def is_macho(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(8)
        if len(hdr) < 4:
            return False
        if hdr[:4] in MACHO_DIRECT_MAGICS:
            return True
        if hdr[:4] in MACHO_FAT32_MAGICS and len(hdr) == 8:
            # Disambiguate FAT Mach-O (nfat_arch <= 32) from Java .class files (major >= 45).
            nfat_arch = struct.unpack(">I" if hdr[:4] == b"\xca\xfe\xba\xbe" else "<I", hdr[4:8])[0]
            return 0 < nfat_arch <= 32
        return False
    except OSError:
        return False


def discover_framework_machos():
    found = []
    for root, _, files in os.walk(frameworks_dir):
        for name in sorted(files):
            path = os.path.join(root, name)
            if is_macho(path):
                found.append(path)
    return sorted(found)


def list_deps(binary_path):
    out = run_cmd(["otool", "-L", binary_path]).stdout.splitlines()
    deps = []
    # Query LC_ID_DYLIB via otool -D for any Mach-O (not limited to .dylib suffix).
    self_id = None
    id_out = run_cmd(["otool", "-D", binary_path]).stdout.splitlines()
    if len(id_out) >= 2 and id_out[1].strip():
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


def is_host_rpath(rp):
    if rp.startswith(("@executable_path", "@loader_path", "@rpath")):
        return False
    if rp.startswith(SYSTEM_PREFIXES):
        return False
    if (
        rp.startswith("/opt/homebrew")
        or rp.startswith("/usr/local")
        or (deps_prefix and rp.startswith(deps_prefix))
        or (brew_prefix and rp.startswith(brew_prefix))
        or rp.startswith("/")
    ):
        return True
    return False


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


# Map canonical os.path.realpath(dep) -> bundled filename to avoid duplicate symlinked SONAMEs
# and detect silent basename aliasing collisions across distinct libraries.
bundled_origin = {}
bundled_name_to_real = {}
queue = deque([(executable, executable)])
processed = set()


def ensure_bundled(canonical_real, preferred_name):
    if canonical_real in bundled_origin:
        return bundled_origin[canonical_real]

    if preferred_name in bundled_name_to_real and bundled_name_to_real[preferred_name] != canonical_real:
        raise RuntimeError(
            f"Basename collision in Contents/Frameworks/: '{preferred_name}' maps to both "
            f"'{bundled_name_to_real[preferred_name]}' and '{canonical_real}'"
        )

    bundled_path = os.path.join(frameworks_dir, preferred_name)
    shutil.copy2(canonical_real, bundled_path)
    os.chmod(bundled_path, 0o755)
    run_cmd(["install_name_tool", "-id", f"@rpath/{preferred_name}", bundled_path])
    bundled_origin[canonical_real] = preferred_name
    bundled_name_to_real[preferred_name] = canonical_real
    queue.append((bundled_path, canonical_real))
    return preferred_name


def drain_queue():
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

            bundled_name = ensure_bundled(resolved, os.path.basename(dep))
            new_ref = f"@rpath/{bundled_name}"
            if dep != new_ref:
                run_cmd(["install_name_tool", "-change", dep, new_ref, target_path])


def find_optional_lib(filename):
    for d in search_dirs:
        candidate = os.path.join(d, filename)
        if os.path.exists(candidate):
            return candidate
    return None


def bundle_optional_dlopen_lib(filename):
    found = find_optional_lib(filename)
    if not found:
        return None
    canonical = os.path.realpath(found)
    bundled_name = ensure_bundled(canonical, filename)
    if bundled_name != filename:
        alias_path = os.path.join(frameworks_dir, filename)
        if not os.path.lexists(alias_path):
            os.symlink(bundled_name, alias_path)
    return canonical


# 1. Transitive closure starting from main executable.
drain_queue()

# 2. Explicitly bundle dlopen-loaded libraries when present in DEPS_PREFIX or Homebrew:
#    - libdvdcss.2.dylib (dlopen'd by libdvdread for CSS DVD decryption)
#    - libMoltenVK.dylib + MoltenVK_icd.json (Vulkan portability ICD for MoltenVK / future vo=gpu-next)
bundled_extras = []
if bundle_optional_dlopen_lib("libdvdcss.2.dylib"):
    bundled_extras.append("libdvdcss.2.dylib")

if bundle_optional_dlopen_lib("libMoltenVK.dylib"):
    bundled_extras.append("libMoltenVK.dylib")
    icd_candidates = []
    if deps_prefix:
        icd_candidates.extend([
            os.path.join(deps_prefix, "etc", "vulkan", "icd.d", "MoltenVK_icd.json"),
            os.path.join(deps_prefix, "share", "vulkan", "icd.d", "MoltenVK_icd.json"),
        ])
    icd_candidates.extend([
        os.path.join(brew_prefix, "etc", "vulkan", "icd.d", "MoltenVK_icd.json"),
        os.path.join(brew_prefix, "share", "vulkan", "icd.d", "MoltenVK_icd.json"),
        os.path.join(brew_prefix, "opt", "molten-vk", "etc", "vulkan", "icd.d", "MoltenVK_icd.json"),
        os.path.join(brew_prefix, "opt", "molten-vk", "share", "vulkan", "icd.d", "MoltenVK_icd.json"),
    ])
    icd_data = {
        "file_format_version": "1.0.0",
        "ICD": {
            "library_path": "../../../Frameworks/libMoltenVK.dylib",
            "api_version": "1.2.0",
            "is_portability_driver": True,
        },
    }
    for icd_src in icd_candidates:
        if os.path.isfile(icd_src):
            with open(icd_src, "r", encoding="utf-8") as f:
                icd_data = json.load(f)
            icd_data.setdefault("ICD", {})["library_path"] = "../../../Frameworks/libMoltenVK.dylib"
            break
    icd_dir = os.path.join(resources_dir, "vulkan", "icd.d")
    os.makedirs(icd_dir, exist_ok=True)
    icd_dst = os.path.join(icd_dir, "MoltenVK_icd.json")
    with open(icd_dst, "w", encoding="utf-8") as f:
        json.dump(icd_data, f, indent=4)
        f.write("\n")
    bundled_extras.append("vulkan/icd.d/MoltenVK_icd.json")

# Process transitive dependencies of any newly added dlopen libraries.
drain_queue()

# 3. Normalize LC_RPATH on main executable AND strip host LC_RPATH from EVERY bundled Mach-O.
existing_exec_rpaths = list_rpaths(executable)
if "@executable_path/../Frameworks" not in existing_exec_rpaths:
    run_cmd(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", executable])

all_framework_machos = discover_framework_machos()
for binary_path in [executable] + all_framework_machos:
    for rp in list_rpaths(binary_path):
        if is_host_rpath(rp):
            run_cmd(["install_name_tool", "-delete_rpath", rp, binary_path])

# 4. Automated otool -L AND otool -l verification across main executable and EVERY Mach-O in Contents/Frameworks/.
leaked_deps = []
leaked_rpaths = []

if "@executable_path/../Frameworks" not in list_rpaths(executable):
    leaked_rpaths.append((os.path.basename(executable), "<missing @executable_path/../Frameworks>"))

for check_path in [executable] + all_framework_machos:
    rel_name = os.path.relpath(check_path, os.path.dirname(os.path.dirname(executable)))
    for dep in list_deps(check_path):
        if dep.startswith("/") and not dep.startswith(SYSTEM_PREFIXES):
            leaked_deps.append((rel_name, dep))
    for rp in list_rpaths(check_path):
        if is_host_rpath(rp):
            leaked_rpaths.append((rel_name, rp))

if leaked_deps or leaked_rpaths:
    for owner, dep in leaked_deps:
        print(f"ERROR: Unbundled absolute dylib reference in {owner}: {dep}", file=sys.stderr)
    for owner, rp in leaked_rpaths:
        print(f"ERROR: Host LC_RPATH leak in {owner}: {rp}", file=sys.stderr)
    sys.exit(1)

extras_msg = f" (extras: {', '.join(bundled_extras)})" if bundled_extras else ""
print(
    f"    Bundled {len(bundled_origin)} unique Mach-O libraries into Contents/Frameworks/{extras_msg}; "
    f"verified {1 + len(all_framework_machos)} Mach-O binaries (0 host dylib refs, 0 host LC_RPATH leaks)."
)
PY
fi

echo "==> Inspecting linked dynamic libraries (otool -L):"
otool -L "${EXECUTABLE_DST}"

echo "==> Inspecting executable LC_RPATH entries (otool -l):"
otool -l "${EXECUTABLE_DST}" | awk '/cmd LC_RPATH/{f=3} f{print; f--}' || true

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
CODESIGN_APP_FLAGS=(--force --sign "${CODESIGN_IDENTITY}" --entitlements "${ENTITLEMENTS_PATH}")
CODESIGN_LIB_FLAGS=(--force --sign "${CODESIGN_IDENTITY}")
if [[ "${CODESIGN_IDENTITY}" != "-" ]]; then
  CODESIGN_APP_FLAGS+=(--options runtime --timestamp)
  CODESIGN_LIB_FLAGS+=(--timestamp)
fi

echo "==> Performing bottom-up codesign (identity: ${CODESIGN_IDENTITY}):"
python3 - "${FRAMEWORKS_DIR}" "${CODESIGN_LIB_FLAGS[@]}" <<'PY'
import os
import struct
import subprocess
import sys

frameworks_dir = sys.argv[1]
codesign_flags = sys.argv[2:]

MACHO_DIRECT_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
MACHO_FAT32_MAGICS = {b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}


def is_macho(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(8)
        if len(hdr) < 4:
            return False
        if hdr[:4] in MACHO_DIRECT_MAGICS:
            return True
        if hdr[:4] in MACHO_FAT32_MAGICS and len(hdr) == 8:
            nfat_arch = struct.unpack(">I" if hdr[:4] == b"\xca\xfe\xba\xbe" else "<I", hdr[4:8])[0]
            return 0 < nfat_arch <= 32
        return False
    except OSError:
        return False


found = []
for root, _, files in os.walk(frameworks_dir):
    for name in sorted(files):
        p = os.path.join(root, name)
        if is_macho(p):
            found.append(p)

for p in sorted(found):
    subprocess.run(["codesign", *codesign_flags, p], check=True)

print(f"    Signed {len(found)} Mach-O binaries in Contents/Frameworks/.")
PY

codesign "${CODESIGN_APP_FLAGS[@]}" "${EXECUTABLE_DST}"
codesign "${CODESIGN_APP_FLAGS[@]}" "${APP_DIR}"

echo "==> Verifying bundle signature and entitlements:"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"
codesign -d --entitlements :- "${APP_DIR}" >/dev/null

echo "==> Built successfully: ${APP_DIR}"
