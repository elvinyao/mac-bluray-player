# mac-bluray-player

面向 **Apple Silicon (M1 / M2 / M3 / M4) macOS** 的原生蓝光 / 4K UHD / DVD 播放、翻录与刻录桌面应用（Swift + SwiftUI + `libmpv` / `libbluray`）。

特别针对**日版商业蓝光（动画、演唱会、电影）、日版 2 区 DVD、4K UHD 蓝光以及自刻盘 / BDMV / ISO** 的实际使用痛点设计，省去在 macOS 上手动折腾动态库与命令行的麻烦。

> **项目状态**：规划阶段（Phase 0 即将启动）。完整架构设计与分阶段里程碑请查看 [`docs/PLAN.md`](docs/PLAN.md)。

## 核心特性规划

- **光驱与碟片自动识别**：通过 macOS `DiskArbitration` + `IOKit` 自动识别 USB 蓝光/DVD 刻录机（如 Pioneer、Buffalo、Logitec、I-O DATA 等）、区分 4K UHD / 蓝光 / DVD / 数据盘 / 空白盘，并自动读取 `BDMV/META/DL/bdmt_jpn.xml` 中的日文标题与封面缩略图。
- **高画质原生播放引擎**：基于 `libmpv` + Apple **VideoToolbox** 硬件解码，支持 4K UHD HDR10 / Dolby Vision 色调映射、日版 1080i/480i 演唱会与动画 DVD 去隔行（Deinterlace / IVTC）、PGS 图形字幕、外挂 `.ass`/`.srt` 字幕拖放与时间轴微调。
- **解密环境诊断与向导（Environment Doctor）**：自动检测本机 `arm64` 架构的 `libdvdcss`、`libaacs`、`libbdplus`、`KEYDB.cfg` 以及 `MakeMKV` (`libmmbd`) 桥接状态，识别光驱是否支持 LibreDrive（4K UHD 必需），提供一键配置指引。
- **蓝光交互菜单（HDMV & BD-J）**：默认提供更稳健的「标题/选集模式」，并在后续阶段提供可选的「交互菜单模式」（支持 HDMV 与基于 JRE 的 BD-J 菜单）。
- **翻录与刻录套件**：支持无损 Remux 为 MKV / 整盘备份、Apple VideoToolbox 硬件转码，以及通过 macOS `DiscRecording.framework` / `xorriso`（UDF 2.50）进行 BD-R / BD-RE / DVD 刻录与擦除。

## 目标环境

- **硬件**：Apple Silicon Mac（M1 / M2 / M3 / M4，`arm64` 原生）
- **系统**：macOS 14.0 (Sonoma) 及以上
- **编译与验证**：项目将配置 GitHub Actions `macos-14` / `macos-15` (Apple Silicon) CI 自动编译与单元测试；实体光驱与商业光盘测试在用户本地 Mac 上运行。

## 路线图总览

| 阶段 | 目标 | 核心交付物 |
| :--- | :--- | :--- |
| **Phase 0** | 工程脚手架与 CI | SwiftPM 工程、`.app` 打包脚本、Homebrew 依赖脚本、Apple Silicon GitHub Actions CI |
| **Phase 1** | 原生播放 MVP | 光驱/插盘监听、`libbluray` 标题与日文元数据解析、`libmpv` 硬件解码播放、选集/音轨/字幕/去隔行 |
| **Phase 2** | 解密环境向导 | Environment Doctor 面板、`arm64` 库校验、`KEYDB.cfg` / `MakeMKV libmmbd` 无侵入桥接、光驱 LibreDrive 检测 |
| **Phase 3** | 4K UHD 与体验打磨 | HDR10/XDR 渲染调优、按碟片 ID 自动记忆进度与字幕偏移、媒体键/快捷键/画中画 |
| **Phase 4** | 交互式蓝光菜单 | HDMV & BD-J 菜单模式切换、JRE 检测与隔离配置、失败平滑回退标题模式 |
| **Phase 5** | 翻录与刻录套件 | 无损 MKV 翻录/备份、VideoToolbox 转码队列、UDF 2.50 BD/DVD/ISO 刻录与盘片擦除 |

## 法律与合规说明

本仓库**不包含、不分发**任何受版权保护的 AACS/BD+ 解密密钥（如 `KEYDB.cfg`）或第三方专有解密组件。所有商业光盘解密能力均由用户在本地自行配置标准开源库（`libdvdcss` / `libaacs` / `libbdplus`）或合法获取的第三方工具（如 `MakeMKV`），仅限用于个人合法拥有光盘的播放与个人备份。
