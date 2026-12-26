import Foundation

/// Actionable Chinese troubleshooting advice mapped from raw AACS, MakeMKV, DVD RPC-2, and TCC errors.
public struct ErrorAdvice: Sendable, Codable, Equatable {
    public let title: String
    public let cause: String
    public let steps: [String]

    public init(title: String, cause: String, steps: [String]) {
        self.title = title
        self.cause = cause
        self.steps = steps
    }
}

/// Translates cryptic `libbluray`, `libaacs`, `libdvdcss`, `mpv`, and macOS errors into
/// concrete Chinese troubleshooting steps tailored for Japanese Blu-ray / 4K UHD / DVD discs.
public enum DecryptionErrorAdvisor {
    public static func advise(
        rawError: String,
        aacsErrorCode: Int32? = nil,
        isUHD: Bool = false
    ) -> ErrorAdvice? {
        let lower = rawError.lowercased()

        // 1. MakeMKV Beta Key / Evaluation expired
        if lower.contains("evaluation period") || lower.contains("shareware functionality") || lower.contains("beta key") || lower.contains("msg:5050") || lower.contains("error 5050") {
            return ErrorAdvice(
                title: "MakeMKV 授权或 Beta Key 已过期",
                cause: "MakeMKV 免费 Beta Key 每 1–2 个月需要续期，过期后 libmmbd_new 会静默拒绝解密。",
                steps: [
                    "打开 /Applications/MakeMKV.app，前往 帮助 → 注册，输入最新 Beta Key 或永久授权码。",
                    "重启 MacBluRayPlayer 并重新打开光盘。"
                ]
            )
        }

        // 2. macOS TCC Removable Volumes EPERM (must precede `isUHD` so UHD permission errors aren't masked)
        if lower.contains("operation not permitted") || lower.contains("eperm") || lower.contains("permission denied") {
            return ErrorAdvice(
                title: "macOS 移动卷访问权限受限 (TCC)",
                cause: "macOS 隐私保护阻止了应用读取 /Volumes/ 下的光盘卷或 /dev/rdisk 设备。",
                steps: [
                    "打开「系统设置 → 隐私与安全性 → 文件与文件夹」，为 MacBluRayPlayer 勾选「可移动宗卷」。",
                    "如播放 DVD 原始设备仍报权限错误，请检查是否被系统自带 DVD Player.app 或其他翻录软件占用。"
                ]
            )
        }

        // 3. macOS libaacs < 0.12.0 Darwin 16-byte CDB bug (MR !19): BD_AACS_MMC_FAILED == -6
        if lower.contains("mmc failure") || aacsErrorCode == -6 {
            return ErrorAdvice(
                title: "光驱 AACS MMC 通信失败",
                cause: "常见于旧版 libaacs (< 0.12.0) 的 macOS SCSI CDB 长度 bug，或光驱未启用 LibreDrive。",
                steps: [
                    "执行 `brew upgrade libaacs` 确保升级至 >= 0.12.0。",
                    "更推荐使用 MakeMKV (libmmbd_new) 作为解密后端（Environment Doctor → 蓝光解密后端）。"
                ]
            )
        }

        // 4. 4K UHD / AACS 2.0 / Bus Encryption / Revoked Host Cert (BD_AACS_NO_CERT == -4, BD_AACS_CERT_REVOKED == -5)
        if isUHD || lower.contains("aacs 2") || lower.contains("bus encryption") || lower.contains("host certificate") || lower.contains("revoked") || aacsErrorCode == -4 || aacsErrorCode == -5 {
            return ErrorAdvice(
                title: "需要 MakeMKV (libmmbd_new) 与 LibreDrive 支持",
                cause: "4K UHD (AACS 2.0/2.1) 及带总线加密 (Bus Encryption) / 高版本 MKB 的新日版蓝光无法仅靠 libaacs + KEYDB.cfg 解密。",
                steps: [
                    "在 /Applications/ 安装 MakeMKV.app，并在 Environment Doctor 中将后端切换为 MakeMKV (libmmbd_new)。",
                    "运行「深度硬件与 MakeMKV 检测」，确认光驱的 LibreDrive 状态为 Enabled（4K UHD 必须）。"
                ]
            )
        }

        // 5. Missing VUK / Processing Key in KEYDB.cfg (BD_AACS_NO_CONFIG == -2, BD_AACS_NO_PK == -3)
        if lower.contains("no valid processing key") || lower.contains("missing vuk") || lower.contains("aacs decryption failed") || aacsErrorCode == -2 || aacsErrorCode == -3 {
            return ErrorAdvice(
                title: "缺少当前光盘的 AACS 解密密钥",
                cause: "当前 KEYDB.cfg 未收录这张碟片的 VUK / Processing Key，或 MakeMKV 桥接未生效。",
                steps: [
                    "推荐：在 Environment Doctor 中切换为 MakeMKV (libmmbd_new) 后端。",
                    "或者：在 Environment Doctor 中导入包含最新密钥的 KEYDB.cfg（仅支持 AACS 1.x）。"
                ]
            )
        }

        // 6. DVD RPC-2 region lock / Matshita firmware block
        if lower.contains("region code is mismatched") || lower.contains("rpc") || lower.contains("dvdcss") {
            return ErrorAdvice(
                title: "DVD 硬件区码（RPC-2）拦截",
                cause: "部分严格硬件锁区光驱（尤其是 Matshita/Panasonic 机芯）会在固件层拒绝读取与当前区码不匹配的日版 2 区 DVD。",
                steps: [
                    "请检查光驱型号；Matshita/Panasonic 机芯遇到跨区 DVD 时无法通过 libdvdcss 暴力破解。",
                    "如确需长期播日版 2 区 DVD，可在系统或 MakeMKV 确认光驱剩余硬件区码修改次数，并建议在系统设置 → CD 与 DVD 中关闭自动启动 Apple DVD Player。"
                ]
            )
        }

        // 7. Missing libdvdnav in stock Homebrew mpv
        if lower.contains("dvd://") || lower.contains("unrecognized file format") && lower.contains("dvd") {
            return ErrorAdvice(
                title: "当前 libmpv 未编入 libdvdnav 模块",
                cause: "Homebrew 默认预编译的 mpv 不包含 libdvdnav/libdvdread，无法直接打开 dvd://。",
                steps: [
                    "在项目目录运行 `./scripts/build-deps.sh` 编译开启 `-Ddvdnav=enabled` 的定制 libmpv。",
                    "再使用 `MAC_BLURAY_DEPS_PREFIX=\"$PWD/build/deps\" ./scripts/build-app.sh --release` 重新构建应用。"
                ]
            )
        }

        return nil
    }
}
