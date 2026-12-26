# AGENTS.md — Hard Invariants & Repo Learnings for `mac-bluray-player`

Keep this file under 120 lines. Only record verified, high-cost invariants and hard-won repo learnings here; prune rules that newer models no longer violate. Read `docs/SECURITY.md` before changing dynamic library loading, entitlements, subprocesses, or optical drive I/O.

## Repo Layout & Toolchain
- **Default Branch & License**: Default branch is `master` (not `main`). License is `GPL-3.0-or-later` (required by linked GPL `mpv`, `ffmpeg`, `libdvdnav`, `libdvdcss`); never add GPLv2-only dependencies.
- **Target Platform**: Apple Silicon (`arm64`) macOS 15+ recommended (`Package.swift` uses `swift-tools-version: 5.10`, `.macOS(.v14)`).
- **Modules**:
  - `Sources/CLibMPV` & `Sources/CLibBluray`: System C modulemaps + shim headers.
  - `Sources/DiscCore`: `OpticalDriveMonitor` (`DiskArbitration`, whole-disk/slice deduplication), `DriveSessionCoordinator`, `ProcessRunner` (deadlock-free/EOF-safe subprocess helper), `DiscInspector`, `BDMTParser`, `DecryptionBridge`, `BDJEnvironmentBridge`, `MachOInspector`, `KeyDBInspector`, `MakeMKVProbe`, `OpticalHardwareInspector`, `EnvironmentDoctor`, `DecryptionErrorAdvisor`, `DiscBookmarkStore`.
  - `Sources/PlayerEngine`: `MPVEngine` (`libmpv 0.42+`), `MPVVideoView` (`CAOpenGLLayer`), `SystemPlaybackBridge` (`IOPMAssertion` + `MediaPlayer`).
  - `Sources/DiscTools`: `RipJobManager` (`makemkvcon`/`mkvmerge`/`ffmpeg` VT), `BurnJobManager` (`UDRW` + `newfs_udf 2.50`/`hdiutil`/`drutil`).
  - `Sources/MacBluRayPlayerApp`: SwiftUI desktop app (`Resources/Info.plist` excluded in `Package.swift` and copied by `scripts/build-app.sh`). Hoist long-running job managers (`RipJobManager`, `BurnJobManager`) on `AppViewModel`, never view-local `@StateObject` inside switched detail views.
- **Scripts**: `scripts/setup-deps.sh` (`--ci` for fast core brew deps), `scripts/build-app.sh` (transitive `.dylib` bundling into `Contents/Frameworks/` + `@rpath` rewrite + BD-J JAR copy + bottom-up ad-hoc `codesign`), `scripts/build-deps.sh` (custom `libmpv` with `-Ddvdnav=enabled`; `--with-bdj` builds `libbluray` BD-J `.jar`s with arm64 JDK 11/17 + `ant`).

## Verified Technical Invariants (Do Not Regress)
1. **No VLCKit**: Unify both Title Mode (`bd://mpls/<id>`) and Menu Mode (`bd://menu` + `discnav`) on `libmpv 0.42+`. When loading external ASS subtitles in Menu Mode, warn about `mpv#18481` chapter timestamp desync and offer 1-click fallback to Title Mode.
2. **`libbluray` Decryption Bridge**: Always configure `LIBAACS_PATH` and `LIBBDPLUS_PATH` via `@MainActor DecryptionBridge.applyToProcess()` **omitting the `.dylib` suffix** (`dl_posix.c` appends `.dylib` unconditionally). Never call `setenv`/`unsetenv` on background threads (`Task.detached`). MakeMKV's library is `/Applications/MakeMKV.app/Contents/lib/libmmbd_new` (never `libmmbd.dylib`). Enforce `libaacs >= 0.12.0` (MR !19). Never use `setenv("DYLD_LIBRARY_PATH", ...)` or symlink into `/usr/local/lib`.
3. **Blu-ray Playlist Addressing & Bookmark Resume**: Always set `bluray-device` + open `bd://mpls/<playlist_id>`. Apply resume bookmarks deterministically on `MPV_EVENT_FILE_LOADED` (`pendingResumeBookmark`)—never use a fixed `Task.sleep`.
4. **Interlaced Video & VideoToolbox**: macOS zero-copy `videotoolbox` silently skips `bwdif`/IVTC. Always switch `hwdec` to `videotoolbox-copy` whenever `video-params/interlaced` is true or `deinterlaceMode != .off`.
5. **HDR & Renderer Honesty**: `vo=libmpv` OpenGL (`CAOpenGLLayer`) tone-maps HDR to SDR (`supportsNativeMetalEDR == false`); do not claim native Apple XDR EDR headroom until a real `vo=gpu-next` + `CAMetalLayer` host lands. Keep `--target-colorspace-hint` OFF for SDR, keep `--screenshot-sw=yes`, and clamp PGS/ASS HDR peaks (`10...1000` nits).
6. **Exclusive Optical Drive Access**: All inspection, playback, ripping, and burning must enforce `DriveSessionCoordinator` leases (never swallow `driveBusy` with `try?`), await `stopPlaybackAndReleaseLease()` before handing off a drive, unmount via `DADiskUnmount` before burning/erasing, and filter out virtual disk images (`IOHDIXHDDrive`).
7. **Deterministic Disc IDs**: Never use macOS Volume UUID for bookmarks. Use AACS `disc_id` or `DiscBookmarkStore.computeFingerprint(for:)`.
8. **BD-J Java & JAR Guard**: Enforce arm64 JDK 11–23 (recommend 11/17 LTS; Java 24+ removes `SecurityManager` and breaks BD-J). Require both `libbluray-j2se-*.jar` and `libbluray-awt-j2se-*.jar` in `LIBBLURAY_CP` (stock Homebrew `libbluray` omits both).
9. **Ripping & Burning**: Pass `--minlength=0` to `makemkvcon` (protects 90s anime NCOP/NCED); use `mkvmerge` (not `ffmpeg`) for lossless MPLS remuxing. Never use `xorriso` for UDF; master BD UDF 2.50 on a **writable `-type UDRW`** image (`hdiutil attach -nomount -readwrite`, free-space preflight, `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file`, `COPYFILE_DISABLE=1`, recursive POSIX metadata strip, guaranteed `hdiutil detach`), pass explicit `-drive` to `drutil`, and master DVD-Video via `hdiutil makehybrid -udf -udf-version 1.02 -iso`.

## Hard-Won SwiftPM, macOS & CI Learnings
- **Never use `pkgConfig: "mpv"` in `Package.swift`**: Homebrew `mpv.pc` lists keg-only `libarchive` in `Requires.private`, breaking SwiftPM/Xcode. Resolve `MAC_BLURAY_DEPS_PREFIX` / `HOMEBREW_PREFIX` / `/opt/homebrew` via `swiftSettings` (`-Xcc -I.../include`) and `linkerSettings` (`-L.../lib`). Attach `-Xlinker -rpath` **only** to final executable/test targets (not transitive library targets) to avoid `ld: warning: duplicate -rpath`.
- **Explicit macOS Framework Linking**: Keep `.linkedFramework("DiskArbitration")` on `DiscCore` and `.linkedFramework("OpenGL")`, `.linkedFramework("IOKit")`, `.linkedFramework("MediaPlayer")` + `-Xcc -DGL_SILENCE_DEPRECATION` on `PlayerEngine`.
- **macOS `FileManager` Hides `._*` AppleDouble Entries**: Both `FileManager.enumerator(at: URL)` and `contentsOfDirectory(atPath:)` rely on `CFURLEnumerator` on macOS 15 and silently hide `._*` files. Always use raw Darwin POSIX `opendir`/`readdir`/`unlink` when stripping AppleDouble metadata (e.g., `UDFMasteringSpec.stripMetadataArtifacts`).
- **Swift Exclusive Access on C Fixed-Size Char Arrays**: When converting `entry.pointee.d_name` (C tuple) to `String`, bind `let dName = entry.pointee.d_name` and `let dNameSize = MemoryLayout.size(ofValue: dName)` **before** calling `withUnsafePointer(to: dName)` (never read `dName` inside `withUnsafePointer(to: &dName)`).
- **Subprocess Pipes & Swift 6 Concurrency**: Always route subprocesses through `ProcessRunner` (concurrent pipe drain before exit wait to prevent 64 KB pipe deadlocks; clear `readabilityHandler = nil` immediately on EOF to prevent 100% CPU spin; line-buffer across chunks). Never call `DispatchSemaphore.wait` or `DispatchGroup.wait` inside `Task.detached` (Swift 6 error + blocks cooperative threads)—run sync waits on `DispatchQueue.global` wrapped in `withCheckedContinuation`.
- **Swift Actor & Callback Lifetime Gotchas**:
  - Mark pure `static` helpers on `@MainActor` classes `nonisolated`; mark queues touched from C callbacks `nonisolated let`.
  - Never pass `Unmanaged.passRetained(self)` into C callbacks (`mpv_set_wakeup_callback`, `DiskArbitration`)—it creates an unreachable `deinit` retain cycle. Use a retained weak-referencing box (`EngineWakeupBox`, `RenderUpdateBox`, `OpticalMonitorBox`) invalidated after teardown joins callbacks.
  - Attach temporary `DASession`s to `daQueue` via `DASessionSetDispatchQueue` before `DADiskUnmount`/`DADiskEject` or callbacks will hang forever.
  - Run `OpticalDriveMonitor.classifyMedia` on `daQueue`, never `@MainActor`.
  - Bind app teardown to `NSApplicationDelegate.applicationWillTerminate`, never `WindowGroup.onDisappear`.
- **`libmpv` & `CAOpenGLLayer` Lock Ordering**: Set `setlocale(LC_NUMERIC, "C")` and `setenv("MPVBUNDLE", "true", 1)` before `mpv_create()`/`mpv_initialize()`. Maintain strict **`CGLLockContext` → `renderLock`** ordering across `draw(inCGLContext:)` and `detach()` (matching CoreAnimation's entry lock) so `mpv_render_context_free` cannot UAF `mpv_render_context_render` or AB-BA deadlock. Always call `mpv_render_context_update(rCtx)` when `MPV_RENDER_PARAM_ADVANCED_CONTROL` is enabled.
- **CoreFoundation Bridging**: Prefer `String(cString: name) as CFString` over raw `CFStringCreateWithCString` encoding enums.
- **CI Runners & PR Workflow**:
  - Target `macos-15` (or `macos-26`); `macos-14` is retired. `macos-15` arm64 runners can queue 5–15 min; keep `.github/workflows/ci.yml` deduplicated with Homebrew + `.build` caches and always run pre-push static checks.
  - Use manual `.github/workflows/verify-custom-deps.yml` (`workflow_dispatch`) to validate `scripts/build-deps.sh` (`libdvdnav` + optional `--with-bdj`) and produce a downloadable standalone `.app` artifact.

## Verification Gate
Before opening or updating any PR with code or script changes, run `.agents/skills/verify/SKILL.md` and ensure `macos-15` GitHub Actions CI passes green.
