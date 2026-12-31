# P-Pass

[English](README.md)

家庭照片备份：iPhone 和 Android 手机上的照片自动备份到自己家的电脑，全家跨设备浏览。无云端存储，无需注册账号。原始文件即真相，索引可随时从原图重建。

**里程碑与状态**：[docs/ROADMAP.md](docs/ROADMAP.md) · **官网**：[p-pass.hawkeye-xb.com](https://p-pass.hawkeye-xb.com/)（[常见问题](https://p-pass.hawkeye-xb.com/zh/faq/) · [使用指南](https://p-pass.hawkeye-xb.com/zh/guides/)） · [Bluesky](https://bsky.app/profile/p-pass.hawkeye-xb.com) · [YouTube](https://www.youtube.com/@p-pass-photos)

![P-Pass 概览：手机自动备份、家用电脑桌面端与原始文件夹](docs/images/overview-triptych.png)

## 功能

- **自动与手选备份**：手机照片和视频端到端加密直传家里电脑，支持按相册、手机「素材文件夹」或指定起始日期自动备份，也能随时用「挑几张传」手选上传而无需授予完整相册权限；手机端备份实时区分准备、传输与电脑确认三阶段进度，并支持查看未完成明细与单条重试。
- **原图保存，不额外占空间**：所有照片和视频以原始文件形式保存在电脑普通文件夹中，不压缩、不建云端副本，删除手机照片也不会删掉电脑上的备份。
- **家庭公共相册与按设备查看**：支持按来源设备筛选照片，也能创建和管理全家共享的「公共相册」，删除公共相册只移除引用、不删原始文件。
- **实况与动态照片支持**：苹果实况照片（Live Photo）与安卓动态照片自动配对折叠并显示 `LIVE` 徽标，支持直接播放与原生格式存回系统相册，iOS 端支持新拍直传与存量仅 Wi-Fi 自动回填。
- **按需查看原图与视频流式播放**：电脑和手机均支持按需查看原图（桌面端全屏看图器支持原图高清缩放、1440 像素预览、HEIC/RAW 格式与直接定位原文件；手机端支持单击一键沉浸全屏看图，iOS 端还提供居中毛玻璃浮岛工具栏、原图体积显示、照片详情与单手移除后顺向翻页），同时四端均支持视频按需流式播放，边下边播、不占多余空间。
- **手机离线浏览与批量存回**：手机端内置离线索引与本地缓存，电脑暂不在线时也能流畅浏览已索引的图库与相册，并支持多选批量存回系统相册或分享。
- **安全释放手机空间（iOS 及 Android 11 及以上）**：释放前自动检查电脑端原图文件是否存在及大小是否一致，支持按时间范围安全清理并保护个人收藏，也可在图库、相册或大图菜单中单张或批量从手机移除已备份照片，不影响电脑端原图。
- **iOS 免费试用与一次性买断边界**：桌面端（macOS / Windows）、Android 与 AGPL-3.0 开源代码免费使用与自建。iOS 端从第一张照片成功备份起算 30 天基础免费试用；基础试用到期后仅暂停新增备份与手机空间清理，可手动启用尚未用过的一次 7 天免费宽限，或一次性买断个人/家庭终身版恢复；7 天宽限也到期后同样暂停新增备份与手机空间清理，此时须通过个人或家庭一次性终身买断恢复（具体以所在区 App Store 为准）；上述两个只读阶段下，已备份到电脑的照片始终可免费查看和存回手机（详见 [iOS 试用与买断说明](https://p-pass.hawkeye-xb.com/zh/faq/#ios-unlock)）。
- **跨平台后台续传**：Android 支持 Wi-Fi 下后台自动备份；iOS 支持连接电源与网络后的夜间自动续传，iOS 26 及以上版本支持手选传图切到后台持续传输并在灵动岛与锁屏展示进度。
- **外接硬盘与整库搬迁**：支持将照片库放在外接硬盘（空闲时可随时弹出，拔盘即停保护索引），也能在桌面端把整个照片库连同原有文件一起搬迁到新文件夹或硬盘，手机无需重新扫码。
- **多语言界面切换**：桌面端与 Android 端支持在「跟随系统 / 中文 / English」之间实时切换界面语言，iOS 端额外支持德语（Deutsch）与日语（日本語）。

## 四端下载

| 平台 | 安装包 / 下载入口 | 说明 |
|---|---|---|
| **macOS（Apple Silicon）** | [`P-Pass_<版本>_macos-arm64.dmg`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | 已签名并公证。打开后把 **P-Pass** 拖进「应用程序」文件夹。 |
| **Windows（64 位）** | [`P-Pass_<版本>_x64-setup.exe`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | **未做代码签名。** SmartScreen 会提示「Windows 已保护你的电脑」，点**更多信息 -> 仍要运行**。被拦截见[杀软与 SmartScreen 放行指南](docs/troubleshooting/blocked-by-av.md)。 |
| **Android（8.0 及以上）** | [`P-Pass_<版本>_android.apk`](https://github.com/hawkeye-xb/P-Pass/releases/latest) | 已使用 keystore 签名。直接下载安装时按提示允许「未知来源应用」即可。 |
| **iPhone（iOS 16 及以上）** | **[App Store](https://apps.apple.com/app/id6822143047)** | 海外区：直接在 App Store 获取。<br>中国大陆区：大陆 App Store 暂未列出 P-Pass。请先在 App Store 安装 Apple 的 TestFlight，再用 iPhone 打开 **[TestFlight 公开链接](https://testflight.apple.com/join/htBATauc)** 点「接受」和「安装」，并在 TestFlight 中开启自动更新（每个构建 90 天后过期）。 |

> **该下哪个版本？** GitHub Releases 页面还包含 `dogfood`、`test-channel` 两个滚动测试通道，用于开发验证。日常使用请直接从 **[最新正式版（latest）](https://github.com/hawkeye-xb/P-Pass/releases/latest)** 下载，避开测试通道。

## 三步快速开始

### 1. 在电脑上安装

1. 从上表对应的 **[最新正式版](https://github.com/hawkeye-xb/P-Pass/releases/latest)** 下载 macOS `.dmg` 或 Windows `.exe`。
2. **macOS**：打开 `.dmg`，将 **P-Pass** 拖入「应用程序」。首次启动如遇 Gatekeeper 提示，右键点 App 选择**打开**即可。
3. **Windows**：运行 `.exe` 安装程序。因尚未配置代码签名，SmartScreen 弹窗时请点**更多信息 -> 仍要运行**，之后从开始菜单启动 **P-Pass**。如被杀软拦截，请按[杀软与 SmartScreen 放行指南](docs/troubleshooting/blocked-by-av.md)核对校验并放行。

### 2. 完成三步向导

打开电脑端 **P-Pass**，按界面提示完成初始化：

1. 选择照片在电脑上的保存目录（所有照片都会以原始文件形式存放在该文件夹内）。
2. 启动后台服务，让电脑保持待命接收备份。
3. 等待屏幕显示配对二维码。

![P-Pass 桌面端配对二维码弹窗](docs/images/desktop-pair-qr.png)

### 3. 手机装 App 并扫码配对

1. 按上方下载表格在 iPhone 或 Android 手机上安装 P-Pass。
2. 打开手机端 P-Pass，扫描电脑屏幕上的二维码。手机会显示 6 位验证码，在电脑端输入后点**允许加入**。
3. 选择要备份的相册，以及从今天起还是包含历史照片。
   - **Android**：打开 P-Pass 时即可备份；在首页卡片开启后台备份后，不打开 App 也会在连接 Wi-Fi 且电量充足时自动备份。
   - **iPhone**：打开 P-Pass 时进行备份；开启「后台继续传输」后可在连接电源与网络时夜间自动续传，iOS 26 及以上版本还支持手选传图切到后台持续传输并在灵动岛与锁屏展示进度。
4. 配对完成后，在任意已配对设备上打开 App 即可浏览全家照片时间线。

<img src="docs/images/mobile-timeline.png" alt="手机端照片时间线视图" width="320" />

> **遇到问题？** 多数首次运行拦截来自 Windows SmartScreen 或杀软误报，请先查看[杀软与 SmartScreen 放行指南](docs/troubleshooting/blocked-by-av.md)。其他问题欢迎在 GitHub 提交 issue。

---

## 开发者与 AI 入口

所有客户端、桌面壳与核心库都在这一个仓库内维护。编码规范、门禁纪律与协作流程见 [AGENTS.md](AGENTS.md) 与 [CLAUDE.md](CLAUDE.md)。

### 仓库目录布局

```text
crates/       Rust 核心工作区（Cargo workspace，共 12 个 crate）
  proto/          线格式：消息类型、JSON codec 与 golden 快照
  transport/      传输抽象与 iroh 实现（全仓唯一引入 iroh 的 crate）
  storage/        SQLite 索引、迁移与仓储
  core-index/     入库、去重、时间线与索引重建（纯领域逻辑）
  core-media/     EXIF 元数据解析
  media-codec/    HEIC/JPEG 解码、缩略图生成与 ffmpeg 抽帧
  decode-worker/  独立解码子进程（ppf-decoder）
  pair-pake/      6 位配对码 SPAKE2 握手与密钥确认
  platform/       平台适配 trait（全仓唯一含平台 #[cfg] 的 crate）
  daemon/         服务组装：鉴权路由、配对、备份接收、查询、本地 IPC 与本地统计日志
  diag/           诊断状态机、msg_key 字典与多语言文案
  version-cmp/    版本比较与桌面壳/内核版本关系判定
apps/         各端应用（薄界面层，核心逻辑都在 crates）
  desktop/        Tauri 桌面壳（只经本地 IPC 调用 daemon）
  android/        Android 应用（经 UniFFI 复用 Rust 传输核心与生成的 proto 类型）
  ios/            iOS 应用（SwiftUI + 经 UniFFI 打包的 Rust 传输 XCFramework）
infra/        服务端与自建模板
  workers/        rendezvous / 更新服务（Cloudflare Workers）
  relay/          中继部署模板（仅含占位配置）
  selfhost/       自建一键 Docker Compose
  review-env/     评审环境配置与脚本
  website/        静态站点部署说明
site/         官网源码（Astro）
tools/        testclient（场景测试 CLI）、arch-check、代码生成脚本、发布与流程门禁
tests/        跨模块故障剧本与测试向量
docs/         工程文档：ROADMAP、架构决策、runbook 与排查手册
```

### 构建与缓存

- **Rust**：Cargo workspace 原生增量构建并共享 `target/` 缓存；CI 以 `Cargo.lock` 为键缓存依赖与构建产物。
- **二进制分发**：合入 `main` 后自动构建 Linux/macOS 二进制并更新固定 `dogfood` 预发布通道，部署机可通过 `gh release download dogfood` 直接拉取。
- **Android / iOS**：Android（`apps/android`）使用 Gradle 增量与构建缓存；iOS（`apps/ios`）使用 Xcode 搭配 `tools/build-ios-transport-xcframework.sh` 生成的 Rust XCFramework。
- **统一任务入口**：全部日常检查由 `just` 驱动（`just ci` 包含格式化、clippy、测试与架构检查）。

### 本地开发

本地 Android 工具链的 JDK 版本固定在仓库根目录的 `.java-version`（CI 同源），macOS 可执行 `brew install openjdk@$(cat .java-version)` 安装。

```bash
just ci                    # 全部门禁（提交前必须通过）
cargo nextest run          # 全量 Rust 测试
tools/dogfood-smoke.sh     # 端到端冒烟验证
```

**Windows 环境提示**：`just` 配方使用 POSIX shell，因此 `PATH` 中必须包含 `bash`。Git for Windows 自带 `bash`，但默认只将 `cmd` 目录加入 `PATH`，直接在 PowerShell 运行会报 `could not find the shell bash`。请在 Git Bash 中运行 `just`，或在当前会话把 Git 的 `bin` 目录加入 `PATH`：

```powershell
$env:PATH = "C:\Program Files\Git\bin;$env:PATH"   # 仅影响当前会话
```

可运行 `powershell -NoProfile -ExecutionPolicy Bypass -File tools\windows\env-check.ps1` 检查环境是否就绪（查看 `just.shell` 行）。

### 参与贡献

贡献规则与每个提交必需的 DCO 签名说明见 [CONTRIBUTING.zh.md](CONTRIBUTING.zh.md)。安全漏洞请按 [SECURITY.zh.md](SECURITY.zh.md) 私下报告。

### 许可证

P-Pass 采用 **GNU Affero 通用公共许可证 v3**（AGPL-3.0），全文见 [LICENSE](LICENSE)。覆盖范围包括全部 crate、Android 应用、iOS 应用、桌面壳以及官网（`site/`）。Copyright (C) 2026 Hawkeye XB。

由版权持有人经 Apple App Store 等应用商店发布的官方版本适用补充声明，详见 [APP_STORE_EXCEPTION.zh.md](APP_STORE_EXCEPTION.zh.md)。

P-Pass™ 名称、Logo 与应用图标不在 AGPL-3.0 授权范围内，使用规则见 [TRADEMARKS.zh.md](TRADEMARKS.zh.md)。
