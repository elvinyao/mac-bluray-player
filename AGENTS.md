# AGENTS.md — Hard Invariants for `mac-bluray-player`

Keep this file under 120 lines. Only record verified, high-cost invariants here; prune rules that newer models no longer violate. Read `docs/SECURITY.md` before changing dynamic library loading, entitlements, subprocesses, or optical drive I/O.

## Target & License
- **Platform**: Apple Silicon (`arm64`) macOS 15+ recommended (SwiftPM target `.macOS(.v14)`).
- **License**: `GPL-3.0-or-later` (required by linked GPL `mpv`, `ffmpeg`, `libdvdnav`, `libdvdcss`). Do not introduce GPLv2-only dependencies.
- **CI Runner**: Always use `macos-15` (or `macos-26`); `macos-14` is retired.

## Verified Technical Invariants (Do Not Regress)
1. **No VLCKit**: Unify both Title Mode (`bd://mpls/<id>`) and Menu Mode (`bd://menu`) on `libmpv 0.42+`.
2. **`libbluray` Decryption Bridge**: Always configure `LIBAACS_PATH` and `LIBBDPLUS_PATH` via `DecryptionBridge` **omitting the `.dylib` suffix** (`dl_posix.c` appends `.dylib` unconditionally). MakeMKV's library is `/Applications/MakeMKV.app/Contents/lib/libmmbd_new` (never `libmmbd.dylib`). Never use `setenv("DYLD_LIBRARY_PATH", ...)` or symlink into `/usr/local/lib`.
3. **Blu-ray Playlist Addressing**: Always play via `bluray-device` + `bd://mpls/<playlist_id>` (never numeric title index, which drifts under `TITLES_RELEVANT`).
4. **Interlaced Video & VideoToolbox**: macOS zero-copy `videotoolbox` silently skips `bwdif`/IVTC. Always switch `hwdec` to `videotoolbox-copy` whenever `video-params/interlaced` is true or `deinterlaceMode != .off`.
5. **HDR Color Space Safety**: Enable `--target-colorspace-hint` **only** on PQ/HLG HDR streams (keep OFF for SDR to prevent MoltenVK 2.4 gamma shadow crush).
6. **Exclusive Optical Drive Access**: All playback, inspection, ripping, and burning must acquire a lease through `DriveSessionCoordinator` and ignore virtual disk images (`IOHDIXHDDrive`).
7. **Deterministic Disc IDs**: Never use macOS Volume UUID for bookmarks. Use AACS `disc_id` or `DiscBookmarkStore.computeFingerprint(for:)`.
8. **BD-J Java Guard**: Enforce arm64 JDK 11–23 (recommend 11/17 LTS); flag Java 24+ as incompatible (`SecurityManager` removed).
9. **Ripping & Burning**: Pass `--minlength=0` to `makemkvcon` (preserves 90s anime NCOP/NCED). Never use `xorriso` for UDF; master BD UDF 2.50 via `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` (strip `.DS_Store`/`._*`) and DVD-Video via `hdiutil makehybrid -udf -udf-version 1.02 -iso`.
10. **Swift Concurrency & C Interop**: Mark pure static helpers on `@MainActor` classes as `nonisolated`. Never rely on `pkgConfig: "mpv"` in `Package.swift` (breaks on keg-only `libarchive`); keep `MAC_BLURAY_DEPS_PREFIX` / Homebrew path resolution.

## Verification Gate
Before opening or updating any PR with code or script changes, run the `.agents/skills/verify/SKILL.md` workflow and ensure `macos-15` GitHub Actions CI passes green.
