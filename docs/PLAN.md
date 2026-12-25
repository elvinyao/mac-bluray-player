# mac-bluray-player 架构设计与开发计划（v2 — 经 Swarm 开源项目交叉评审修订）

> 目标平台：**Apple Silicon (`arm64`) macOS 15.0+（Sequoia / Tahoe 推荐；SwiftPM 兼容 macOS 14+）**
> 技术栈：**Swift + SwiftUI + AppKit + `libmpv 0.42+` + `libbluray 1.5+` + `libdvdnav` + `mkvmerge` + `DiscRecording`**
> 开源协议：**`GPL-3.0-or-later`**（与 IINA 一致，适配 GPL 许可的 `mpv` / `ffmpeg` / `libdvd*`）

---

## 1. 需求与场景分析

本软件聚焦在 Apple Silicon Mac 上连接 USB 蓝光/DVD 刻录机（常见日版 Pioneer、Buffalo、Logitec、I-O DATA 等机型）的完整闭环：

1. **商业正版蓝光（日版动画 / 演唱会 / 电影）**：
   - 多集拼盘结构（常见单盘 3–6 集 + 72 分钟 Play All 连播 + NCOP/NCED/特典，电影盘还可能有 ScreenPass 播放列表混淆），需基于 Clip 段关系而非单纯时长进行智能归类；
   - 演唱会与早期动画常见 `1080i` 隔行扫描，需要区分 **60p Bob（演唱会）** 与 **24p IVTC 反交错（动画）**；
   - 日版原盘外挂中/英文字幕（`.ass`/`.srt`）是高频场景，需支持拖放、编码自动检测（`Shift-JIS`/`GBK`/`UTF-8`）、帧率匹配与毫秒级时间轴偏移；
   - 商业盘普遍带 AACS 1.x（含 Bus Encryption / 高版本 MKB）或 BD+ 加密，需要无侵入且可诊断的本地解密桥接方案。
2. **商业正版 DVD（含日版 2 区）与自刻盘 / BDMV / ISO**：
   - 借助 `libdvdcss` 支持大多数光驱上的跨区播放（避免消耗硬件 RPC-2 的 5 次区码机会），同时明确识别并提示**严格固件锁区光驱**（尤其是部分 Matshita/Panasonic 机芯）的硬件限制；
   - 支持 `480i` NTSC 去隔行 / IVTC，以及本地 `BDMV` 文件夹、`VIDEO_TS` 文件夹与 `.iso` 镜像直接播放。
3. **4K UHD 蓝光**：
   - **明确技术前提**：`libaacs` + `KEYDB.cfg` **仅支持 AACS 1.x**，无法解 4K UHD（AACS 2.0/2.1）；4K UHD 播放**严格依赖 LibreDrive 兼容光驱 + MakeMKV（`libmmbd_new`）**；
   - 10-bit HEVC 硬件解码（VideoToolbox）+ `vo=gpu-next` / MoltenVK 下的 HDR10 / Dolby Vision Profile 7 FEL 渲染与 Apple XDR 屏幕色调映射。
4. **蓝光交互菜单（HDMV & BD-J）**：
   - 默认提供最稳健的**标题模式（Title Mode：`bd://mpls/<playlist_id>`）**；
   - 提供可选的**交互菜单模式（Menu Mode：`bd://menu`）**，基于 **`mpv 0.42.0+` 原生菜单能力**支持 DVD、HDMV 与 BD-J Java 菜单，无需额外引入 `VLCKit`。
5. **翻录（Ripping）与刻录（Burning）**：
   - **翻录**：`makemkvcon`（解密/整盘备份/提取）+ `mkvmerge`（无损 MPLS → MKV 封装与精准音轨/字幕筛选）+ `ffmpeg`（可选 Apple VideoToolbox HEVC/H.264 转码）；
   - **刻录**：两阶段制盘 → 刻录（`/sbin/newfs_udf -r 2.50` 制作蓝光 UDF 2.50 镜像、`hdiutil makehybrid -udf-version 1.02` 制作 DVD-Video 镜像，再由 `DiscRecording.framework` / `drutil` 完成物理刻录、校验与 BD-RE/DVD-RW 擦除）。

---

## 2. 总体架构设计

```mermaid
flowchart TB
    subgraph UI["SwiftUI + AppKit 原生界面层"]
        Home["光驱/碟片库首页<br/>Disc Browser & Cover Art"]
        PlayerUI["播放器窗口<br/>HUD / 选集 / 字幕 / 菜单切换"]
        DoctorUI["解密环境诊断<br/>Environment Doctor"]
        ToolsUI["翻录与刻录工作台<br/>Ripper & Burner"]
    end

    subgraph Core["Swift 核心业务层 (DiscCore)"]
        Coord["DriveSessionCoordinator (Actor)<br/>独占租约: play / rip / burn"]
        DiscMon["OpticalDriveMonitor<br/>DiskArbitration + IOKit (过滤虚拟镜像)"]
        Meta["DiscInspector & BDMTParser<br/>Clip 图分析 + bdmt 降级链"]
        EnvMgr["EnvironmentDoctor & Bridge<br/>LIBAACS_PATH / libmmbd_new / JDK 11-17"]
        Bookmarks["DiscBookmarkStore<br/>AACS disc_id / BDMV-IFO 哈希"]
    end

    subgraph Engines["播放与工具引擎层"]
        MPV["MPVEngine (libmpv 0.42+)<br/>Title Mode (bd://mpls/id) + Menu Mode (bd://menu)<br/>VideoToolbox / gpu-next MoltenVK / BWDIF & IVTC"]
        RipMgr["RipJobManager (DiscTools)<br/>makemkvcon + mkvmerge + ffmpeg VT"]
        BurnMgr["BurnJobManager (DiscTools)<br/>newfs_udf 2.50 / hdiutil 1.02 + DiscRecording / drutil"]
    end

    subgraph Native["底层 C 库与系统框架 (arm64)"]
        NativeLibs["libmpv 0.42+ / libbluray 1.5+ (含 BD-J jars)<br/>libdvdnav / libdvdread / libdvdcss"]
        SysFW["macOS Frameworks<br/>DiskArbitration / IOKit / DiscRecording"]
    end

    UI --> Core
    UI --> Engines
    Coord --> DiscMon
    Coord --> MPV
    Coord --> RipMgr
    Coord --> BurnMgr
    DiscMon --> SysFW
    Meta --> NativeLibs
    MPV --> NativeLibs
    BurnMgr --> SysFW
```

### 关键技术决策（经上游源码核验）

#### 2.1 统一 `libmpv 0.42+` 引擎（放弃 `VLCKit`）与两阶段构建路径
- **为什么放弃 `VLCKit`**：`mpv 0.42.0`（2026 年 11 月发布）已原生支持 **DVD-Video、Blu-ray HDMV 与 BD-J 交互菜单**（`--disc-menu=yes`、`bd://menu`、`discnav` 鼠标与按键指令）、直接播放 `.iso` 及 `gpu-next` 下的 **Dolby Vision Profile 7 FEL**。官方 `VLCKit` 不仅默认 `--disable-bluray`、XCFramework 解压高达 ~1 GB，且底层依然依赖同一套 `libbluray` + JVM。因此我们保留 `PlaybackEngine` 协议抽象，将 Title Mode 与 Menu Mode 全部统一在 `libmpv 0.42+` 上；同时因为 `mpv#18481` 在菜单切章节时存在外挂 ASS 字幕偏移问题，默认使用 **`bd://mpls/<playlist_id>` Title Mode**，并提供「菜单 ↔ 标题」一键回退。
- **为什么需要定制 `libmpv` 构建（两阶段递进）**：
  - 核查 Homebrew `mpv`（`0.42.0_1`）：内置了 `libbluray 1.5.0`、`libplacebo`、`molten-vk` 和 `-Dlibmpv=true`，但**未开启 `libdvdnav`/`libdvdread`**；上游 `libmpv` 在 macOS 上也不支持用 `wid` 嵌入 `vo=gpu-next`（`mpv#15543` / `#13608`）；Homebrew `libbluray` 也未用 Java/Ant 编译，缺失 BD-J `.jar`。
  - **Phase 0（快速起步）**：直接使用 Homebrew `mpv 0.42.0` + `vo=libmpv`（`CAOpenGLLayer`）跑通 SwiftPM 编译、`DiscCore` 单元测试与 Apple Silicon CI。
  - **Phase 1 → 3/4（完整能力）**：提供可复现的 `scripts/build-deps.sh`（CI 缓存，参考 `MPVKit` / `getmydia/libmpv-darwin-build` / `iina/homebrew-mpv-iina`），编译并打包 `arm64` 库栈：
    1. `-Ddvdnav=enabled`（完整支持 `dvd://` 与 `libdvdcss`）；
    2. `NSView`/`CAMetalLayer` `wid` 补丁，启用 `vo=gpu-next` + `moltenvk` 实现真正 Metal/XDR HDR 与 DV Profile 7 FEL（保留 `CAOpenGLLayer` 作为安全回退）；
    3. 使用 arm64 JDK 17 + Ant 构建含 `libbluray-j2se-*.jar` + `libbluray-awt-j2se-*.jar` 的 `libbluray 1.5.1+`。

#### 2.2 动态库与解密环境的正确桥接机制（避开 macOS `dyld` / `libbluray` 陷阱）
核查 `libbluray` 源码（`aacs.c`、`bdplus.c`、`dl_posix.c`）与 Apple `dyld` 机制后，原计划的「`~/Library/Application Support/.../lib/` 软链 + `DYLD_LIBRARY_PATH`」不可行（`dl_posix.c` 不搜索该路径，Swift 运行期 `setenv("DYLD_LIBRARY_PATH")` 被 `dyld` 忽略，且 SIP/Hardened Runtime 会剥离 `DYLD_*`）。

**正确方案**：
1. **利用 `libbluray` 原生环境变量**：在首次调用 `bd_open()` 或初始化 `libmpv` 前，通过进程内 `setenv` 写入 **`LIBAACS_PATH`** 与 **`LIBBDPLUS_PATH`**，且**严格省略 `.dylib` 后缀**（`dl_posix.c` 在 Darwin 上会无条件拼接 `".dylib"`，带后缀会变成 `.dylib.dylib` 导致加载失败）：
   - **MakeMKV 模式（日版商业 BD 推荐，4K UHD 必需）**：
     - `LIBAACS_PATH=/Applications/MakeMKV.app/Contents/lib/libmmbd_new`
     - `LIBBDPLUS_PATH=/Applications/MakeMKV.app/Contents/lib/libmmbd_new`
     - 注意：MakeMKV 自 v1.15 起实际文件名为 **`libmmbd_new.dylib`**（非 `libmmbd.dylib`），且 `MakeMKV.app` 必须位于 `/Applications/` 根目录。
   - **开源 AACS 模式（AACS 1.x）**：
     - `LIBAACS_PATH=/opt/homebrew/lib/libaacs`（校验版本 **`>= 0.12.0`**，包含修复 macOS 光驱 `AACS MMC Failure` 的 Darwin CDB 补丁 MR !19，并支持 `AACS_HOME`）
     - 搭配 `~/Library/Preferences/aacs/KEYDB.cfg`（提示用户：`libbdplus` 已停止维护，对 BD+ Gen 11+ 无效）。
2. **`libdvdcss` 链接**：`libdvdread` 不识别 `LIBAACS_PATH`，直接将 `libdvdcss.2.dylib` 通过 `@rpath` 随应用链接/打包。
3. **权限与签名**：
   - `Info.plist` 声明 **`NSRemovableVolumesUsageDescription`**，避免 macOS 14/15+ TCC 静默拒绝读取 `/Volumes/*`；
   - 蓝光统一向 `libbluray`/`mpv` 传入已挂载路径 **`/Volumes/<Name>`**（`libaacs` 内部通过 IOKit `IOBDServices` 通信，避免与原始设备竞争）；DVD `libdvdcss` 使用原始 `/dev/rdiskN`；
   - 如启用 Hardened Runtime（用于公证分发），必须声明 **`com.apple.security.cs.disable-library-validation`** 才能 `dlopen` 用户本机的 `libmmbd_new.dylib` 或 Homebrew 动态库；
   - `scripts/build-app.sh` 打包时清理所有悬空外部 `LC_RPATH`（规避 `iina#5416` 类签名拒绝），并对内嵌 dylib 执行自底向上 `codesign -f -s -`。

#### 2.3 光驱独占调度、翻录与 UDF 2.50 刻录
- **光驱独占（`DriveSessionCoordinator`）**：单个 USB 蓝光机无法同时被 `libbluray`/`mpv`、`makemkvcon` 与 `DRBurn` 打开。引入 Swift `actor` 统一管理 `.idle` / `.inspecting` / `.playing` / `.ripping` / `.burning` 租约，切入翻录或刻录前自动停止播放、关闭 `libbluray` 句柄并 `DADiskUnmount`；同时在 `OpticalDriveMonitor` 中过滤 `IOHDIXHDDrive` 虚拟磁盘镜像，避免刻录制盘时误触发插盘。
- **翻录分工**：标准 Homebrew `ffmpeg` 未开启 `libbluray`，且 FFmpeg `bluray:` 协议会丢失章节与字幕/语言元数据。改为：
  - `makemkvcon -r --progress=-same --minlength=0`（防止默认 120s 跳过 90s 日版动画 NCOP/NCED；目标目录动态新建；解析 `MSG:` 识别 Beta Key 过期；加 watchdog 防止部分 USB 盒 `SDF auto` 挂死）负责解密/整盘备份/提取；
  - `mkvmerge`（`mkvtoolnix`）负责无损 MPLS → MKV 封装与精准音轨/字幕筛选；
  - `ffmpeg` 仅负责可选的 `hevc_videotoolbox` / `h264_videotoolbox` 硬件转码。
- **两阶段刻录**：`xorriso` **不支持任何版本的 UDF**，`hdiutil makehybrid` 最高仅支持 UDF 1.50（实体蓝光机严格要求 **UDF 2.50**）。改为：
  - **制盘**：BDMV / 蓝光数据盘通过 `diskutil image create blank` + macOS 原生 **`/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file`** 生成 UDF 2.50 镜像（`-nobrowse` 挂载、`COPYFILE_DISABLE=1` 复制，卸载前清除 `.DS_Store`/`._*`/`.Spotlight-V100`/`.fseventsd`，保留 `OpenBDAuth` 等纯用户态 UDF 2.50 工具作备选）；DVD-Video 用 `hdiutil makehybrid -udf -udf-version 1.02 -iso`；
  - **刻录/校验/擦除**：通过 `DiscRecording.framework`（`DRDevice`/`DRBurn`/`DRErase`）或 `drutil` 烧录原始 `.iso` 并校验。

#### 2.4 持续集成（Apple Silicon GitHub Actions）
- GitHub Actions `macos-14` 已于 2026 年 11 月退役，且 Homebrew `mpv`/`ffmpeg` 预编译 bottle 面向 macOS 15 (`sequoia`) / macOS 26 (`tahoe`)。
- `.github/workflows/ci.yml` 运行在 **`macos-15`**（可选矩阵 `macos-26`）上，安装 Homebrew 依赖，执行 `swift build`、`swift test` 并验证 `scripts/build-app.sh` 产物与 `otool -L`/`-l`、`codesign --verify`。

---

## 3. 代码目录结构

```text
mac-bluray-player/
├── Package.swift                       # SwiftPM 多模块定义 (macOS 14+ target, arm64)
├── LICENSE                             # GPL-3.0-or-later
├── README.md
├── docs/
│   └── PLAN.md                         # 本规划文档 (v2)
├── scripts/
│   ├── setup-deps.sh                   # 检查/安装 Homebrew arm64 依赖 (mpv, libbluray, libaacs, mkvtoolnix 等)
│   ├── build-app.sh                    # 构建 MacBluRayPlayer.app、清理 LC_RPATH、自底向上 codesign
│   └── build-deps.sh                   # (Phase 1/3) 定制编译 libmpv (dvdnav + Metal wid) 与 libbluray (BD-J jars)
├── .github/
│   └── workflows/
│       └── ci.yml                      # Apple Silicon macOS (macos-15) 自动编译、单测与打包验证
├── Sources/
│   ├── CLibMPV/                        # libmpv C modulemap + shim header
│   ├── CLibBluray/                     # libbluray C modulemap + shim header
│   ├── DiscCore/                       # 纯逻辑、系统框架与环境诊断（高单测覆盖）
│   │   ├── Models/                     # OpticalDrive, DiscInfo, TitleItem, DiagnosticItem
│   │   ├── DriveSessionCoordinator.swift # 独占光驱租约调度器 (Actor)
│   │   ├── OpticalDriveMonitor.swift   # DiskArbitration + IOKit 光驱监听 (过滤 IOHDIXHDDrive)
│   │   ├── DiscInspector.swift         # libbluray Clip 图去重、Play-All/分集归类、ScreenPass 检测
│   │   ├── BDMTParser.swift            # bdmt_jpn.xml -> bdmt_eng.xml -> bd_get_meta -> UDF 卷标
│   │   ├── EnvironmentDoctor.swift     # arm64/版本校验、LIBAACS_PATH、MakeMKV/LibreDrive/JDK 11-17/RPC-2
│   │   └── DiscBookmarkStore.swift     # AACS disc_id / BDMV-IFO 哈希书签持久化
│   ├── PlayerEngine/                   # 播放引擎协议与 libmpv 0.42+ 实现
│   │   ├── PlaybackEngine.swift        # 统一播放协议（Title Mode / Menu Mode）
│   │   ├── MPVEngine.swift             # libmpv 封装、VideoToolbox(-copy)、HDR/XDR、BWDIF/IVTC、discnav
│   │   └── MPVVideoView.swift          # NSViewRepresentable (CAMetalLayer gpu-next + CAOpenGLLayer 回退)
│   ├── DiscTools/                      # Phase 5 翻录与刻录模块
│   │   ├── RipJobManager.swift         # makemkvcon (-r --minlength=0) + mkvmerge + ffmpeg VT
│   │   └── BurnJobManager.swift        # newfs_udf 2.50 / hdiutil 1.02 + DiscRecording / drutil
│   └── MacBluRayPlayerApp/             # SwiftUI 桌面主应用
│       ├── MacBluRayPlayerApp.swift
│       ├── Views/
│       │   ├── LibraryHomeView.swift   # 插盘首页、碟片卡片、选集/特典列表
│       │   ├── PlayerWindowView.swift  # 播放器主窗口、悬浮 HUD、菜单/标题模式切换
│       │   ├── TrackPopoverView.swift  # 音轨、PGS/ASS HDR 峰值、外挂字幕编码/偏移、4 档去隔行
│       │   ├── DoctorView.swift        # 环境诊断与一键配置向导
│       │   └── ToolsView.swift         # 翻录与刻录工作台
│       └── Resources/
│           └── Info.plist              # 含 NSRemovableVolumesUsageDescription
└── Tests/
    └── DiscCoreTests/                  # BDMT XML 解析、Clip 去重与分集、LIBAACS_PATH 规则、书签哈希单测
```

---

## 4. 分阶段开发里程碑（Phased Roadmap）

### Phase 0：工程脚手架、依赖脚本与 Apple Silicon CI
- **交付物**：
  - `LICENSE`（GPL-3.0-or-later）、`Package.swift`（`DiscCore`、`PlayerEngine`、`DiscTools`、`MacBluRayPlayerApp`、`CLibMPV`、`CLibBluray`）；
  - `Info.plist`（含 `NSRemovableVolumesUsageDescription`）与核心模型/契约（`DriveSessionCoordinator`、`BDMTParser`、`EnvironmentDoctor` 基础结构 + `DiscCoreTests` 单元测试）；
  - `scripts/setup-deps.sh`（配置 Apple Silicon Homebrew 依赖，提示 `PKG_CONFIG_PATH` 与 Xcode 集成方式）与 `scripts/build-app.sh`（构建 `.app`、`otool` 检查与自底向上 `codesign -f -s -`）；
  - `.github/workflows/ci.yml`（在 `macos-15` 上安装 Homebrew 依赖，运行 `swift build`、`swift test` 与 `build-app.sh` 验签）。
- **验收标准**：GitHub Actions `macos-15` CI 全绿；本地 Mac 可一键构建启动原生主窗口。

### Phase 1：核心原生播放器 MVP（光驱识别 + 蓝光/DVD/ISO 播放）
- **交付物**：
  - `OpticalDriveMonitor` + `DriveSessionCoordinator`：插盘自动刷新、过滤虚拟镜像（`IOHDIXHDDrive`）、安全退盘；
  - `DiscInspector` + `BDMTParser`：按 `bdmt_jpn.xml` → `bdmt_eng.xml` → `bd_get_meta()` → UDF 卷标提取标题与封面；基于 `BLURAY_TITLE_INFO.clips` 做去重、自动区分「全集连播 Play All」/「单集」/「特典」并检测 ScreenPass 混淆盘；
  - `MPVEngine` + `MPVVideoView`：一律通过 **`bd://mpls/<playlist_id>`**、DVD、`VIDEO_TS`、`.iso` 打开；检测到 `video-params/interlaced` 或启用去隔行/IVTC 时自动切换 **`videotoolbox-copy`**，提供 4 档模式（`Off` / `Auto BWDIF` / `Bob 60p 演唱会` / `IVTC 24p 动画`）；支持 PGS 字幕与外挂 `.ass`/`.srt` 拖放（`--sub-codepage=auto`、`--sub-fps`、±ms 偏移）；
  - 引入可复现的 `scripts/build-deps.sh` 编译启用 `-Ddvdnav=enabled`（补齐 DVD）与 `CAMetalLayer` `wid` 补丁的定制 `libmpv`。
- **验收标准**：插入 DVD 或打开本地 `BDMV`/`ISO` 可精准列出剧集、流畅硬解播放、正常去隔行并切换音轨/字幕/章节。

### Phase 2：解密环境诊断向导（商业日版 BD、日版 2 区 DVD 与 4K UHD）
- **交付物**：
  - 进程内 `LIBAACS_PATH` / `LIBBDPLUS_PATH`（**不带 `.dylib`**）动态切换桥接：默认优先 MakeMKV（`/Applications/MakeMKV.app/Contents/lib/libmmbd_new`），备选 Homebrew `libaacs >= 0.12.0` + `KEYDB.cfg`；
  - `EnvironmentDoctor` 面板：
    - 校验 `libmmbd_new.dylib`、`libaacs.dylib`（`>= 0.12.0`）、`libdvdcss.2.dylib` 的 `arm64` Mach-O slice；
    - 运行带超时（10–15s）的 `makemkvcon -r info list` 解析 MakeMKV Beta Key/授权是否过期、光驱真实 SCSI 内芯型号/固件版本（穿透 Buffalo/Logitec/I-O DATA 外壳）及 **LibreDrive (4K UHD)** 状态；
    - 通过 IOKit 检查 DVD RPC-2 区码与剩余次数，识别 Matshita/Panasonic 严格锁区机芯并提示关闭系统 `DVD Player.app` 自动启动；
    - 检查 TCC 移动卷权限与蓝光软区码（默认 `A` 区）；首次 MakeMKV 解密握手期间展示明确加载提示。
- **验收标准**：插入日版正版蓝光与 2 区 DVD 时，向导准确报告就绪/缺失项，配置就绪后可直接播放商业正版盘。

### Phase 3：4K UHD HDR/XDR 调优与日常体验打磨
- **交付物**：
  - 启用 `vo=gpu-next` + MoltenVK `CAMetalLayer` 渲染（支持 Dolby Vision Profile 7 FEL）：仅在 PQ/HLG 片源启用 `--target-colorspace-hint`（SDR 关闭避免 2.4 gamma 暗部死黑）、在主线程提交 `wantsExtendedDynamicRangeContent` 确保 XDR 峰值亮度生效、`MPVBUNDLE=true` 防止 Dock 劫持、`--screenshot-sw=yes` 保证 HDR 截图正常；
  - 在 `TrackPopoverView` 暴露 `--image-subs-hdr-peak` / `--sub-hdr-peak` 滑块，解决 HDR 下 PGS 图形字幕过亮刺眼问题；
  - `DiscBookmarkStore`：基于 AACS `disc_id` 或 `BDMV/index.bdmv`+`MovieObject.bdmv`+播放列表表哈希（DVD 用 `VIDEO_TS.IFO`+`VTS_01_0.IFO` 哈希）记忆进度、音轨与字幕偏移；
  - 系统集成：媒体键、`MPRemoteCommandCenter`、全屏防休眠（`IOPMAssertion`）、画中画/置顶与播放统计 OSD。

### Phase 4：蓝光交互菜单（HDMV & BD-J — 统一基于 `libmpv 0.42+`）
- **交付物**：
  - 在定制构建脚本中用 arm64 JDK 17 + Ant 编译并随包携带 `libbluray-j2se-*.jar` 与 `libbluray-awt-j2se-*.jar`，注入 `LIBBLURAY_CP`；
  - `EnvironmentDoctor` 新增 **BD-J Java 检测**：验证本机存在 **arm64 JDK 11 或 17 LTS**，明确拦截/警告 **Java 24+**（因移除 `SecurityManager` 导致 BD-J 运行失败）；
  - `MPVEngine` 接入 `bd://menu` + `--disc-menu=yes` + `discnav` 鼠标与方向键/回车指令，播放器顶栏一键切换「标题模式 ↔ 菜单模式」；当用户在菜单模式下加载外挂 ASS 字幕或遇到 BD-J 卡顿时，提供一键切回当前 MPLS 的标题模式。

### Phase 5：翻录（Ripping）与刻录（Burning）套件
- **交付物**（统一受 `DriveSessionCoordinator` 独占租约保护）：
  - **翻录工作台**：
    - `makemkvcon -r --progress=-same --minlength=0`（支持整盘解密备份到新建目录及标题提取，带超时 watchdog 与 Beta Key 过期捕获）；
    - `mkvmerge`（`mkvtoolnix`）完成无损 MPLS → MKV 封装与精准按音轨/字幕 ID 筛选（完整保留章节、PGS 与次时代音轨）；
    - `ffmpeg` 提供可选 Apple `VideoToolbox`（`hevc_videotoolbox` / `h264_videotoolbox`）硬件压缩转码队列。
  - **刻录工作台**：
    - **制盘**：BDMV / 蓝光数据盘使用 `diskutil image create blank` + `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` + `COPYFILE_DISABLE=1`（卸载前清除 macOS 隐藏元数据）；DVD-Video 使用 `hdiutil makehybrid -udf -udf-version 1.02 -iso`；已有 `.iso` 直接透传；
    - **物理刻录**：通过 `DiscRecording.framework`（`DRDevice` / `DRBurn` / `DRErase`）或 `drutil` 完成刻录、倍速选择、刻录校验与 BD-RE/DVD-RW 擦除，并提供实体蓝光机 UDF 2.50 兼容性校验指引。

---

## 5. 现实限制与提前说明

1. **4K UHD 光驱固件现状（2025–2026）**：Pioneer 已于 2025 年停产光驱；MakeMKV 在 **2025 年 11 月 `SDF.bin` 更新**中已直接解锁绝大多数 2022 年底后固件的**原生 UHD Pioneer 机型**（如 `BDR-XD08U`/`X13U`），但非 UHD 机型（如普通日版 `BDR-XD08`）以及 Buffalo/Logitec/I-O DATA 贴牌的 LG 内芯仍取决于固件型号或跨刷。Phase 2 的 Environment Doctor 会直接读取你这台光驱的真实内芯与 LibreDrive 状态。
2. **MakeMKV 授权说明**：4K UHD 与最新日版商业蓝光依赖 MakeMKV 的 `libmmbd_new`；MakeMKV 在测试期内每 1–2 个月需更新免费 Beta Key（永久个人授权约 US\$80），应用会在检测到期时给出清晰提醒。
3. **非 Mac App Store 分发**：因需要访问底层光驱、加载用户本机 `libmmbd_new`/Homebrew 动态库并调用外部工具，应用以非沙盒原生 `.app` 形态分发与自签名运行。
4. **云端 CI 与本地实测分工**：所有 Swift 代码、C 桥接、单元测试与 `.app` 组装都由 GitHub Actions Apple Silicon `macos-15` runner 持续验证；实体 USB 光驱、商业日版碟、4K UHD 与物理刻录在你的 Mac 上实测。
