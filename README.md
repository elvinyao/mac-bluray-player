# mac-bluray-player

面向 **Apple Silicon (M1 / M2 / M3 / M4) macOS** 的原生蓝光 / 4K UHD / DVD 播放、翻录与刻录桌面应用（Swift + SwiftUI + AppKit + `libmpv 0.42+` + `libbluray`）。

特别针对**日版商业蓝光（动画、演唱会、电影）、日版 2 区 DVD、4K UHD 蓝光以及自刻盘 / BDMV / ISO** 的实际使用痛点设计，省去在 macOS 上手动折腾动态库与命令行的麻烦。

> **项目状态**：规划已通过开源项目交叉评审，正在推进 **Phase 0 工程脚手架与 Apple Silicon CI**。完整架构设计与分阶段里程碑请查看 [`docs/PLAN.md`](docs/PLAN.md)。

## 核心特性规划

- **光驱与碟片自动识别**：通过 macOS `DiskArbitration` + `IOKit` 自动识别 USB 蓝光/DVD 刻录机（如 Pioneer、Buffalo、Logitec、I-O DATA 等）、区分 4K UHD / 蓝光 / DVD / 数据盘 / 空白盘；通过 `DriveSessionCoordinator` 避免播放、翻录与刻录争抢光驱；自动读取 `bdmt_jpn.xml` → `bdmt_eng.xml` → `bd_get_meta()` → UDF 卷标降级链获取标题与封面图。
- **统一 `libmpv 0.42+` 播放与交互菜单引擎**：
  - **Title Mode（默认主力）**：`bd://mpls/<playlist_id>` + Apple **VideoToolbox** 硬件解码（隔行源自动切换 `videotoolbox-copy` 以启用 BWDIF 60p / IVTC 24p）、`vo=gpu-next` + MoltenVK 4K UHD HDR10 / Dolby Vision Profile 7 FEL 渲染、PGS/ASS HDR 峰值调节、外挂 `.ass`/`.srt` 拖放与时间轴微调。
  - **Menu Mode（Phase 4）**：直接复用 `mpv 0.42+` 原生 `--disc-menu=yes` / `bd://menu` / `discnav` 能力支持 DVD、HDMV 与 BD-J 菜单（无需引入 ~1 GB 的 `VLCKit`），并支持一键平滑回退 Title Mode。
- **解密环境诊断与向导（Environment Doctor）**：通过进程内 `LIBAACS_PATH` / `LIBBDPLUS_PATH`（无 `.dylib` 后缀）无侵入切换 **MakeMKV (`libmmbd_new.dylib`)**（推荐用于最新日版 BD，**4K UHD 必需**）或 **`libaacs >= 0.12.0` + `KEYDB.cfg`**（仅 AACS 1.x）；校验 `arm64` 架构、MakeMKV Beta Key/授权有效期、BD-J **arm64 JDK 11/17 LTS**（拦截不兼容的 Java 24+）、光驱真实内芯与 LibreDrive 状态。
- **翻录与刻录套件（Phase 5）**：
  - 翻录：`makemkvcon -r --progress=-same --minlength=0`（解密/备份/翻录）+ `mkvmerge`（无损 MPLS → MKV 封装与精准音轨/字幕筛选）+ `ffmpeg`（Apple VideoToolbox HEVC/H.264 转码）。
  - 刻录：两阶段制盘 → 刻录（`/sbin/newfs_udf -r 2.50 --dup-meta-part-file` 制作蓝光 UDF 2.50 镜像、`hdiutil makehybrid -udf-version 1.02` 制作 DVD-Video 镜像，再通过 `DiscRecording.framework` / `drutil` 完成物理刻录、校验与 BD-RE/DVD-RW 擦除）。

## 目标环境

- **硬件**：Apple Silicon Mac（M1 / M2 / M3 / M4，`arm64` 原生）
- **系统**：macOS 15.0 (Sequoia) 及以上推荐（Homebrew `mpv`/`ffmpeg` 预编译 bottle 目标；SwiftPM 部署目标兼容 macOS 14+）
- **编译与验证**：通过 GitHub Actions **`macos-15` / `macos-26`** (Apple Silicon) runner 自动编译与运行单元测试；实体光驱、商业碟片与物理刻录测试在用户本地 Mac 上运行。

## 路线图总览

| 阶段 | 目标 | 核心交付物 |
| :--- | :--- | :--- |
| **Phase 0** | 工程脚手架与 CI | SwiftPM 多模块工程、GPL-3.0 协议、`Info.plist` TCC 描述、`setup-deps.sh`、`build-app.sh`、`macos-15` CI |
| **Phase 1** | 原生播放 MVP | `OpticalDriveMonitor` + `DriveSessionCoordinator`、`DiscInspector`（Clip 图去重/分集/ScreenPass 检测）、`libmpv` 播放与 4 档去隔行/IVTC、定制 `libmpv` 构建脚本（含 `dvdnav`） |
| **Phase 2** | 解密环境向导 | Environment Doctor 面板、`LIBAACS_PATH`/`LIBBDPLUS_PATH` 无侵入桥接、`libmmbd_new` 与 `libaacs >= 0.12.0` 检测、MakeMKV/LibreDrive/RPC-2 诊断 |
| **Phase 3** | 4K UHD 与体验打磨 | `vo=gpu-next` + MoltenVK `CAMetalLayer` `wid`（HDR10/DV P7 FEL/XDR 调优）、PGS/ASS HDR 亮度调节、基于 Disc ID/IFO 哈希的书签、媒体键与防休眠 |
| **Phase 4** | 蓝光交互菜单 | 基于 `libmpv 0.42+` 的 HDMV & BD-J 菜单模式、捆绑 BD-J `.jar`s、arm64 JDK 11/17 LTS 校验、一键回退 Title Mode |
| **Phase 5** | 翻录与刻录套件 | `makemkvcon` + `mkvmerge` + `ffmpeg` 翻录/转码工作台；`newfs_udf -r 2.50` / `hdiutil` + `DiscRecording`/`drutil` 刻录与擦除 |

## 开源协议与法律说明

- **开源协议**：本项目采用 **`GPL-3.0-or-later`**（因链接 GPL 许可的 `mpv`、`ffmpeg`、`libdvdnav` 与 `libdvdcss`，与 IINA 保持一致）。
- **合规说明**：本仓库**不包含、不分发**任何受版权保护的 AACS/BD+ 解密密钥（如 `KEYDB.cfg`）或第三方专有解密组件。所有商业光盘解密能力均由用户在本地自行配置标准开源库（`libdvdcss` / `libaacs`）或合法获取的第三方工具（如 `MakeMKV`），仅限用于个人合法拥有光盘的播放与个人备份。
