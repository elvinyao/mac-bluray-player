# Security & Threat Model (`docs/SECURITY.md`)

This document defines the exact security boundaries, legal/compliance rules, and trust assumptions for `mac-bluray-player` so contributors and AI agents make accurate decisions without being either reckless or overly conservative.

## 1. Execution & Distribution Model
- **Non-sandboxed native `.app`**: Required to read `/Volumes/*` optical mounts, `/dev/rdisk*` for DVD CSS, Homebrew dynamic libraries (`/opt/homebrew/lib`), and user-installed external tools (`/Applications/MakeMKV.app`, `mkvmerge`, `ffmpeg`, `drutil`).
- **Hardened Runtime (when notarized)**: Must include `com.apple.security.cs.disable-library-validation` solely to `dlopen` user-installed `libmmbd_new.dylib` / Homebrew `libaacs.dylib` / `libdvdcss.2.dylib`.
- **TCC Permissions**: `Info.plist` must declare `NSRemovableVolumesUsageDescription`. Never attempt to bypass macOS SIP, TCC, or Gatekeeper checks.

## 2. Copyright & Decryption Compliance Boundaries
- **Zero Bundled Keys or Proprietary Binaries**: Never commit, bundle, cache in CI, or auto-download `KEYDB.cfg`, AACS VUKs, Processing Keys, Host Certificates, `libmmbd_new.dylib`, or `MakeMKV`.
- **User-Provided Local Bridge Only**: `KeyDBInspector.importKeyDB(from:)` only copies a local file explicitly picked by the user via `NSOpenPanel` into `~/Library/Preferences/aacs/KEYDB.cfg`.
- **No Global System Mutation**: Never require `sudo` or create symlinks in `/usr/local/lib` or inside `/Applications/MakeMKV.app`. Use in-process `LIBAACS_PATH` / `LIBBDPLUS_PATH` (omitting `.dylib`) instead.

## 3. Subprocess & Hardware Safety
- **No Shell Interpolation for User Paths**: Always invoke external executables (`makemkvcon`, `mkvmerge`, `ffmpeg`, `drutil`, `hdiutil`, `newfs_udf`, `java`) via `Process` with explicit `arguments: [String]` arrays — never concatenate untrusted disc volume names or file paths into `/bin/sh -c`.
- **Watchdog Timeouts on Hardware Probes**: USB optical bridges can hang indefinitely on SCSI / `SDF auto` probing. Every probe (`MakeMKVProbeRunner`, Java probe) must enforce a bounded timeout and terminate hung children.
- **Destructive Optical Operations (Phase 5 Burning/Erasing)**:
  - Never auto-erase a BD-RE/DVD-RW or burn media without explicit user confirmation naming the target drive and disc type.
  - Always acquire an exclusive `.burning` / `.ripping` lease from `DriveSessionCoordinator` before unmounting or locking a drive, and strictly ignore virtual disk images (`IOHDIXHDDrive`).
- **Mach-O Integrity**: Before bridging external dylibs, verify `arm64` slice presence via `MachOInspector` so mismatched x86_64 binaries fail fast with clear diagnostics instead of silent `dlopen` errors.

## 4. What Is Explicitly In-Scope (Do Not Over-Restrict)
- Reading mounted optical volumes under `/Volumes/*` and local user-selected `BDMV` / `VIDEO_TS` / `.iso` / subtitle files.
- Running read-only `makemkvcon -r info list`, `drutil status`, and `java -version` locally for Environment Doctor diagnostics.
- Ad-hoc bottom-up `codesign --force --sign -` during local development and CI bundle verification.
