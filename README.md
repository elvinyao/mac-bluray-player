# mac-bluray-player

面向 **Apple Silicon (M1 / M2 / M3 / M4) macOS** 的原生蓝光 / 4K UHD / DVD 播放、翻录与刻录桌面应用（Swift + SwiftUI + AppKit + `libmpv 0.42+` + `libbluray`）。

特别针对**日版商业蓝光（动画、演唱会、电影）、日版 2 区 DVD、4K UHD 蓝光以及自刻盘 / BDMV / ISO** 的实际使用痛点设计，省去在 macOS 上手动折腾动态库与命令行的麻烦。

> **项目状态**：核心播放、解密环境诊断、BD-J 菜单与翻录/刻录工作台已落地并在 Apple Silicon macOS 15 CI 上持续验证；原生 Metal EDR (`vo=gpu-next`) 渲染列为后续路线图。完整架构设计与安全边界请查看 [`docs/PLAN.md`](docs/PLAN.md) 与 [`docs/SECURITY.md`](docs/SECURITY.md)。

## 核心特性

- **光驱与碟片自动识别**：通过 macOS `DiskArbitration` 自动识别 USB 蓝光/DVD 刻录机（如 Pioneer、Buffalo、Logitec、I-O DATA 等）、过滤虚拟磁盘镜像（`IOHDIXHDDrive` / `Virtual Interface`）、区分 4K UHD / 蓝光 / DVD / 数据盘 / 空白盘；通过 `DriveSessionCoordinator` 避免播放、翻录与刻录争抢光驱；自动读取 `bdmt_jpn.xml` → `bdmt_eng.xml` → `bd_get_meta()` → UDF 卷标降级链获取标题与封面图。
- **统一 `libmpv 0.42+` 播放与交互菜单引擎**：
  - **Title Mode（默认主力）**：`bd://mpls/<playlist_id>` + Apple **VideoToolbox** 硬件解码（逐行片源保持零拷贝 `videotoolbox`，检测到 `video-frame-info/interlaced` 或手动开启 BWDIF 60p / IVTC 24p 时自动切换 `videotoolbox-copy`）；当前运行期采用 `vo=libmpv` OpenGL (`CAOpenGLLayer`) 将 HDR 色调映射至 SDR 输出，支持外挂 `.ass`/`.srt` 拖放与时间轴微调（原生 Metal EDR / `vo=gpu-next` + MoltenVK HDR10/Dolby Vision Profile 7 FEL 渲染列为后续路线图）。
  - **Menu Mode**：直接复用 `mpv 0.42+` 原生 `--disc-menu=yes` / `bd://menu` / `discnav` 能力支持 DVD、HDMV 与 BD-J 菜单（无需引入 ~1 GB 的 `VLCKit`），并支持一键平滑回退 Title Mode。
- **解密环境诊断与向导（Environment Doctor）**：通过进程内 `LIBAACS_PATH` / `LIBBDPLUS_PATH`（无 `.dylib` 后缀）无侵入切换 **MakeMKV (`libmmbd_new.dylib`)**（推荐用于最新日版 BD，**4K UHD 必需**）或 **`libaacs >= 0.12.0` + `KEYDB.cfg`**（仅 AACS 1.x）；校验 `arm64` 架构、MakeMKV Beta Key/授权有效期、BD-J **arm64 JDK 11–23**（推荐 11/17 LTS，拦截不兼容的 Java 24+）、光驱真实内芯与 LibreDrive 状态、严格锁区机型（Matshita/Panasonic）启发式提示以及 `com.apple.digihub` DVD 自动启动设置。
- **翻录与刻录套件**：
  - 翻录：`makemkvcon -r --progress=-same --minlength=0`（解密/备份/翻录）+ `mkvmerge`（无损 MPLS → MKV 封装与精准音轨/字幕筛选）+ `ffmpeg`（Apple VideoToolbox HEVC/H.264 转码，含原生 iPad 兼容 `.mp4` 预设）。
  - 刻录：两阶段制盘 → 刻录（`hdiutil create -type UDIF -layout NONE` + `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` + `hdiutil attach -nobrowse -mountpoint` 制作蓝光 UDF 2.50 镜像、`hdiutil makehybrid -udf-version 1.02` 制作 DVD-Video 镜像，再通过 `drutil` 完成物理刻录、校验与 BD-RE/DVD-RW 擦除）。

## 目标环境

- **硬件**：Apple Silicon Mac（M1 / M2 / M3 / M4，`arm64` 原生）
- **系统**：**macOS 15.0 (Sequoia) 及以上**（`Package.swift`、`Info.plist`、`scripts/build-deps.sh` 与 Homebrew 预编译 bottle 统一对齐 macOS 15.0）
- **编译与验证**：通过 GitHub Actions **`macos-15`** (Apple Silicon) runner 自动编译、运行单元测试、执行全量 Mach-O `otool -L`/`otool -l` 泄漏检查与带 entitlements 的 `codesign --verify --deep --strict`；实体光驱、商业碟片与物理刻录测试在用户本地 Mac 上运行。

## 路线图总览

| 阶段 | 状态 | 核心交付物 |
| :--- | :--- | :--- |
| **Phase 0** | 已实现 | SwiftPM 多模块工程（macOS 15.0）、GPL-3.0 协议、`Info.plist` + `MacBluRayPlayer.entitlements`、`setup-deps.sh`、`build-app.sh`（全 Mach-O RPATH 清理与验签）、`macos-15` CI |
| **Phase 1** | 已实现 | `OpticalDriveMonitor` + `DriveSessionCoordinator`、`DiscInspector`（Clip 图去重/分集/ScreenPass 检测）、`libmpv` 播放与 4 档去隔行/IVTC、定制 `libmpv` 构建脚本（`scripts/build-deps.sh`，含 `libdvdnav`） |
| **Phase 2** | 已实现 | Environment Doctor 面板、`LIBAACS_PATH`/`LIBBDPLUS_PATH` 无侵入桥接、`libmmbd_new` 与 `libaacs >= 0.12.0` 检测、MakeMKV/LibreDrive/光驱内芯启发式诊断与 `digihub` 检查 |
| **Phase 3** | 核心已实现 / Metal EDR 规划中 | 基于 Disc ID/IFO/ISO 哈希的断点续播书签、媒体键（`MPRemoteCommandCenter`）与防休眠（`IOPMAssertion`）、HDR→SDR 色调映射（当前 `vo=libmpv` OpenGL）；原生 `vo=gpu-next` + MoltenVK `CAMetalLayer` HDR10/DV P7 FEL/XDR 与 HDR 字幕峰值调节列为后续里程碑 |
| **Phase 4** | 已实现 | 基于 `libmpv 0.42+` 的 HDMV & BD-J 菜单模式、捆绑 BD-J `.jar`s（单路径 `LIBBLURAY_CP`）、arm64 JDK 11–23 校验、一键回退 Title Mode |
| **Phase 5** | 已实现 | `makemkvcon` + `mkvmerge` + `ffmpeg` 翻录/转码工作台；`hdiutil` + `newfs_udf -r 2.50` + `drutil` 两阶段制盘、物理刻录与擦除 |

## 开源协议与法律说明

- **开源协议**：本项目采用 **`GPL-3.0-or-later`**（因链接 GPL 许可的 `mpv`、`ffmpeg`、`libdvdnav` 与 `libdvdcss`，与 IINA 保持一致）。
- **合规说明**：本仓库**不包含、不分发**任何受版权保护的 AACS/BD+ 解密密钥（如 `KEYDB.cfg`）或第三方专有解密组件。所有商业光盘解密能力均由用户在本地自行配置标准开源库（`libdvdcss` / `libaacs`）或合法获取的第三方工具（如 `MakeMKV`），仅限用于个人合法拥有光盘的播放与个人备份。
