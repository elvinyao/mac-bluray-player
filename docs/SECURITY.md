# Security & Threat Model (`docs/SECURITY.md`)

This document defines the exact security boundaries, legal/compliance rules, and trust assumptions for `mac-bluray-player` so contributors and AI agents make accurate decisions without being either reckless or overly conservative.

## 1. Execution & Distribution Model
- **Non-sandboxed native `.app`**: Required to read `/Volumes/*` optical mounts, `/dev/rdisk*` for DVD CSS, Homebrew dynamic libraries (`/opt/homebrew/lib`), and user-installed external tools (`/Applications/MakeMKV.app`, `mkvmerge`, `ffmpeg`, `drutil`).
- **Entitlements & Hardened Runtime (`Sources/MacBluRayPlayerApp/Resources/MacBluRayPlayer.entitlements`)**: Applied by `scripts/build-app.sh` during signing (with `--options runtime` enabled when `CODESIGN_IDENTITY` is a non-adhoc signing identity):
  - `com.apple.security.cs.disable-library-validation` (`true`): Required solely to `dlopen` user-installed `libmmbd_new.dylib`, Homebrew `libaacs.dylib`, `libdvdcss.2.dylib`, and user-installed arm64 `libjvm.dylib` for BD-J.
  - `com.apple.security.cs.allow-jit` (`true`): Required for in-process HotSpot JVM (`libjvm.dylib`) JIT compilation when running BD-J interactive menus under Hardened Runtime on Apple Silicon.
  - `com.apple.security.cs.allow-unsigned-executable-memory` (`true`): Required for runtime code generation by in-process `libjvm.dylib` (BD-J) and `libmpv` LuaJIT under Hardened Runtime.
- **TCC Permissions**: `Info.plist` must declare `NSRemovableVolumesUsageDescription` and target `LSMinimumSystemVersion = 15.0`. Never attempt to bypass macOS SIP, TCC, or Gatekeeper checks.

## 2. Copyright & Decryption Compliance Boundaries
- **Zero Bundled Keys or Proprietary Binaries**: Never commit, bundle, cache in CI, or auto-download `KEYDB.cfg`, AACS VUKs, Processing Keys, Host Certificates, `libmmbd_new.dylib`, or `MakeMKV`.
- **User-Provided Local Bridge Only**: `KeyDBInspector.importKeyDB(from:)` only copies a local file explicitly picked by the user via `NSOpenPanel` into `~/Library/Preferences/aacs/KEYDB.cfg`.
- **No Global System Mutation**: Never require `sudo` or create symlinks in `/usr/local/lib` or inside `/Applications/MakeMKV.app`. Use in-process `LIBAACS_PATH` / `LIBBDPLUS_PATH` (omitting `.dylib`) instead.

## 3. Subprocess & Hardware Safety
- **No Shell Interpolation for User Paths**: Always invoke external executables (`makemkvcon`, `mkvmerge`, `ffmpeg`, `drutil`, `hdiutil`, `newfs_udf`, `java`) via `Process` with explicit `arguments: [String]` arrays — never concatenate untrusted disc volume names or file paths into `/bin/sh -c`.
- **Watchdog Timeouts on Hardware Probes**: USB optical bridges can hang indefinitely on SCSI / `SDF auto` probing. Every probe (`MakeMKVProbeRunner`, Java probe) must enforce a bounded timeout and terminate hung children.
- **Destructive Optical Operations (Phase 5 Burning/Erasing)**:
  - Never auto-erase a BD-RE/DVD-RW or burn media without explicit user confirmation naming the target drive and disc type.
  - Always acquire an exclusive `.burning` / `.ripping` lease from `DriveSessionCoordinator` before unmounting or locking a drive, and strictly ignore virtual disk images (`IOHDIXHDDrive` / `Virtual Interface`).
- **Mach-O Integrity**: Before bridging external dylibs, verify `arm64` slice presence via `MachOInspector` so mismatched x86_64 binaries fail fast with clear diagnostics instead of silent `dlopen` errors.

## 4. What Is Explicitly In-Scope (Do Not Over-Restrict)
- Reading mounted optical volumes under `/Volumes/*` and local user-selected `BDMV` / `VIDEO_TS` / `.iso` / subtitle files.
- Running read-only `makemkvcon -r info list`, `drutil status`, and `java -version` locally for Environment Doctor diagnostics.
- Ad-hoc bottom-up `codesign --force --sign - --entitlements Sources/MacBluRayPlayerApp/Resources/MacBluRayPlayer.entitlements` during local development and CI bundle verification (or `--options runtime` when a non-adhoc `CODESIGN_IDENTITY` is provided).
