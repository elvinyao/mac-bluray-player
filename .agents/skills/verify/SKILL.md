---
name: verify
description: Verify changes in mac-bluray-player before shipping a PR — runs pre-push Swift concurrency/C-interop/security static audits, shell syntax checks, and monitors Apple Silicon macos-15 GitHub Actions CI until green (plus local Mac app checks when running on macOS). Use before finalizing any code, build-script, or workflow change; skip for pure doc typos.
---

# Verify `mac-bluray-player` Changes

Follow these steps in order before declaring any code, script, or CI change complete. Report what was run, what passed, and what could not be verified locally (e.g., physical USB optical drive testing when running in a Linux cloud VM).

## 1. Pre-Push Static Audit (Fast, Catches macOS CI Breaks Early)
1. **Shell scripts**: Run `bash -n scripts/*.sh` on every modified script and confirm execute bits (`test -x`).
2. **Swift concurrency audit**: Inspect every new or edited `@MainActor` type:
   - Any pure `static` helper called from `Task.detached`, nonisolated structs, or C callbacks MUST be marked `nonisolated`.
   - Any `DispatchQueue` accessed from a `nonisolated` callback on a `@MainActor` class MUST be `nonisolated let`.
3. **C-interop & CoreFoundation audit**:
   - Check every `CLibMPV`, `CLibBluray`, `DiskArbitration`, `OpenGL`, and `CoreFoundation` symbol against macOS 15 arm64 SDK headers.
   - Prefer Swift bridging (`String(cString:) as CFString`) over raw `CFStringCreateWithCString` encoding enums.
4. **Security & Invariant audit** (against `AGENTS.md` and `docs/SECURITY.md`):
   - Confirm `git status` / `git diff` contains zero `KEYDB.cfg`, `.iso`, media files, or hardcoded decryption keys.
   - Confirm `DecryptionBridge` strips `.dylib` before setting `LIBAACS_PATH` / `LIBBDPLUS_PATH`.
   - Confirm external CLI calls use `Process` with `[String]` arguments (no `/bin/sh -c` string interpolation of paths/volume names).

## 2. Cloud CI Verification (`macos-15` arm64)
1. Push the feature branch and open or update the PR.
2. Locate the active `pull_request` workflow run (`gh run list --branch <branch> --limit 3`) and watch it (`gh run watch <run-id> --exit-status`).
3. If CI fails:
   - Fetch only the failed log (`gh run view <run-id> --log-failed | tail -200`).
   - Fix the root cause, re-audit all downstream modules that did not compile yet, push, and re-watch until `Build & Test (macOS 15 arm64)` completes green (compile + `swift test --verbose` + `scripts/build-app.sh --debug` + `codesign --verify --deep --strict`).

## 3. Local macOS End-to-End Verification (When Running on Apple Silicon Mac)
1. Run `swift test --verbose` and `./scripts/build-app.sh --debug`.
2. Launch `open build/MacBluRayPlayer.app` and exercise:
   - Environment Doctor deep probe (verifies `libmpv` handle, `libbluray`, Mach-O `arm64`, `KEYDB.cfg`, MakeMKV/LibreDrive timeout behavior).
   - Edge cases: empty folder, malformed XML in `BDMV/META/DL/`, rapid stop/play cycling, dropping an external `.ass`/`.srt` file, and toggling all 4 deinterlace modes while confirming `hwdec` switches to `videotoolbox-copy`.
3. Clearly state in the final summary which checks ran on `macos-15` CI vs. which physical-drive checks require manual verification on the user's Mac.
