# mac-bluray-player 架构设计与开发计划（v2 — 经 Swarm 开源项目交叉评审修订）

> 目标平台：**Apple Silicon (`arm64`) macOS 15.0+（Sequoia / Tahoe；`Package.swift`、`Info.plist` 与 `build-deps.sh` 统一对齐 macOS 15.0）**
> 技术栈：**Swift + SwiftUI + AppKit + `libmpv 0.42+` + `libbluray` + `libdvdnav` + `mkvmerge` + `hdiutil`/`newfs_udf`/`drutil`**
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
   - 借助 `libdvdcss` 支持大多数光驱上的跨区播放（避免消耗硬件 RPC-2 的 5 次区码机会），同时基于设备型号启发式识别并提示**严格固件锁区光驱**（尤其是部分 Matshita/Panasonic 机芯）的硬件限制；
   - 支持 `480i` NTSC 去隔行 / IVTC，以及本地 `BDMV` 文件夹、`VIDEO_TS` 文件夹与 `.iso` 镜像直接播放。
3. **4K UHD 蓝光**：
   - **明确技术前提**：`libaacs` + `KEYDB.cfg` **仅支持 AACS 1.x**，无法解 4K UHD（AACS 2.0/2.1）；4K UHD 播放**严格依赖 LibreDrive 兼容光驱 + MakeMKV（`libmmbd_new`）**；
   - 当前实现采用 10-bit HEVC 硬件解码（零拷贝 VideoToolbox）+ `vo=libmpv` OpenGL (`CAOpenGLLayer`) 色调映射至 SDR 输出；原生 Metal EDR（`vo=gpu-next` + MoltenVK 下的 HDR10 / Dolby Vision Profile 7 FEL 与 Apple XDR 峰值亮度）列为后续渲染器里程碑。
4. **蓝光交互菜单（HDMV & BD-J）**：
   - 默认提供最稳健的**标题模式（Title Mode：`bd://mpls/<playlist_id>`）**；
   - 提供可选的**交互菜单模式（Menu Mode：`bd://menu`）**，基于 **`mpv 0.42.0+` 原生菜单能力**支持 DVD、HDMV 与 BD-J Java 菜单，无需额外引入 `VLCKit`。
5. **翻录（Ripping）与刻录（Burning）**：
   - **翻录**：`makemkvcon`（解密/整盘备份/提取）+ `mkvmerge`（无损 MPLS → MKV 封装与精准音轨/字幕筛选）+ `ffmpeg`（可选 Apple VideoToolbox HEVC/H.264 转码，含原生 iPad 兼容 `.mp4` 预设）；
   - **刻录**：两阶段制盘 → 刻录（`hdiutil create -type UDIF -layout NONE` + `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` + `hdiutil attach -nobrowse -mountpoint` 制作蓝光 UDF 2.50 镜像、`hdiutil makehybrid -udf-version 1.02` 制作 DVD-Video 镜像，再由 `drutil` 完成物理刻录、校验与 BD-RE/DVD-RW 擦除）。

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
        DiscMon["OpticalDriveMonitor<br/>DiskArbitration (过滤虚拟镜像)"]
        Meta["DiscInspector & BDMTParser<br/>Clip 图分析 + bdmt 降级链"]
        EnvMgr["EnvironmentDoctor & Bridge<br/>LIBAACS_PATH / libmmbd_new / JDK 11-23"]
        Bookmarks["DiscBookmarkStore<br/>AACS disc_id / BDMV-IFO-ISO 哈希"]
    end

    subgraph Engines["播放与工具引擎层"]
        MPV["MPVEngine (libmpv 0.42+)<br/>Title Mode (bd://mpls/id) + Menu Mode (bd://menu)<br/>VideoToolbox / vo=libmpv OpenGL / BWDIF & IVTC"]
        RipMgr["RipJobManager (DiscTools)<br/>makemkvcon + mkvmerge + ffmpeg VT"]
        BurnMgr["BurnJobManager (DiscTools)<br/>hdiutil UDIF + newfs_udf 2.50 / makehybrid 1.02 + drutil"]
    end

    subgraph Native["底层 C 库与系统框架 (arm64)"]
        NativeLibs["libmpv 0.42+ / libbluray (含可选 BD-J jars)<br/>libdvdnav / libdvdread / libdvdcss"]
        SysFW["macOS Frameworks & CLI<br/>DiskArbitration / OpenGL / IOKit / MediaPlayer / hdiutil / drutil"]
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
- **为什么放弃 `VLCKit`**：`mpv 0.42.0` 已原生支持 **DVD-Video、Blu-ray HDMV 与 BD-J 交互菜单**（`--disc-menu=yes`、`bd://menu`、`discnav` 鼠标与按键指令）以及直接播放 `.iso`。官方 `VLCKit` 不仅默认 `--disable-bluray`、XCFramework 解压高达 ~1 GB，且底层依然依赖同一套 `libbluray` + JVM。因此我们保留 `PlaybackEngine` 协议抽象，将 Title Mode 与 Menu Mode 全部统一在 `libmpv 0.42+` 上；同时因为 `mpv#18481` 在菜单切章节时存在外挂 ASS 字幕偏移问题，默认使用 **`bd://mpls/<playlist_id>` Title Mode**，并提供「菜单 ↔ 标题」一键回退。
- **为什么需要定制 `libmpv` 构建（两阶段递进）**：
  - 核查 Homebrew `mpv`（`0.42.0`）：内置了 `libbluray`、`libplacebo`、`molten-vk` 和 `-Dlibmpv=true`，但**未开启 `libdvdnav`/`libdvdread`**；上游 `libmpv` 在 macOS 上也不支持直接用 `wid` 嵌入 `vo=gpu-next`（`mpv#15543` / `#13608`）；Homebrew `libbluray` 也未用 Java/Ant 编译，缺失 BD-J `.jar`。
  - **标准开发/CI 构建**：使用 Homebrew `mpv 0.42+` + `vo=libmpv`（`CAOpenGLLayer`）跑通 SwiftPM 编译、`DiscCore` 单元测试与 Apple Silicon CI。
  - **定制构建（`scripts/build-deps.sh`）**：提供可复现的 `arm64` 构建脚本（对齐 `MACOSX_DEPLOYMENT_TARGET=15.0`）：
    1. `-Ddvdnav=enabled`（完整支持 `dvd://` 与 `libdvdcss`）并开启 `-Dvideotoolbox-gl=enabled` / `-Dvideotoolbox-pl=enabled` / `-Dvulkan=enabled`（`build-app.sh` 同步打包 `libdvdcss.2.dylib` 与 `libMoltenVK.dylib`/`MoltenVK_icd.json`）；
    2. 通过 `--with-bdj` 使用经校验的 arm64 JDK 11–23 + Ant 编译含 `libbluray-j2se-*.jar` + `libbluray-awt-j2se-*.jar` 的 `libbluray`；
    3. **后续渲染器路线图**：待引入真正的 `CAMetalLayer` / `vo=gpu-next` 宿主实现后再开启原生 Metal XDR EDR 与 Dolby Vision Profile 7 FEL 输出（当前 `build-deps.sh` **不**打 `CAMetalLayer` `wid` 补丁，运行期稳定使用 `vo=libmpv` OpenGL `CAOpenGLLayer`）。

#### 2.2 动态库与解密环境的正确桥接机制（避开 macOS `dyld` / `libbluray` 陷阱）
核查 `libbluray` 源码（`aacs.c`、`bdplus.c`、`dl_posix.c`）与 Apple `dyld` 机制后，原计划的「`~/Library/Application Support/.../lib/` 软链 + `DYLD_LIBRARY_PATH`」不可行（`dl_posix.c` 不搜索该路径，Swift 运行期 `setenv("DYLD_LIBRARY_PATH")` 被 `dyld` 忽略，且 SIP/Hardened Runtime 会剥离 `DYLD_*`）。

**正确方案**：
1. **利用 `libbluray` 原生环境变量**：在首次调用 `bd_open()` 或初始化 `libmpv` 前，通过 `@MainActor` 串行化的 `ProcessEnvironmentStore` 写入 **`LIBAACS_PATH`** 与 **`LIBBDPLUS_PATH`**，且**严格省略 `.dylib` 后缀**（`dl_posix.c` 在 Darwin 上会无条件拼接 `".dylib"`，带后缀会变成 `.dylib.dylib` 导致加载失败）：
   - **MakeMKV 模式（日版商业 BD 推荐，4K UHD 必需）**：
     - `LIBAACS_PATH=/Applications/MakeMKV.app/Contents/lib/libmmbd_new`
     - `LIBBDPLUS_PATH=/Applications/MakeMKV.app/Contents/lib/libmmbd_new`
     - 注意：MakeMKV 自 v1.15 起实际文件名为 **`libmmbd_new.dylib`**（非 `libmmbd.dylib`），且 `MakeMKV.app` 必须位于 `/Applications/` 根目录。
   - **开源 AACS 模式（AACS 1.x）**：
     - `LIBAACS_PATH=<BREW_PREFIX>/lib/libaacs`（校验版本 **`>= 0.12.0`**，包含修复 macOS 光驱 `AACS MMC Failure` 的 Darwin CDB 补丁 MR !19，并支持 `AACS_HOME`）
     - 搭配 `~/Library/Preferences/aacs/KEYDB.cfg`（提示用户：`libbdplus` 已停止维护，对 BD+ Gen 11+ 无效）。
2. **`libdvdcss` 打包**：`libdvdread` 通过 `dlopen("libdvdcss.2.dylib")` 动态加载且不识别 `LIBAACS_PATH`，由 `scripts/build-app.sh` 显式打包进 `Contents/Frameworks/libdvdcss.2.dylib`。
3. **权限与签名**：
   - `Info.plist` 声明 **`NSRemovableVolumesUsageDescription`** 与 **`LSMinimumSystemVersion = 15.0`**，避免 macOS 15+ TCC 静默拒绝读取 `/Volumes/*`；
   - 蓝光统一向 `libbluray`/`mpv` 传入已挂载路径 **`/Volumes/<Name>`**（`libaacs` 内部通过 IOKit `IOBDServices` 通信，避免与原始设备竞争）；实体 DVD 传入原始设备 **`/dev/rdiskN`**；
   - `Sources/MacBluRayPlayerApp/Resources/MacBluRayPlayer.entitlements` 声明三项必需权限，由 `scripts/build-app.sh` 在签名时嵌入（非 ad-hoc 签名时自动开启 `--options runtime`）：
     - `com.apple.security.cs.disable-library-validation`（加载用户本机 `libmmbd_new.dylib` / `libaacs.dylib` / `libdvdcss.2.dylib` / `libjvm.dylib`）
     - `com.apple.security.cs.allow-jit`（BD-J 进程内 HotSpot `libjvm.dylib` JIT 编译）
     - `com.apple.security.cs.allow-unsigned-executable-memory`（`libjvm.dylib` 与 `libmpv` LuaJIT 运行时代码生成）
   - `scripts/build-app.sh` 按规范 `realpath` 去重打包所有依赖 Mach-O，清理主程序及 `Contents/Frameworks/` 内**所有** Mach-O 的宿主 `LC_RPATH`（通过自动化 `otool -L` + `otool -l` 门禁验证 0 泄漏），并对所有 Mach-O 执行自底向上 `codesign`。

#### 2.3 光驱独占调度、翻录与 UDF 2.50 刻录
- **光驱独占（`DriveSessionCoordinator`）**：单个 USB 蓝光机无法同时被 `libbluray`/`mpv`、`makemkvcon` 与 `drutil` 打开。引入 Swift `actor` 统一管理 `.idle` / `.inspecting` / `.playing` / `.ripping` / `.burning` 租约，切入翻录、刻录或退盘前自动停止播放、关闭 `libbluray` 句柄并 `DADiskUnmount`；同时在 `OpticalDriveMonitor` 中过滤 `IOHDIXHDDrive` 与 DiskImages2 `Virtual Interface` 虚拟磁盘镜像，避免刻录制盘时误触发插盘。
- **翻录分工**：标准 Homebrew `ffmpeg` 未开启 `libbluray`，且 FFmpeg `bluray:` 协议会丢失章节与字幕/语言元数据。改为：
  - `makemkvcon -r --progress=-same --minlength=0`（防止默认 120s 跳过 90s 日版动画 NCOP/NCED；目标目录动态新建；解析 `MSG:5050` 识别 Beta Key 过期；加 watchdog 防止部分 USB 盒 `SDF auto` 挂死）负责解密/整盘备份/提取；
  - `mkvmerge`（`mkvtoolnix`）负责无损 MPLS → MKV 封装与精准音轨/字幕筛选；
  - `ffmpeg` 仅负责可选的 `hevc_videotoolbox` / `h264_videotoolbox` 硬件转码（禁止 `inputURL == outputURL` 原地覆写，便携/iPad 预设输出原生兼容 `.mp4`）。
- **两阶段刻录**：`xorriso` **不支持任何版本的 UDF**，`hdiutil makehybrid` 最高仅支持 UDF 1.50（实体蓝光机严格要求 **UDF 2.50**）。改为：
  - **制盘**：BDMV / 蓝光数据盘通过 **`hdiutil create -type UDIF -layout NONE`**（不传 `-fs NONE`）+ macOS 原生 **`/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file`** + **`hdiutil attach -nobrowse -mountpoint`** 生成 UDF 2.50 镜像（`COPYFILE_DISABLE=1` 复制，保留根级 `/BDMV/` 结构防止扁平化废盘，卸载前使用 POSIX `opendir`/`readdir` 清除 `.DS_Store`/`._*`/`.Spotlight-V100`/`.fseventsd`）；DVD-Video 用 `hdiutil makehybrid -udf -udf-version 1.02 -iso`；
  - **刻录/校验/擦除**：在弹出明确包含目标光驱与碟片类型的二次确认弹窗后，通过 **`drutil -drive <selector> burn|erase|status`**（`-drive` 必须位于子命令之前，使用厂商/型号或索引选择器，严禁传 BSD `diskN`）完成烧录、校验与 BD-RE/DVD-RW 擦除。

#### 2.4 持续集成（Apple Silicon GitHub Actions）
- GitHub Actions `macos-14` 已退役，且 Homebrew `mpv`/`ffmpeg` 预编译 bottle 面向 macOS 15 (`sequoia`)。
- `.github/workflows/ci.yml`、`.github/workflows/verify-custom-deps.yml` 与 `.github/workflows/weekly-health.yml` 均显式声明 `permissions: { contents: read }`，运行在 **`macos-15`** 上，安装 Homebrew 依赖，执行 `swift build`、`swift test` 并验证 `scripts/build-app.sh` 产物、全量 Mach-O `otool -L`/`otool -l` 零泄漏检查、entitlements 与 `codesign --verify --deep --strict`。

---

## 3. 代码目录结构

```text
mac-bluray-player/
├── Package.swift                       # SwiftPM 多模块定义 (macOS 15.0, arm64)
├── LICENSE                             # GPL-3.0-or-later
├── README.md
├── AGENTS.md                           # 架构硬约束与踩坑沉淀
├── docs/
│   ├── PLAN.md                         # 本架构与路线图文档
│   └── SECURITY.md                     # 安全边界、entitlements 与合规规则
├── scripts/
│   ├── setup-deps.sh                   # 检查/安装 Homebrew arm64 依赖 (mpv, libbluray, libaacs, libdvdcss 等)
│   ├── build-app.sh                    # 构建 MacBluRayPlayer.app、去重打包 Mach-O、全量清理/校验 LC_RPATH、带 entitlements 自底向上 codesign
│   └── build-deps.sh                   # 定制编译 libmpv (dvdnav + Vulkan/MoltenVK) 与可选 libbluray (BD-J jars)
├── .github/
│   └── workflows/
│       ├── ci.yml                      # Apple Silicon macOS (macos-15) 自动编译、单测与打包验签
│       ├── verify-custom-deps.yml      # 手动触发验证定制 build-deps.sh (--with-bdj) 与 Release .app 打包
│       └── weekly-health.yml           # 每周全新安装与上游 Homebrew 漂移检测
├── Sources/
│   ├── CLibMPV/                        # libmpv C modulemap + shim header
│   ├── CLibBluray/                     # libbluray C modulemap + shim header
│   ├── DiscCore/                       # 纯逻辑、系统框架与环境诊断（高单测覆盖）
│   │   ├── Models/                     # OpticalDrive, DiscInfo, TitleItem, DiagnosticItem
│   │   ├── DriveSessionCoordinator.swift # 独占光驱租约调度器 (Actor)
│   │   ├── OpticalDriveMonitor.swift   # DiskArbitration 光驱监听 (过滤 IOHDIXHDDrive / Virtual Interface)
│   │   ├── ProcessRunner.swift         # POSIX poll+read 死锁安全子进程执行器
│   │   ├── DiscInspector.swift         # libbluray Clip 图去重、Play-All/分集归类、ScreenPass 检测
│   │   ├── BDMTParser.swift            # bdmt_jpn.xml -> bdmt_eng.xml -> bd_get_meta -> UDF 卷标
│   │   ├── EnvironmentDoctor.swift     # arm64/版本校验、LIBAACS_PATH、MakeMKV/LibreDrive/JDK 11-23/光驱启发式诊断
│   │   └── DiscBookmarkStore.swift     # AACS disc_id / BDMV-IFO-ISO 哈希书签持久化
│   ├── PlayerEngine/                   # 播放引擎协议与 libmpv 0.42+ 实现
│   │   ├── PlaybackEngine.swift        # 统一播放协议（Title Mode / Menu Mode）
│   │   ├── MPVEngine.swift             # libmpv 封装、VideoToolbox(-copy)、BWDIF/IVTC、discnav
│   │   ├── MPVVideoView.swift          # NSViewRepresentable (CAOpenGLLayer vo=libmpv)
│   │   └── SystemPlaybackBridge.swift  # IOPMAssertion 防休眠 + MPRemoteCommandCenter 媒体键
│   ├── DiscTools/                      # 翻录与刻录模块
│   │   ├── DiscToolSpecs.swift         # 命令行构造器、UDF 2.50 规格与 drutil XML 解析
│   │   ├── RipJobManager.swift         # makemkvcon (-r --minlength=0) + mkvmerge + ffmpeg VT
│   │   └── BurnJobManager.swift        # hdiutil UDIF + newfs_udf 2.50 / makehybrid 1.02 + drutil
│   └── MacBluRayPlayerApp/             # SwiftUI 桌面主应用
│       ├── MacBluRayPlayerApp.swift
│       ├── AppViewModel.swift
│       ├── Views/
│       │   ├── LibraryHomeView.swift   # 插盘首页、碟片卡片、选集/特典列表
│       │   ├── PlayerView.swift        # 播放器主窗口、自动隐藏 HUD、菜单/标题模式切换
│       │   ├── TrackPopoverView.swift  # 音轨、外挂字幕编码/偏移、4 档去隔行
│       │   ├── DoctorView.swift        # 环境诊断与一键配置向导
│       │   └── ToolsView.swift         # 翻录与刻录工作台
│       └── Resources/
│           ├── Info.plist              # LSMinimumSystemVersion=15.0 + NSRemovableVolumesUsageDescription
│           └── MacBluRayPlayer.entitlements # disable-library-validation / allow-jit / allow-unsigned-executable-memory
└── Tests/
    └── DiscCoreTests/                  # BDMT XML、Clip 去重与分集、LIBAACS_PATH、BD-J、MPVEngine、ProcessRunner、翻录/刻录全覆盖单测
```

---

## 4. 分阶段开发里程碑（Phased Roadmap）

### Phase 0：工程脚手架、依赖脚本与 Apple Silicon CI（已实现）
- **交付物**：
  - `LICENSE`（GPL-3.0-or-later）、`Package.swift`（macOS 15.0，`DiscCore`、`PlayerEngine`、`DiscTools`、`MacBluRayPlayerApp`、`CLibMPV`、`CLibBluray`）；
  - `Info.plist`（含 `NSRemovableVolumesUsageDescription`）、`MacBluRayPlayer.entitlements` 与核心模型/契约；
  - `scripts/setup-deps.sh` 与 `scripts/build-app.sh`（规范 `realpath` 去重打包、显式打包 `libdvdcss.2.dylib` 与 `libMoltenVK.dylib`/`MoltenVK_icd.json`、全 Mach-O `otool -L`/`otool -l` 零宿主路径校验、带 entitlements 自底向上 `codesign`）；
  - `.github/workflows/ci.yml`（`macos-15` 编译、单测与 `.app` 验签）。

### Phase 1：核心原生播放器 MVP（已实现）
- **交付物**：
  - `OpticalDriveMonitor` + `DriveSessionCoordinator`：插盘自动刷新、过滤虚拟镜像（`IOHDIXHDDrive` / `Virtual Interface`）、安全退盘；
  - `DiscInspector` + `BDMTParser`：按 `bdmt_jpn.xml` → `bdmt_eng.xml` → `bd_get_meta()` → UDF 卷标提取标题与封面；基于 `BLURAY_TITLE_INFO.clips`（含 `in_time`/`out_time`）做去重、自动区分「全集连播 Play All」/「单集」/「特典」并检测 ScreenPass 混淆盘；
  - `MPVEngine` + `MPVVideoView`：一律通过 **`bd://mpls/<playlist_id>`**、DVD（`/dev/rdiskN` + `dvd://<titleID>`）、`VIDEO_TS`、`.iso` 打开；监听 **`video-frame-info/interlaced`**，逐行片源保持零拷贝 **`videotoolbox`**，检测到隔行或手动启用去隔行/IVTC 时自动切换 **`videotoolbox-copy`**（4 档模式：`Off` / `Auto BWDIF` / `Bob 60p 演唱会` / `IVTC 24p 动画`）；支持 PGS 字幕与外挂 `.ass`/`.srt` 拖放；
  - `scripts/build-deps.sh` 编译启用 `-Ddvdnav=enabled`（补齐 DVD）与可选 `--with-bdj` 的定制原生库。

### Phase 2：解密环境诊断向导（已实现）
- **交付物**：
  - 进程内 `LIBAACS_PATH` / `LIBBDPLUS_PATH`（**不带 `.dylib`**）动态切换桥接：默认优先 MakeMKV（`/Applications/MakeMKV.app/Contents/lib/libmmbd_new`），备选 Homebrew `libaacs >= 0.12.0` + `KEYDB.cfg`；
  - `EnvironmentDoctor` 面板：
    - 校验 `libmmbd_new.dylib`、`libaacs.dylib`（`>= 0.12.0`）、`libdvdcss.2.dylib` 的 `arm64` Mach-O slice（严格 fail-closed）；
    - 运行带超时（10–15s）的 `makemkvcon -r info list` 解析 MakeMKV Beta Key/授权是否过期、光驱真实 SCSI 内芯型号/固件版本（穿透 Buffalo/Logitec/I-O DATA 外壳）及 **LibreDrive (4K UHD)** 状态；
    - 基于 USB/光驱型号启发式识别 Matshita/Panasonic 严格锁区机芯并提示风险，检查并引导关闭系统 `com.apple.digihub` `DVD Player.app` 自动启动；
    - 检查 TCC 移动卷权限与蓝光软区码（默认 `A` 区）。

### Phase 3：体验打磨与后续 Metal EDR 路线图（核心体验已实现 / 原生 Metal EDR 规划中）
- **已实现**：
  - `vo=libmpv` OpenGL (`CAOpenGLLayer`) HDR→SDR 色调映射（严格关闭 `--target-colorspace-hint` 避免 SDR 伽马异常、`MPVBUNDLE=true` 防止 Dock 劫持、`--screenshot-sw=yes` 保证截图正常）；
  - `DiscBookmarkStore`：基于 AACS `disc_id` 或 `BDMV`/`VIDEO_TS`/`.iso` 确定性指纹记忆进度、音轨与字幕偏移；
  - 系统集成：媒体键、`MPRemoteCommandCenter`、播放防休眠（`IOPMAssertion`）、窗口置顶与播放统计 OSD。
- **后续路线图（Metal EDR）**：
  - 引入真正的 `vo=gpu-next` + MoltenVK `CAMetalLayer` 宿主实现（支持 Dolby Vision Profile 7 FEL、PQ/HLG `--target-colorspace-hint` 与 Apple XDR `wantsExtendedDynamicRangeContent` 峰值亮度，以及启用 `TrackPopoverView` 中的 `--image-subs-hdr-peak` / `--sub-hdr-peak` 调节）。

### Phase 4：蓝光交互菜单（已实现）
- **交付物**：
  - 在 `scripts/build-deps.sh --with-bdj` 中用经校验的 arm64 JDK 11–23 + Ant 编译并由 `scripts/build-app.sh` 随包携带 `libbluray-j2se-*.jar` 与 `libbluray-awt-j2se-*.jar`；向 `LIBBLURAY_CP` 注入**单个 `libbluray-j2se-*.jar` 路径**（与上游 `libbluray` `bdj.c` 契约一致，同时要求两个 JAR 同目录共存）；
  - `EnvironmentDoctor` 的 **BD-J Java 检测**：验证本机存在 **arm64 JDK 11–23**（推荐 11/17 LTS），明确拦截/警告 **Java 24+**（因移除 `SecurityManager` 导致 BD-J 运行失败）；
  - `MPVEngine` 接入 `bd://menu` + `--disc-menu=yes` + `discnav`（`mouse-click` / `mouse-move` / 方向键 / 回车），自动隐藏 HUD 避免遮挡菜单按钮，顶栏一键切换「标题模式 ↔ 菜单模式」。

### Phase 5：翻录（Ripping）与刻录（Burning）套件（已实现）
- **交付物**（统一受 `DriveSessionCoordinator` 独占租约保护）：
  - **翻录工作台**：
    - `makemkvcon -r --progress=-same --minlength=0`（支持整盘解密备份到新建目录及标题提取，带 watchdog 超时、磁盘空间预检、取消清理与 `MSG:5050` Beta Key 过期捕获）；
    - `mkvmerge`（`mkvtoolnix`）完成无损 MPLS → MKV 封装、精准按音轨/字幕 ID 筛选与实时进度解析；
    - `ffmpeg` 提供可选 Apple `VideoToolbox`（`hevc_videotoolbox` / `h264_videotoolbox`）硬件压缩转码（禁止原地覆盖源文件、含原生 iPad `.mp4` 预设与进度解析）。
  - **刻录工作台**：
    - **制盘**：BDMV / 蓝光数据盘使用 `hdiutil create -type UDIF -layout NONE` + `/sbin/newfs_udf -r 2.50 -b 2048 --dup-meta-part-file` + `hdiutil attach -nobrowse -mountpoint` + `COPYFILE_DISABLE=1`（保留根级 `/BDMV/` 目录并在卸载前使用 POSIX 递归清除隐藏元数据）；DVD-Video 使用 `hdiutil makehybrid -udf -udf-version 1.02 -iso`；已有 `.iso` 直接透传；
    - **物理刻录**：经明确命名目标光驱与碟片类型的二次确认弹窗后，通过 `drutil -drive <selector> burn|erase|status` 完成刻录、倍速选择、刻录校验与 BD-RE/DVD-RW 擦除，支持全阶段可取消与临时镜像自动清理。

---

## 5. 现实限制与提前说明

1. **4K UHD 光驱固件现状（2025–2026）**：Pioneer 已于 2025 年停产光驱；MakeMKV 在 **2025 年 11 月 `SDF.bin` 更新**中已直接解锁绝大多数 2022 年底后固件的**原生 UHD Pioneer 机型**（如 `BDR-XD08U`/`X13U`），但非 UHD 机型（如普通日版 `BDR-XD08`）以及 Buffalo/Logitec/I-O DATA 贴牌的 LG 内芯仍取决于固件型号或跨刷。Environment Doctor 会直接读取光驱的真实内芯与 LibreDrive 状态。
2. **MakeMKV 授权说明**：4K UHD 与最新日版商业蓝光依赖 MakeMKV 的 `libmmbd_new`；MakeMKV 在测试期内每 1–2 个月需更新免费 Beta Key（永久个人授权约 US\$80），应用会在检测到期时给出清晰提醒。
3. **非 Mac App Store 分发**：因需要访问底层光驱、加载用户本机 `libmmbd_new`/Homebrew 动态库与 `libjvm.dylib` 并调用外部工具，应用以非沙盒原生 `.app` 形态分发运行，并随附 `MacBluRayPlayer.entitlements`。
4. **云端 CI 与本地实测分工**：所有 Swift 代码、C 桥接、单元测试与 `.app` 组装/验签都由 GitHub Actions Apple Silicon `macos-15` runner 持续验证；实体 USB 光驱、商业日版碟、4K UHD 与物理刻录在你的 Mac 上实测。
