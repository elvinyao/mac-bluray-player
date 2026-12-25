# mac-bluray-player 架构设计与开发计划

> 目标平台：**Apple Silicon (`arm64`) macOS 14.0+ (Sonoma / Sequoia)**
> 技术栈：**Swift + SwiftUI + AppKit + `libmpv` + `libbluray` + `libdvdnav` + `DiscRecording`**

---

## 1. 需求与场景分析

本软件主要解决在 Apple Silicon Mac 上连接 USB 蓝光/DVD 刻录机（尤其是日版 Pioneer、Buffalo、Logitec、I-O DATA 等机型）时的完整使用闭环：

1. **商业正版蓝光（日版动画 / 演唱会 / 电影）**：
   - 多集拼盘结构（单盘 3–6 集 + NCOP/NCED/特典），需要直观的选集、章节、多音轨和 PGS 图形字幕体验；
   - 演唱会与早期动画常见 `1080i` 隔行扫描，需要高质量实时去隔行；
   - 日版原盘看生肉/配外挂中文字幕是高频需求，需要支持拖放 `.ass`/`.srt` 及毫秒级时间轴微调；
   - 商业盘普遍采用 AACS / BD+ 加密，需要清晰的本地解密环境配置机制。
2. **商业正版 DVD（含日版 2 区）与自刻盘 / BDMV / ISO**：
   - 支持日版 Region 2 DVD 播放（借助 `libdvdcss` 避免消耗光驱硬件区码修改次数）；
   - 支持 `480i` NTSC 隔行/胶片混合源的去隔行与反交错（IVTC）；
   - 支持直接打开本地 `BDMV` 文件夹、`VIDEO_TS` 文件夹与 `.iso` 镜像。
3. **4K UHD 蓝光**：
   - 支持 10-bit HEVC 硬件解码（VideoToolbox）与 HDR10 / PQ 色调映射；
   - 检测光驱型号与固件是否具备 LibreDrive 条件，并联动 `MakeMKV` (`libmmbd`) 或用户本地密钥。
4. **蓝光交互菜单（HDMV & BD-J）**：
   - 默认提供稳定、快速的**标题模式（Title Mode）**；
   - 提供可选的**交互菜单模式（Menu Mode）**，支持 HDMV 及需 JRE 运行时的 BD-J Java 菜单。
5. **翻录（Ripping）与刻录（Burning）**：
   - 翻录：无损 Remux 为 MKV、整盘备份、可选 Apple VideoToolbox 硬件转码；
   - 刻录：支持数据盘（UDF 2.50/2.60）、`BDMV` / `VIDEO_TS` 与 `.iso` 镜像刻录到 BD-R / BD-RE / DVD±R，以及可擦写光盘擦除。

---

## 2. 总体架构设计

```mermaid
flowchart TB
    subgraph UI["SwiftUI + AppKit 原生界面层"]
        Home["光驱/碟片库首页<br/>Disc Browser & Cover Art"]
        PlayerUI["播放器窗口<br/>HUD / 选集 / 字幕 / 音轨"]
        DoctorUI["解密环境诊断<br/>Environment Doctor"]
        ToolsUI["翻录与刻录工作台<br/>Ripper & Burner"]
    end

    subgraph Core["Swift 核心业务层"]
        DiscMon["OpticalDriveMonitor<br/>DiskArbitration + IOKit"]
        Meta["DiscMetadataParser<br/>libbluray + bdmt_jpn.xml + libdvdread"]
        EnvMgr["DecryptionEnvManager<br/>libaacs / KEYDB / MakeMKV libmmbd / JRE"]
        EngineCtrl["PlaybackController<br/>Title Mode / Menu Mode 统一状态机"]
        RipMgr["RipJobManager<br/>makemkvcon / ffmpeg 队列"]
        BurnMgr["BurnJobManager<br/>DiscRecording + xorriso"]
    end

    subgraph Native["底层 C / 系统框架层 (arm64)"]
        MPV["libmpv (Primary Engine)<br/>VideoToolbox + Metal/OpenGL + HDR"]
        MenuEng["Menu Engine (Phase 4)<br/>VLCKit 或 libbluray ARGB 菜单桥"]
        BDLib["libbluray / libdvdnav / libdvdcss"]
        SysFW["macOS Frameworks<br/>DiskArbitration / IOKit / DiscRecording"]
    end

    UI --> Core
    DiscMon --> SysFW
    Meta --> BDLib
    EngineCtrl --> MPV
    EngineCtrl --> MenuEng
    EnvMgr --> BDLib
    BurnMgr --> SysFW
```

### 关键技术决策说明

#### 2.1 为什么采用 `libmpv` 为主引擎 + 独立菜单引擎（Phase 4）？
- **`libmpv` 的优势**：对 Apple Silicon `VideoToolbox` 硬件解码、4K HDR10/Dolby Vision 色调映射（`vo=gpu-next`）、PGS/ASS 字幕渲染、BWDIF 去隔行、精确 seek 和音画同步的支持是开源界最强（也是 IINA 的核心引擎）。
- **`libmpv` 的明确局限**：`mpv` 的 `bd://` 协议**不支持蓝光交互菜单（BD-J / HDMV 鼠标与遥控器交互）**，仅支持按 Title 播放。
- **最佳折中方案**：
  - **Title Mode（默认）**：使用 `libmpv` 播放，画质最稳、解码最省电、选集与外挂字幕体验最好；
  - **Menu Mode（Phase 4）**：通过双引擎抽象（`PlaybackEngine` 协议）引入 **`VLCKit`（或专用 `libbluray` 菜单层）** 处理 HDMV 与 BD-J 交互菜单，并在检测到菜单崩溃/缺少 JRE 时一键平滑切回 Title Mode。

#### 2.2 动态库与解密环境的无侵入隔离（Apple Silicon 关键细节）
在 macOS 上折腾蓝光最常见的坑有两个：
1. 误装 `x86_64` 版的 `libaacs.dylib` / `libmmbd.dylib`，在 `arm64` 进程里静默加载失败；
2. 需要 `sudo` 手动往 `/usr/local/lib` 创建软链，容易被系统更新或 SIP 影响。

**我们的方案**：
- 使用 `Mach-O` 头部检查（或 `file` / `lipo -archs`）自动校验所有依赖动态库是否包含 `arm64` slice；
- 在应用沙盒外（开发期采用非沙盒原生 `.app`，这是访问底层光驱设备节点 `/dev/rdisk*`、Homebrew 库和外部工具的必要前提）通过应用私有目录 `~/Library/Application Support/MacBluRayPlayer/lib/` 维护按需软链，在初始化 `libbluray` / `libmpv` 前按用户选择的策略优先加载：
  1. `MakeMKV` 的 `libmmbd.dylib`（如用户已安装 MakeMKV，自动检测其架构与版本，通杀最新日版 BD 与 4K UHD）；
  2. Homebrew 的 `libaacs.dylib` + `libbdplus.dylib` + `~/Library/Preferences/aacs/KEYDB.cfg`；
  3. Homebrew 的 `libdvdcss.dylib`（DVD 解密与跨区播放）。

#### 2.3 构建方式与 Apple Silicon CI
- **项目组织**：使用 **Swift Package Manager (`Package.swift`)** 管理模块拆分 + 轻量 `scripts/build-app.sh` 组装 `.app` Bundle（含 `Info.plist` 与 `@rpath`），既可以用 `swift build` / `./scripts/build-app.sh` 一键编译，也可以直接用 Xcode 打开 `Package.swift` 调试。
- **持续集成**：因为本仓库是 **Public** 仓库，我们可以直接使用 GitHub Actions 免费的 **`macos-14` / `macos-15` (Apple Silicon `arm64`)** runner：
  - 每次提交自动 `brew install mpv libbluray libdvdnav libdvdcss libaacs`；
  - 执行 `swift build` 与 `swift test`，确保每一行 Swift 代码和 C Bridging 在真实 Apple Silicon macOS 上编译通过、测试绿灯；
  - 实体 USB 光驱、商业碟片、4K UHD 与真实刻录测试在你的 Mac 本地完成。

---

## 3. 建议的代码目录结构

```text
mac-bluray-player/
├── Package.swift                      # SwiftPM 多模块定义 (macOS 14+, arm64)
├── README.md
├── docs/
│   └── PLAN.md                        # 本规划文档
├── scripts/
│   ├── setup-deps.sh                  # 一键安装/检查 Homebrew arm64 依赖
│   └── build-app.sh                   # 构建并打包 MacBluRayPlayer.app
├── .github/
│   └── workflows/
│       └── ci.yml                     # Apple Silicon macOS 自动编译与单测
├── Sources/
│   ├── CLibMPV/                       # libmpv C 头文件 modulemap
│   ├── CLibBluray/                    # libbluray C 头文件 modulemap
│   ├── DiscCore/                      # 纯逻辑与系统接口（可单测）
│   │   ├── OpticalDriveMonitor.swift  # DiskArbitration + IOKit 光驱监听
│   │   ├── DiscInspector.swift        # BDMV/VIDEO_TS/ISO 结构与标题探测
│   │   ├── BDMTParser.swift           # BDMV/META/DL/bdmt_*.xml 日文元数据与封面解析
│   │   ├── EnvironmentDoctor.swift    # arm64 动态库、KEYDB、MakeMKV、JRE、LibreDrive 诊断
│   │   └── DiscBookmarkStore.swift    # 按 Disc ID 持久化播放进度与字幕设置
│   ├── PlayerEngine/                  # 播放引擎抽象与实现
│   │   ├── PlaybackEngine.swift       # 统一播放协议（Title Mode / Menu Mode）
│   │   ├── MPVEngine.swift            # libmpv 封装、VideoToolbox、HDR、去隔行、字幕控制
│   │   └── MPVVideoView.swift         # NSViewRepresentable (Metal / OpenGL Layer)
│   ├── DiscTools/                     # Phase 5 翻录与刻录模块
│   │   ├── RipJobManager.swift        # makemkvcon / ffmpeg 翻录与转码队列
│   │   └── BurnJobManager.swift       # DiscRecording.framework + xorriso 刻录引擎
│   └── MacBluRayPlayerApp/            # SwiftUI 桌面主应用
│       ├── App.swift
│       ├── Views/
│       │   ├── LibraryHomeView.swift  # 插盘首页、碟片卡片、选集列表
│       │   ├── PlayerWindowView.swift # 播放器主窗口与悬浮 HUD
│       │   ├── TrackPopoverView.swift # 音轨/PGS 字幕/外挂字幕偏移面板
│       │   ├── DoctorView.swift       # 环境诊断与一键修复向导
│       │   └── ToolsView.swift        # 翻录 & 刻录界面
│       └── Resources/
│           └── Info.plist
└── Tests/
    └── DiscCoreTests/                 # BDMT XML 解析、标题分类、环境诊断等单元测试
```

---

## 4. 分阶段开发里程碑（Phased Roadmap）

### Phase 0：工程脚手架、依赖脚本与 Apple Silicon CI
- **目标**：搭建可编译、可测试的 SwiftPM 工程与自动化 CI，确保后续每次迭代都有真实 macOS 编译反馈。
- **交付物**：
  - `Package.swift`（拆分 `DiscCore`、`PlayerEngine`、`MacBluRayPlayerApp` 及 `CLibMPV`/`CLibBluray` systemLibrary 目标）；
  - `scripts/setup-deps.sh`（检测 Apple Silicon Homebrew，安装 `mpv`、`libbluray`、`libdvdnav`、`libdvdcss`、`libaacs`、`libbdplus`、`ffmpeg`、`pkg-config`）；
  - `scripts/build-app.sh`（生成可双击运行的 `build/MacBluRayPlayer.app`）；
  - `.github/workflows/ci.yml`（在 `macos-15` / `macos-14` runner 上自动编译与运行 `swift test`）。
- **验收标准**：GitHub Actions CI 绿灯；本机 Mac 运行 `./scripts/setup-deps.sh && ./scripts/build-app.sh` 可成功启动空壳原生窗口。

### Phase 1：核心原生播放器 MVP（光驱识别 + 蓝光/DVD/ISO 播放）
- **目标**：实现干净好用的日常播放体验（无加密蓝光、普通 DVD、BDMV 文件夹、VIDEO_TS、ISO）。
- **交付物**：
  - `OpticalDriveMonitor`：插盘自动弹窗/刷新首页，显示光驱型号、盘片卷标、盘片类型与安全退盘；
  - `BDMTParser` + `DiscInspector`：解析日版蓝光 `bdmt_jpn.xml` 标题与封面图，读取 `libbluray` Title 列表，按时长自动区分「正片/剧集」与「特典」；
  - `MPVEngine` + `MPVVideoView`：嵌入原生视频层，启用 `VideoToolbox` 硬件解码；
  - 播放器 HUD：进度条 + 章节标记点、标题/集数切换、多音轨切换、PGS/VobSub 字幕切换、外挂 `.ass`/`.srt` 拖放与 ±ms 偏移微调、去隔行（Auto / BWDIF / Off）快捷键与按钮。
- **验收标准**：插入 DVD 或打开本地 `BDMV`/`ISO` 可一键识别标题并流畅播放、切音轨/字幕/章节无卡顿。

### Phase 2：解密环境诊断向导（商业日版 BD、日版 2 区 DVD 与 4K UHD 准备）
- **目标**：彻底解决 macOS 商业正版蓝光与 DVD 解密配置困难的痛点。
- **交付物**：
  - `EnvironmentDoctor` 检测面板，逐项展示绿/黄/红状态：
    - `libdvdcss` (arm64) — DVD CSS 与 2 区支持；
    - `libaacs` / `libbdplus` (arm64) + `KEYDB.cfg` 状态与导入入口；
    - `MakeMKV` (`libmmbd.dylib` arm64) 自动检测与应用内桥接开关；
    - 光驱型号、固件版本与 **LibreDrive (4K UHD)** 兼容状态检测；
    - 蓝光软区码设置（默认 `A` 区 — 日本/北美/港台韩）。
  - 针对常见报错（AACS 密钥缺失、Bus Encryption、固件不支持 UHD）给出可读的中文原因说明与解决步骤。
- **验收标准**：插入日版正版蓝光与 2 区 DVD 时，向导可清晰识别环境是否就绪，配置后可直接播放商业正版盘。

### Phase 3：4K UHD HDR 调优与日常体验打磨
- **目标**：让 4K UHD 观影和追番体验达到主力播放器水准。
- **交付物**：
  - 针对 Apple Liquid Retina / XDR 屏幕优化 `mpv` HDR10 / Dolby Vision 色调映射参数（支持在 HDR 直通与 SDR Tone-Mapping 间切换）；
  - `DiscBookmarkStore`：基于光盘唯一指纹（Disc ID / Volume UUID）自动记录上次观看的标题、时间点、音轨、字幕与延迟偏移；
  - 系统集成：macOS 媒体键、Now Playing、全屏防休眠（`IOPMAssertion`）、窗口置顶、自定义快捷键与播放统计 OSD（码率、编码、帧率、是否硬件解码）。

### Phase 4：蓝光交互菜单（HDMV & BD-J）
- **目标**：补齐完整原盘菜单体验（如日版演唱会菜单、隐藏彩蛋、设定集图库）。
- **交付物**：
  - JRE / JDK (`arm64`) 检测与 `JAVA_HOME` / `LIBBLURAY_CP` 绑定（Environment Doctor 新增 BD-J 状态项）；
  - 实现 `MenuPlaybackEngine`（基于 `VLCKit` 或独立 `libbluray` 菜单叠加层，在进入 Phase 4 前做一次小规模技术 PoC 选定最稳定方案）；
  - 播放器顶部一键切换「标题模式 / 菜单模式」，支持鼠标点击与方向键/回车导航。

### Phase 5：翻录（Ripping）与刻录（Burning）套件
- **目标**：充分利用蓝光刻录机的全部硬件能力。
- **交付物**：
  - **翻录工作台**：
    - 勾选标题/集数、音轨与字幕，无损 Remux 输出 `.mkv`（优先调用 `makemkvcon` 处理加密盘，无加密盘可用 `ffmpeg`）；
    - 整盘备份（Decrypted BDMV 文件夹）；
    - 可选 Apple `VideoToolbox` HEVC/H.264 硬件压缩转码预设（如 iPad / 收藏档位）。
  - **刻录工作台**：
    - 基于 macOS `DiscRecording.framework` 识别空白 BD-R / BD-RE / DVD±R 介质容量与支持倍速；
    - 支持将文件夹、`BDMV` / `VIDEO_TS` 或 `.iso` 镜像以 UDF 2.50/2.60（兼容蓝光影碟机）刻录到光盘，带进度条、刻录校验与 BD-RE/DVD-RW 擦除功能。

---

## 5. 需要提前确认的现实限制与注意事项

1. **4K UHD 蓝光光驱固件**：4K UHD 商业盘采用 AACS 2.0/2.1，能否在 Mac 上读取取决于你买的日本光驱型号与固件是否支持 **LibreDrive**（例如 Pioneer 2022 年底之后的新固件默认封锁了 LibreDrive；普通 1080p 蓝光和 DVD 不受此限制）。Phase 2 的 Environment Doctor 会帮你直接检测出你手上这台光驱的具体状态。
2. **非 Mac App Store 分发**：因为需要访问底层光驱设备、调用 Homebrew/MakeMKV 动态库和本地工具，应用将以**非沙盒原生 `.app`** 形式编译运行（在你自己 Mac 上直接运行或自签名即可）。
3. **开发与测试分工**：我在云端编写代码并借助 GitHub Actions Apple Silicon runner 保证每次编译与单元测试通过；插真实光驱播日版碟和刻盘环节，需要你在 Mac 上拉取代码跑一次构建脚本来实测并反馈日志。
