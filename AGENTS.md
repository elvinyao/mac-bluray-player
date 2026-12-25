# AGENTS.md — Hard Invariants & Repo Learnings for `mac-bluray-player`

Keep this file under 120 lines. Only record verified, high-cost invariants and hard-won repo learnings here; prune rules that newer models no longer violate. Read `docs/SECURITY.md` before changing dynamic library loading, entitlements, subprocesses, or optical drive I/O.

## Repo Layout & Toolchain
- **Default Branch & License**: Default branch is `master` (not `main`). License is `GPL-3.0-or-later` (required by linked GPL `mpv`, `ffmpeg`, `libdvdnav`, `libdvdcss`); never add GPLv2-only dependencies.
- **Target Platform**: Apple Silicon (`arm64`) macOS 15+ recommended (`Package.swift` uses `swift-tools-version: 5.10`, `.macOS(.v14)`).
- **Modules**:
  - `Sources/CLibMPV` & `Sources/CLibBluray`: System C modulemaps + shim headers.
  - `Sources/DiscCore`: Optical drive watcher (`DiskArbitration`), exclusive `DriveSessionCoordinator`, `libbluray` clip-graph `DiscInspector`, `BDMTParser`, `DecryptionBridge`, `BDJEnvironmentBridge`, `MachOInspector`, `KeyDBInspector`, `MakeMKVProbe`, `OpticalHardwareInspector`, `EnvironmentDoctor`, `DecryptionErrorAdvisor`, `DiscBookmarkStore`.
  - `Sources/PlayerEngine`: `MPVEngine` (`libmpv 0.42+`), `MPVVideoView` (`CAOpenGLLayer`), `SystemPlaybackBridge` (`IOPMAssertion` + `MediaPlayer`).
  - `Sources/DiscTools`: `RipJobManager` (`makemkvcon`/`mkvmerge`/`ffmpeg` VT), `BurnJobManager` (`newfs_udf 2.50`/`hdiutil`/`drutil`).
  - `Sources/MacBluRayPlayerApp`: SwiftUI desktop app (`Resources/Info.plist` excluded in `Package.swift` and copied by `scripts/build-app.sh`).
- **Scripts**: `scripts/setup-deps.sh` (`--ci` for fast core brew deps), `scripts/build-app.sh` (`.app` assembly + `otool` + bottom-up ad-hoc `codesign`), `scripts/build-deps.sh` (custom `libmpv` with `-Ddvdnav=enabled`; `--with-bdj` builds `libbluray` BD-J `.jar`s with arm64 JDK 11/17 + `ant`).

## Verified Technical Invariants (Do Not Regress)
1. **No VLCKit**: Unify both Title Mode (`bd://mpls/<id>`) and Menu Mode (`bd://menu` + `discnav`) on `libmpv 0.42+`. When loading external ASS subtitles in Menu Mode, warn about `mpv#18481` chapter timestamp desync and offer 1-click fallback to Title Mode.
2. **`libbluray` Decryption Bridge**: Always configure `LIBAACS_PATH` and `LIBBDPLUS_PATH` via `DecryptionBridge` **omitting the `.dylib` suffix** (`dl_posix.c` appends `.dylib` unconditionally). MakeMKV's library is `/Applications/MakeMKV.app/Contents/lib/libmmbd_new` (never `libmmbd.dylib`). Enforce `libaacs >= 0.12.0` (Darwin 16-byte SCSI CDB fix MR !19). Never use `setenv("DYLD_LIBRARY_PATH", ...)` or symlink into `/usr/local/lib`.
3. **Blu-ray Playlist Addressing**: Always set `bluray-device` + open `bd://mpls/<playlist_id>` (handles spaces/Japanese Unicode in `/Volumes/...` and avoids `TITLES_RELEVANT` index drift).
4. **Interlaced Video & VideoToolbox**: macOS zero-copy `videotoolbox` silently skips `bwdif`/IVTC. Always switch `hwdec` to `videotoolbox-copy` whenever `video-params/interlaced` is true or `deinterlaceMode != .off`.
5. **HDR & XDR Safety**: Enable `--target-colorspace-hint` **only** on PQ/HLG HDR streams (keep OFF for SDR to prevent MoltenVK 2.4 gamma shadow crush). Keep `--screenshot-sw=yes` and clamp PGS/ASS HDR peaks (`10...1000` nits). Commit `CAMetalLayer.wantsExtendedDynamicRangeContent` on `@MainActor`.
6. **Exclusive Optical Drive Access**: All inspection, playback, ripping, and burning must acquire a lease through `DriveSessionCoordinator` and filter out virtual disk images (`IOHDIXHDDrive`) created during UDF staging.
7. **Deterministic Disc IDs**: Never use macOS Volume UUID for bookmarks. Use AACS `disc_id` or `DiscBookmarkStore.computeFingerprint(for:)`.
8. **BD-J Java & JAR Guard**: Enforce arm64 JDK 11–23 (recommend 11/17 LTS; Java 24+ removes `SecurityManager` and breaks BD-J). Require both `libbluray-j2se-*.jar` and `libbluray-awt-j2se-*.jar` in `LIBBLURAY_CP` (stock Homebrew `libbluray` omits both).
9. **Ripping & Burning**: Pass `--minlength=0` to `makemkvcon` (default 120s skips 90s anime NCOP/NCED); enforce watchdog timeouts on `makemkvcon` probes (USB enclosures can hang on `SDF auto`). Use `mkvmerge` (not `ffmpeg`) for lossless MPLS remuxing. Never use `xorriso` for UDF; master BD UDF 2.50 via `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` (`COPYFILE_DISABLE=1`, strip `.DS_Store`/`.Spotlight-V100`/`.fseventsd`) and DVD-Video via `hdiutil makehybrid -udf -udf-version 1.02 -iso`.

## Hard-Won SwiftPM, macOS & CI Learnings
- **Never use `pkgConfig: "mpv"` in `Package.swift`**: Homebrew `mpv.pc` lists keg-only `libarchive` in `Requires.private`, causing SwiftPM `pkgConfig` parsing to fail (`mpv/client.h not found`) and breaking Xcode. Resolve `MAC_BLURAY_DEPS_PREFIX` / `HOMEBREW_PREFIX` / `/opt/homebrew` directly in `Package.swift` via `swiftSettings` (`-Xcc -I.../include`) and `linkerSettings` (`-L.../lib`).
- **Explicit macOS Framework Linking**: Keep `.linkedFramework("DiskArbitration")` on `DiscCore` and `.linkedFramework("OpenGL")`, `.linkedFramework("IOKit")`, `.linkedFramework("MediaPlayer")` + `-Xcc -DGL_SILENCE_DEPRECATION` on `PlayerEngine`.
- **Swift Concurrency Gotchas**:
  - Pure `static` helpers on `@MainActor` classes (e.g., `OpticalDriveMonitor.classifyMedia`) MUST be marked `nonisolated` so background `Task.detached` callers compile.
  - Queues accessed from `nonisolated` C callbacks on `@MainActor` classes MUST be `nonisolated let`.
  - Never capture a mutable `var` (like a `DriveLease`) directly inside `defer { Task { ... } }`; bind an immutable `let` snapshot before entering `Task`.
- **CoreFoundation Bridging**: Prefer `String(cString: name) as CFString` over raw `CFStringCreateWithCString` encoding enums (avoids SDK naming typos like `CFStringBuiltInEncoding` vs `CFStringBuiltInEncodings`).
- **`libmpv` & `CAOpenGLLayer` Lifecycle**: Set `setlocale(LC_NUMERIC, "C")` and `setenv("MPVBUNDLE", "true", 1)` before `mpv_create()`/`mpv_initialize()`. Create `mpv_render_context` lazily in `draw(inCGLContext:)` when the CGL context is current, and tear down in strict reverse order: clear update callback → lock CGL context & `mpv_render_context_free` → `mpv_terminate_destroy`.
- **CI Runners & PR Workflow**:
  - Always target `macos-15` (or `macos-26`); `macos-14` is retired and Homebrew `mpv`/`ffmpeg` dropped macOS 14 bottles.
  - `macos-15` arm64 runners frequently queue 5–10+ minutes. Keep `.github/workflows/ci.yml` deduplicated (`push` on `master`/`main` only + `pull_request`, `concurrency: cancel-in-progress: true`, Homebrew + `.build` caches). Always run the pre-push static audit in `.agents/skills/verify/SKILL.md` so a typo never burns a 10-minute runner queue.
  - For stacked PRs, retarget child PRs to `master` and merge with `--merge` (not squash) to avoid branch drift conflicts.

## Verification Gate
Before opening or updating any PR with code or script changes, run `.agents/skills/verify/SKILL.md` and ensure `macos-15` GitHub Actions CI passes green.
