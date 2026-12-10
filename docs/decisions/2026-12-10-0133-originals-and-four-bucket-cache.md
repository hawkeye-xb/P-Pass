# 0.13.3 四端查看原图、物理四桶缓存与实况交互技术方案

- 状态：已采纳（全部 3 项原图与缓存设计及 4 项跨模块边界已由产品负责人拍板定案，按 0.13.3 跨端并行 PR 拓扑拆分落地）
- 日期：2026-12-10
- 关联：#1732（0.13 照片查看与清理一体化）、#2145（[0.13 M1 终局底座](2026-11-30-013-m1-foundation.md)）、#2247（[0.13 M2.5 视频边下边播、三桶缓存补齐与统一动态照片](2026-12-03-m25-video-streaming-and-motion-photos.md)）、#1280（[0.13 M3 手机端安全释放空间](2026-12-10-013-m3-safe-cleanup.md)）、[桌面端只读缩略图协议 `ppf-thumb`](2026-11-28-desktop-thumb-protocol.md)

## 结论

在维持线协议 `PROTO_VER = 3`、电脑端 1x 占盘与「手机是减负端」红线前提下，落地 0.13.3 四端查看原图、手机物理四桶缓存与实况交互统一方案：

1. **物理四桶正交切分与批量/巨图旁路**：手机端总配额公式维持 `clamp(可用空间 × 5%, 150 MiB, 1.5 GB)` 不涨一分，按 `35% / 25% / 20% / 20%` 拆为 4 个独立物理目录（`thumb256`、`preview1440`、`videoSegments`、`originals`），每个桶保持零业务前缀感知的纯字节 LRU 与 `protect(prefix)` 引用计数保护；低空间（`< 1 GB` 或 `ENOSPC`）按 `桶 4 → 桶 3 → 桶 2 → 桶 1` 跨桶淘汰。批量存回走单张 staging 且不回灌桶 4，批量分享走独立会话目录，超桶上限单张巨图走详情页会话槽旁路。
2. **双状态正交四态交互与三层单向架构**：严禁把「桶 4 临时缓存」与「系统相册永久持有」混为一谈，由 `inSystemGallery × displaySource` 正交投射 4 种确定态；按 `L1 本机图库端口`（拟新增，合并备份账本与存回账本并事件驱动刷新、读时惰性验活与误删/回收站/涂改自愈）→ `L2 桶 4 磁盘缓存` → `L3 远端传输端口`（拟新增），经第 2 层统一原图协调器（`OriginalAssetCoordinator`，拟新增）向第 3 层纯状态投影 UI 交付文件/URI 句柄与分块/子采样渲染。
3. **单行道状态机、「晋升即清桶」与桌面端零写盘直解**：手机端查看原图 / 保存 / 分享共用 `inFlight[hash]` 去重、引用计数取消与 `.inflight-<UUID>.part` + `SizeGuard` + `BLAKE3` 原子入桶；存回系统相册且权限可读后触发「晋升即清桶」（仅 iOS `.addOnly` 例外）。桌面端翻页秒出 1440、放大（`Zoom > 1x`）自动无缝切原盘直解，WebView 原生不支持的格式（如 Windows 看 `HEIC`、双端看相机 `RAW`）先以 1440 托底再按需调现成 `ppf-decoder` 内存 LRU（3–5 张，0 字节写盘），极端 RAW 继续由系统默认应用打开兜底。
4. **4 项高影响边界一次封口**：事件驱动即时刷新替代 60 秒索引盲区并衔接 M3 释放空间批量解绑；修复 iOS 实况播放捆绑偷拉静图与手势冲突（`ZoomableImage` 内长按 0.2s 轻震起播、松手即停）并打通 Android 内嵌动态图本地切片；手机极低空间拉取前执行 `bytes + 32 MiB` / `2 × bytes + 32 MiB` 余量预检；电脑离线前置感知与 `Reason::NotFound`（原文件缺失）绝不抹除已缓存的 1440 底图。

## 背景

1. **保存/分享与缓存体系断层**：双端现已落地三桶有界缓存（`apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/ThreeBucketCache.swift` 与 `apps/android/app/src/main/java/com/hawkeyexb/ppass/cache/ThreeBucketCache.kt`），但静态图「保存回本地」与「分享」仍现拉原图到一次性临时目录（iOS `tmp/ppass-share/`、Android `cacheDir/share/`）用完即删，紧接着再次分享或保存仍须重拉；且存回系统相册后未打通本机直读。
2. **本机直读存在多处隐性缺口**：
   - 双端 `LocalFirstOriginals`（`apps/ios/PPass/Live/LocalSourceIndex.swift` 与 `apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/LocalSourceIndex.kt`）均存在 `60_000 ms` 内存索引刷新盲区（`localIndexRefreshMs` / `LOCAL_INDEX_REFRESH_MS`），且调用侧（iOS `apps/ios/PPass/Live/LiveTimeline.swift`、Android `LocalFirstLoader`）存在 `isMine` 硬门控，跨设备家庭照片存回本机后仍无法直读；
   - Android `apps/android/app/src/main/java/com/hawkeyexb/ppass/backup/GalleryExport.kt` 的 `isAssetSavedInGallery` 查询仅过滤 `IS_PENDING = 0`，漏判 Android 11+ 系统 30 天回收站 `IS_TRASHED = 0`，会导致已移入回收站的照片被误判仍在相册；
   - iOS `apps/ios/PPass/Photos/MediaViewer.swift` 中 `LivePhotoPlaybackModel.loadAndPlay` 在播放 `offset == 0` 实况时会同步调用 `timeline.original` 下载整张未缓存静图并在结束后 `discardShared`，且外层 `ZoomableImage` 上套了 `.onLongPressGesture(minimumDuration: 0.25)`，引发起播慢与双指缩放手势冲突。
3. **桌面端放大查看尚未切高清原图**：`apps/desktop/src/lib/viewerImage.js` 与 `apps/desktop/src/lib/PhotoViewer.svelte` 当前仅展示 `1440`（降级 `1024`）预览，需在严守 1x 占盘（`tools/check-disk-growth.py`）前提下支持放大自动切原盘高清图。

## 决定

### 1. 物理四桶正交切分与批量/巨图旁路

#### 1.1 四桶配额与跨桶淘汰序

- **冷启动总配额公式保持不变**：`clamp(可用空间 × 5%, 150 MiB, 1.5 GB)`（注：现有实现 iOS `maxTotalBytes` 为 `1536 MiB`、Android `CACHE_MAX_TOTAL_BYTES` 为 `1500 MiB`，四桶拆分后严禁突破各自既有总上限）。
- **四桶独立物理目录（配额比例 `35% / 25% / 20% / 20%`，每个桶保持零业务前缀感知的纯字节 LRU）**：

| 桶 | 逻辑角色 | 配额占比（封顶 / 低配 150 MiB） | iOS 现有/拟新增枚举与目录（`ThreeBucketCache.swift` / `DisconnectManifest.swift`） | Android 现有/拟新增枚举与目录（`ThreeBucketCache.kt`） |
|---|---|---|---|---|
| **桶 1** | 256px 网格缩略图离线保底 | `35%`（525 MB / 52.5 MiB） | 现有 `.thumb256`（`ppass-cache-thumb256`） | 现有 `THUMB_256`（`cache-thumb-256`） |
| **桶 2** | 1440 预览大图 + 实况/动态伴随短片（`motionClip`） | `25%`（375 MB / 37.5 MiB） | 现有 `.large1440`（`ppass-cache-large1440`） | 现有 `PREVIEW_1440`（`cache-preview-1440`） |
| **桶 3** | 视频边下边播流式分片 | `20%`（300 MB / 30 MiB） | 现有 `.videoSegments`（`ppass-cache-video-segments`） | 现有 `VIDEO_SEGMENT`（`cache-video-segments`） |
| **桶 4** | 按需拉取静态原图（`<hash>.<ext>`） | `20%`（300 MB / 30 MiB） | **拟新增** `.originals`（`ppass-cache-originals`） | **拟新增** `ORIGINALS`（`cache-originals`） |

- **活跃引用保护**：沿用双端 `ThreeBucketCache` 既有的 `protect(prefix)` / `unprotect(prefix)` 引用计数锁（`protectedPrefixCounts`），活跃查看、单张保存或单张分享面板打开期间保护对应原图不被同桶或跨桶淘汰。
- **低空间（可用空间 `< 1 GB` 或写盘 `ENOSPC`）跨桶淘汰优先级**：严格按 **`桶 4（originals） → 桶 3（videoSegments） → 桶 2（preview1440） → 桶 1（thumb256）`** 依次淘汰，优先释放单张体积最大且最易重拉的原图，保住上千张预览与缩略图。

#### 1.2 缓存与事务暂存分离（批量与巨图旁路）

- **多选批量存回相册（Batch Save）**：逐张按 `L1 本机图库 → L2 桶 4` 优先零网络复用；未命中项拉入单张临时 staging 文件，写入系统相册并登记 `L1` 本机映射后**立即删除 staging 文件，绝不回灌桶 4**；若该图此前已在桶 4，存回成功且相册可读后按第 3 节「晋升即清桶」规则腾退桶 4 副本。
- **多选批量分享（Batch Share）**：逐张按 `L1 本机图库 → L2 桶 4` 优先复用；未命中项拉入本次分享专属会话目录（如 `batch-share-<id>/`，受可用空间预检约束，不受桶 4 配额驱逐），防止 30–50 张大图在低配机（桶 4 仅 30 MiB）上中途被 LRU 自相残杀；分享会话关闭或下次冷启动清扫时整目录回收。
- **超桶上限单张巨图旁路（Oversized Single-Item Bypass）**：单张原图 `bytes > 桶 4 配额上限`（如低配机桶 4 仅 30 MiB 时查看 50 MB ProRAW DNG）不写入桶 4，退回当前详情页会话级临时槽；停留当前页期间保存/分享仍 0 网络复用，退出详情页且无在途分享即清。

#### 1.3 跨端契约与测试守卫同步清单

- **iOS**：更新 `ThreeBucketCache.swift`（`CacheBucket`、`ThreeBucketQuota` 拟演进为四桶配额）、`DisconnectManifest.swift`（`OriginalCachePaths` 拟新增 `originalsBucketDirName` 与 `batchShare` 清扫项，`DisconnectState` 拟新增 `.originalsBucketCache -> .clear`）；设置页缓存统计自动汇总 4 桶。
- **Android**：更新 `ThreeBucketCache.kt`（`CacheBucket`、`ThreeBucketQuota` 拟演进为四桶配额）、`DisconnectStateManifest.kt`（`DisconnectState` 拟新增 `ORIGINALS_BUCKET_CACHE -> CLEAR` 与新建存回账本 `SAVED_TO_GALLERY -> CLEAR`）、`apps/android/app/src/test/java/com/hawkeyexb/ppass/ui/CacheRedlineTest.kt`（将 `3` 桶断言与淘汰序守卫同步更新为 `4` 桶）；设置页缓存统计自动汇总 4 桶。
- **真机占盘核验**：双端真机验收须对 4 个物理桶目录分别执行 `du -sh` 核验上限与低空间淘汰序。

### 2. 双状态正交四态交互与三层单向架构

#### 2.1 双状态正交四态交互表

以 `inSystemGallery`（系统相册此刻是否有效持有）与 `displaySource`（画布当前持有 `1440` 预览还是本地原图句柄）正交投射 4 种确定态（第 1、2 行点击「分享」均 0 网络秒出）：

| 真实物理状态 | 顶部归属徽章 | 画布展示内容 | 底部「查看原图 (X MB)」按钮 | 点「保存回本地」行为 |
|---|---|---|---|---|
| **1. 系统相册有效持有**（原拍未删，或已存回且未删改） | **本机与电脑** | 秒贴底图 → 自动无感切高清原图 | **隐藏** | 轻提示「已在相册」（幂等不重写） |
| **2. 相册无，但桶 4 缓存命中**（刚点过查看原图） | **仅在电脑** | 秒贴底图 → 自动无感切高清原图 | **隐藏** | **0 网络**从桶 4 秒存进相册 → 升为第 1 行并清桶 4 副本 |
| **3. 相册与桶 4 均未命中**（纯远端态） | **仅在电脑** | 清晰 `1440` 预览图 | **显示**（点击拉入桶 4 → 变第 2 行） | 单行道拉入桶 4 再写入相册 → 变第 1 行并清桶 4 副本 |
| **4. 曾存回相册，但用户在系统相册删除/进回收站/涂改** | 打开校验发现失效 → **自动刷回「仅在电脑」** | 自动退回查桶 4（有则第 2 行，无则第 3 行 `1440`） | 桶 4 未命中时**自动重新浮现** | 脏记录已自愈剔除，允许正常重新存回相册 |

#### 2.2 三层单向架构（对齐 UI 纯状态投影与数据端口隔离红线）

```mermaid
flowchart TB
    UI["第3层：UI 纯状态投影与分级分块渲染层\n订阅 PageAssetState（拟新增），按缩放按需分块/子采样解码"]
    COORD["第2层：统一原图协调器 OriginalAssetCoordinator（拟新增 · 单一事实源）\n统一驱动 查看原图 / 保存 / 分享，固定 L1 -> L2 -> L3 单行道与 inFlight 合并"]
    L1["第1层 L1：本机图库端口 LocalLibraryPort（拟新增）\n合并 OrderStore + SavedToGalleryStore，事件驱动即时更新、验活与自愈"]
    L2["第1层 L2：四桶磁盘缓存端口（桶 4 originals）\n纯字节 LRU + protect 引用锁 + 原子写盘 + 晋升即清桶"]
    L3["第1层 L3：远端传输端口 RemoteBlobPort（拟新增）\niroh 拉取 + SizeGuard 熔断 + BLAKE3 硬校验"]

    UI <--> COORD
    COORD --> L1
    COORD --> L2
    COORD --> L3
```

- **第 1 层 · `L1` 本机图库端口（`LocalLibraryPort`，拟新增抽象）**：
  - 内部合并既有备份账本 `OrderStore` 与存回账本 `SavedToGalleryStore`（iOS 复用并扩展既有 `apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/SavedToGalleryStore.swift`，持久化条目含 `localIdentifier` 与可选 `savedAt`（`savedAtEpochMs`，向后兼容旧版 `[String: String]` 格式解码，供 M3 `protectAnchorTime` 计算）并补充单条/批量剔除方法；Android **拟新增**轻量 `SavedToGalleryStore` 落盘 `saved_to_gallery.json` 同步持久化 `mediaStoreUri`、`bytes`、`savedAt`（`savedAtEpochMs`）并提供批量 `remove`/`invalidate` 接口，随 `DisconnectStateManifest` 断开即清，纯本机加速态不跨端同步）。
  - **彻底移除上层 `isMine` 硬门控**：拆除 iOS `LiveTimeline.swift` 与 Android `LocalSourceIndex.kt`（`LocalFirstLoader`）中按 `isMine` 跳过本机直读的分支，家人设备拍摄的照片存回本机后同享 `O(1)` 直读。
  - **零后台轮询 + 读时单条惰性验活与自愈**：
    - **iOS 有效判据**：权限为 `.full` 或 `.limited`（`.notDetermined` 严禁调 `PhotoKit` 防抢弹系统授权框；`.addOnly` / `.denied` 只写不读直接跳 `L2`）→ `PHAsset` 存在且未失效 → 无新增编辑 `adjustmentData`（防系统相册内裁剪涂改后张冠李戴）→ `PHAssetResource` 在本机磁盘（锁死 `isNetworkAccessAllowed = false`，被 iCloud 优化存储卸载到云端判未命中，绝不偷跑流量拉 iCloud）。
    - **Android 有效判据**：按精确 `MediaStore URI`（Android 10+ 本 App 写入 `Pictures/P-Pass` 的条目归属本包名 owner，无全局相册读权限亦可直读；未命中时保留 `P-Pass-<hash前12位>.` 查询兜底并回填）查行存在，且满足 **`IS_PENDING = 0 AND IS_TRASHED = 0`**（同步修复 `GalleryExport.kt` 现有 `isAssetSavedInGallery` 漏判 `IS_TRASHED = 0` 的假阳性 bug）且 `SIZE == asset.bytes`。
    - **自愈闭环**：验活不通过时，`L1` 立即静默从 `SavedToGalleryStore` 抹除该 `hash` 脏记录并返回未命中，同时解除重复保存防重锁。
- **第 2 层 · 统一原图协调器（`OriginalAssetCoordinator`，拟新增）**：全 App 唯一编排 `L1 → L2 → L3` 的单一事实源；存回系统相册的照片若落在本机自动备份范围内，备份扫描按 `BLAKE3 hash` 内容寻址天然去重，零循环重传。
- **第 3 层 · UI 纯状态投影与防 OOM 分级渲染层**：协调器仅向 UI 交付**本地文件路径 / URI 句柄**与 `PageAssetState`（拟新增），绝不交付全尺寸解码位图；滑入秒出 `1440` 底图，未放大时按屏幕分辨率下采样，仅当前激活页放大（`Zoom > 1x`）时按可视区域分块/子采样解码（iOS 采用 `CGImageSource` 分级或分块渲染；Android 现有 `apps/android/app/build.gradle.kts` 已引入 `me.saket.telephoto:zoomable:0.19.0`，在 Android PR 接入 `telephoto` 子采样或原生 `BitmapRegionDecoder` 区域解码），滑离当前页立即释放高清纹理，严防 48MP+ 大图解码 OOM。

### 3. 单行道状态机、「晋升即清桶」与桌面端零写盘直解

#### 3.1 手机端单行道与原子入桶

- **唯一单行道 `inFlight[hash]` 去重**：`L1` 与 `L2` 均未命中时，无论用户触发查看原图、保存、分享或连续点击多个按钮，协调器按 `hash` 维护唯一在途任务 `inFlight[hash]`——永远只发 1 条远端下载 → 原子落入桶 4（超大单图入会话槽）→ 分发给画布渲染、分享或写入系统相册。
- **引用计数取消语义**：
  - 仅「查看原图」订阅（无在途「保存」）时：用户滑离当前页或关闭看图器 → 订阅归零，立即取消底层网络流并删除 `.part` 暂存；
  - 挂有「保存回本地」订阅时：即使关闭看图器退回列表，后台仍完成该单张下载并写入系统相册（除非用户显式取消或断开配对）。
- **`.inflight-<UUID>.part` 双校验原子入桶**：
  - 下载先写入桶 4 同目录隐藏暂存文件 `.inflight-<UUID>.part`；
  - 全程受 `SizeGuard(declaredBytes)` 监控（iOS 复用并扩展既有 `LiveTimeline.swift` 中的 `SizeGuard`，使其覆盖静态原图而不仅限于视频；Android 补齐对称 `SizeGuard` 熔断），超声明字节立即中止；
  - 流结束必须同时通过 **① `实际字节数 == declaredBytes`** 与 **② `内容 BLAKE3 == hash`** 双重硬校验，按文件头魔数补全真实扩展名后，同目录原子替换（atomic rename / `replaceItemAt`）为 `<hash>.<ext>` 并登记 LRU；失败、取消或冷启动残留一律清零 `.inflight-*.part`。由此确保桶 4 内正式文件 100% 完整可信，后续读取只需 `O(1)` 核对文件长度（与现有 `OriginalCache.kt` 语义对齐）。
- **存回相册「晋升即清桶（Promote & Evict）」**：
  - 写入系统相册成功且当前权限支持 `L1` 本机可读（iOS `.full` / `.limited`、Android owner URI）时，待活跃引用锁归零后**立即删除桶 4 中重复缓存副本**，避免双份占盘；
  - **唯一保留例外**：iOS 处于 `.addOnly`（仅可写入、不可读回）权限时保留桶 4 副本，保证存完后继续放大或分享仍可 0 网络命中桶 4。

#### 3.2 桌面端（macOS / Windows）查看原图对齐边界

- **无手动下载按钮、放大无缝切高清**：桌面端原图即在本机硬盘 `originals/`，不设手机式「查看原图 (X MB)」按钮；`apps/desktop/src/lib/PhotoViewer.svelte` 与 `apps/desktop/src/lib/viewerImage.js` 翻页继续秒出 `1440` 预览保证极速切图，结合 `apps/desktop/src/lib/viewerZoom.js` 在用户放大（`Zoom > 1x`）时自动无缝切高清源。
- **优先各端 WebView 原生硬解直读原盘（0 转码、0 占盘）**：参考现有只读自定义协议 `ppf-thumb`（`apps/desktop/src-tauri/src/thumb_protocol.rs`）建立限域只读原图直出通道（仅放行索引内规范路径，防软链越界）：
  - **macOS（`WKWebView`）**：原生硬件直解 `HEIC / HEIF / JPEG / PNG / WebP / GIF`；
  - **Windows（`WebView2`）**：原生硬件直解 `JPEG / PNG / WebP / GIF / AVIF`。
- **原生不支持时的三步无感兜底（覆盖 Windows 看 `HEIC` 与双端看相机 `RAW`）**：
  1. **1440 底图托底**：WebView 原生不支持或 `onerror` 时画面稳停在 `1440` 预览，绝不白屏或闪裂图；
  2. **按需调现成沙箱 `ppf-decoder` 内存转高清（0 字节写盘）**：后台调用既有 `crates/decode-worker/src/bin/ppf-decoder.rs`（`crates/decode-worker/src/proto.rs::MAX_EDGE_LIMIT = 4096`，`libheif` + `rawler` 已支持 4096px 边长与 EXIF 方向摆正）转出高清 JPEG 字节替换上屏，**仅驻留后端进程小容量内存 LRU（最多 3–5 张，关闭看图器即释放，严禁写入 `.ppf/thumbs` 等任何持久目录）**，100% 守住 1x 占盘与 `tools/check-disk-growth.py` / `tools/disk-growth-registry.txt` 门禁；
  3. **极端 RAW 兜底**：冷门/损坏 RAW 或需 100% 原始查看时，沿用 `PhotoViewer.svelte` 既有 `open_asset`（用系统默认应用打开原图）与 `reveal_asset`（在文件夹中显示）入口。

### 4. 四项高影响边界封口

1. **事件驱动即时刷新本机索引（消灭 60 秒盲区，衔接 M3 释放空间）**：
   - 双端 `L1`（演进自 `LocalFirstOriginals`）以写操作事件即时驱动刷新替代 60 秒被动轮询（Android 同步补齐 `invalidate()` 与增量更新接口）：
     - **正向**：「保存回本地 / 批量存回」每成功一张，立即更新内存索引并通知订阅方，切回网格「本机」筛选或重进详情页 0 延迟生效；
     - **反向**：P-Pass M3「释放手机空间」（[2026-12-10-013-m3-safe-cleanup.md](2026-12-10-013-m3-safe-cleanup.md)）移入系统 30 天回收站返回成功后，**直接调用 `L1` 提供的批量解绑接口**（从 `SavedToGalleryStore` 剔除对应 `hash` + 内存索引立即标记缺失），彻底防范 iOS `PHAsset.fetchAssets` 在照片刚移入「最近删除」30 天内仍可能返回非空对象导致的 60 秒误判。
2. **Live Photo / 动态照片双端成对一致性与 iOS 手感修复**：
   - **iOS 实况秒播零偷拉静图**：修复 `MediaViewer.swift` 中 `LivePhotoPlaybackModel.loadAndPlay` 播放 `offset == 0` 实况时调用 `timeline.original` 偷拉静图的慢启动缺陷——播放实况**严禁触发远端下载静态原图**：若 `L1` 或 `L2` 已有现成静态原图可复用，否则直接将桶 2 中 `2–3 MB` 的 `.mov` 原片叠在 `1440` 清晰底图上经既有 `MutedMotionClipOverlay` 秒播；点「查看原图」才拉静图入桶 4；点「保存回本地」由协调器凑齐「静图 + 配对 `.mov`」合成为原生 Live Photo 写入相册。
   - **存后成对直读**：`L1` 打通 `SavedToGalleryStore` 的静图与 `copyPairedVideo` 配对短片直读（移除 `LiveTimeline.swift` 中 `copyPairedVideo` 调用处的 `isMine == true` 门控），家人拍的 Live Photo 存回 iPhone 后长按同样 0 网络秒播。
   - **iOS 长按手势收进 `ZoomableImage`**：移除 `ViewerPage` 中套在 `ZoomableImage` 外层的 `.onLongPressGesture(minimumDuration: 0.25)`，将长按手势收进 `ZoomableImage`（`UIScrollView` 内部，仅 `zoomScale == 1` 时激活，与双指缩放零冲突）：**按住约 `0.2s` 触发 `UIImpactFeedbackGenerator(.light)` 轻震并起播，松手立即平滑停回静图**；点击左上角「实况」胶囊按钮则完整播完一遍。
   - **Android 内嵌动态照片（`offset > 0`）**：原图已在 `L1` 或 `L2` 桶 4 就绪时，长按播放直接按 `[offset, offset + length)` 本地切片读取，不再发远端 Range 请求。
3. **手机端极低空间写盘前余量预检护栏**：
   - 将磁盘余量预检统一收进 `OriginalAssetCoordinator`：拉取静态原图用于查看/分享前预检 **`可用空间 >= bytes + 32 MiB`**；拉取并保存回系统相册前预检 **`可用空间 >= 2 × bytes + 32 MiB`**（覆盖写入瞬间双份并存）；不足时先触发四桶按 `桶 4 → 3 → 2 → 1` 跨桶回收，仍不足则直接明确提示手机存储空间不足，绝不硬写崩盘。
4. **电脑离线前置感知与 `Reason::NotFound` 原文件缺失保护**：
   - 离线/电脑未连接且 `L1`、`L2` 均未命中时，底部「查看原图 (X MB)」直接置灰或点击秒提示「电脑当前未连接」，避免空等超时；
   - 电脑在线但原文件已缺失（返回 `crates/proto/src/msgs.rs` 的 `Reason::NotFound`）时，仅提示原文件暂不可用，**严禁清空桶 1 / 桶 2 已缓存的 `256 / 1440` 预览底图**。

### 5. 核心验收不变量（`INV-1..9`）

| 编号 | 不变量定义（条件 → 必然结果） |
|---|---|
| **INV-1** | **四桶有界与淘汰序**：总配额严格受 `clamp(可用空间 × 5%, 150 MiB, 1.5 GB)` 约束，四桶按 `35/25/20/20%` 物理隔离；可用空间 `< 1 GB` 时严格按 `桶 4 → 桶 3 → 桶 2 → 桶 1` 淘汰，且 `protect` 引用期内文件绝不被删。 |
| **INV-2** | **批量与巨图零冲刷**：执行 30–50 张批量保存/批量分享（或查看单张 `> 桶 4 配额` 超大 RAW）前后，桶 1 与桶 2 既有缓存存活率 100%，且低配机（总池 150 MiB）批量分享 30 张全程 0 `ENOENT` 缺图。 |
| **INV-3** | **单行道去重与零半截坏文件**：同一 `hash` 并发触发查看原图、保存、分享时，底层远端请求恒为 `1`；任何取消、断网或超长（`> declaredBytes`）均在 `.inflight-*.part` 阶段销毁，桶 4 正式目录不留长度或 `BLAKE3` 不符文件。 |
| **INV-4** | **存回即直读 & 晋升即清桶**：任意照片（含 `isMine == false` 跨设备照片及 Live Photo）存回系统相册且权限可读时：① 徽章立即切「本机与电脑」并隐藏「查看原图」；② 桶 4 重复副本在引用释放后立即清除；③ 断网重进详情页与分享（含实况回放）100% 本机直出。 |
| **INV-5** | **误删 / 回收站 / 涂改无感自愈**：已存回照片在系统相册被删除、移入 30 天回收站（含 Android 11+ `IS_TRASHED = 1` 与 M3 释放空间后）或被裁剪编辑后，打开详情页不报错，自动剔除 `SavedToGalleryStore` 脏记录、徽章刷回「仅在电脑」、退回 `1440` 并重新露出「查看原图」，再次保存可正常重存。 |
| **INV-6** | **iOS 隐私与零偷跑 iCloud 流量**：`.notDetermined` 时 `L1` 探测 0 `PhotoKit` 调用（不抢弹授权框）；照片被 iCloud 优化卸载本地字节时判未命中并回退电脑端，全程 `isNetworkAccessAllowed = false`。 |
| **INV-7** | **高清看图防 OOM**：手机端连续滑看并放大多张 48MP（`8064×6048`）原图时，非当前页高清纹理滑离即释，进程峰值内存平稳不触发 OOM / Jetsam。 |
| **INV-8** | **桌面端 1x 占盘与跨平台高清对齐**：桌面端放大查看 `JPG/PNG/HEIC/RAW`（含 Windows 看 `HEIC` 触发 `ppf-decoder` 内存回退）前后，`.ppf/` 与照片库占盘零持久增长（`du -sh` 与 `check-disk-growth.py` 全绿）。 |
| **INV-9** | **iOS 实况秒播零偷拉静图 & 按压手感**：播放仅电脑态 Live Photo 时，静态原图远端下载次数恒为 `0`（仅拉桶 2 `.mov`）；未放大态按住约 `0.2s` 轻震起播、松手即停，点左上角「实况」胶囊完整播完一遍。 |

### 6. 0.13.3 跨端零交集 PR 拆卡拓扑与 M3 复用衔接

三条轨道文件边界零交集，可完全并行推进，不触碰 `.github/core-paths.txt` 线协议核心：

| 轨道 / PR | 级别 | 改动范围（零交集） | 关键交付与复用边界 |
|---|---|---|---|
| **Track A · iOS 四桶缓存、原图协调器与实况重构** | 盯梢 | `apps/ios/Packages/PPassCore/Sources/PPassCore/Storage/{ThreeBucketCache,DisconnectManifest,SavedToGalleryStore}.swift`、`apps/ios/PPass/Live/{LocalSourceIndex,LiveTimeline}.swift`、`apps/ios/PPass/Photos/MediaViewer.swift` 及对应单测 | 落地四桶与旁路、`LocalLibraryPort`（含批量解绑与 `copyPairedVideo` 去 `isMine`）、`OriginalAssetCoordinator`（单行道/晋升清桶/余量预检/离线与 `NotFound` 护栏）、`ZoomableImage` 长按 0.2s 手感与实况零偷拉静图。 |
| **Track B · Android 四桶缓存、原图协调器与动图本地切片** | 盯梢 | `apps/android/.../cache/ThreeBucketCache.kt`、`backup/{DisconnectStateManifest,GalleryExport,LocalSourceIndex}.kt`、拟新增 `SavedToGalleryStore.kt`、`ui/{PhotosScreen,OriginalCache,MediaViewerState}.kt`、`CacheRedlineTest.kt` 及单测 | 落地四桶与旁路、修 `GalleryExport.kt` `IS_TRASHED = 0`、`LocalLibraryPort`（含 `invalidate()` 与批量解绑）、`OriginalAssetCoordinator`、子采样防 OOM 渲染、内嵌动态图本地切片。 |
| **Track C · 桌面端放大直解原盘与 `ppf-decoder` 内存回退** | 盯梢 | `apps/desktop/src-tauri/src/`（只读原图协议与 3–5 张内存 LRU 回退调 `ppf-decoder`）、`apps/desktop/src/lib/{PhotoViewer.svelte,viewerImage.js,viewerZoom.js}` 及单测 | 翻页 1440、放大自动切原盘硬解、Windows `HEIC` / 双端 `RAW` 1440 托底 + `ppf-decoder` 4096px 内存 LRU（0 字节写盘），守住 `check-disk-growth.py`。 |

- **与 M3（[2026-12-10-013-m3-safe-cleanup.md](2026-12-10-013-m3-safe-cleanup.md)）PR-2 / PR-3 的直接复用衔接**：M3 PR-2（iOS）与 PR-3（Android）在系统回收站释放成功回调中，**直接调用 Track A / Track B 在 `LocalLibraryPort` 暴露的「批量即时失效解绑」接口**（一次性完成 `OrderStore.setSourceMissing` 联动、`SavedToGalleryStore` 剔除与内存索引立即刷新），无需各自再维护第二套缓存失效路径，彻底避免双端二次重构。

## 理由

- **本质保证**：缓存本质是「可随时抛弃的性能加速器」，系统相册与电脑硬盘才是「用户感知的持久存储」。物理四桶正交隔离与批量/巨图旁路从结构上消除不同量级对象的相互驱逐；`inSystemGallery × displaySource` 正交投影与单行道协调器把「读本地、读缓存、拉远端、存相册、分享」收束为唯一事实源，杜绝状态打架、并发重下与双份占盘。
- **标准对齐**：遵循分层纯字节 LRU 与引用计数保护、Single-Flight 请求合并、同目录临时文件原子替换（atomic rename）、Android 10+ `MediaStore` owner URI 免权限读与 `IS_TRASHED` 过滤、iOS `PhotoKit` 非阻塞本机读取（`isNetworkAccessAllowed = false`）与 `UIScrollView` 内嵌长按手势规范。
- **偏离说明**：相比 [M2.5 方案](2026-12-03-m25-video-streaming-and-motion-photos.md) 中「暂不新增第 4 桶、临时原图借放桶 2」的阶段性安排，本次正式引入按需查看原图后，单张 10–50 MB 原图与 200 KB 的 1440 预览相差两个数量级，共桶必然导致几张原图冲光上百张预览；拆分出物理第 4 桶且总配额上限一分不涨，以最小结构成本换取零前缀补丁的长期可维护性。

## 后果

- **兼容与演进**：线协议维持 `PROTO_VER = 3`，不新增数据库迁移，不改变电脑端 `originals/` 目录结构与 1x 占盘红线；Android 新增轻量 `saved_to_gallery.json` 纳入 `DisconnectStateManifest` 断开即清。
- **未覆盖边界与最坏失效**：
  1. iOS 处于 `.addOnly` 权限时无法从相册读回，存回后需保留桶 4 副本直至 LRU 自然淘汰，该权限下短暂存在「相册 + 桶 4」双份占位（受桶 4 有界配额约束）。
  2. 桌面端 `ppf-decoder` 内存回退上限为 `4096px` 长边（`MAX_EDGE_LIMIT`），查看超亿像素极端 RAW 100% 细节仍需经右上角菜单「用系统默认应用打开原图」。
  3. 极低空间设备上查看或保存远大于剩余空间的巨图会被余量预检拦截提示，优先保住手机系统稳定性而非强行写爆盘。

## 备选

- **在桶 2（`preview1440`）内加前缀子配额混放原图**：不采纳。原图与 1440 预览尺寸相差两个数量级，桶内混放需引入业务前缀判断与双重淘汰逻辑，既破坏纯字节 LRU 简洁性又易误驱逐 1440 与实况伴随短片。
- **批量保存 / 批量分享全部经过桶 4 中转**：不采纳。低配机桶 4 仅 30 MiB，30–50 张批量任务会在同一批次尚未交付前就将前几张原图逐出，导致分享缺图或反复重下。
- **用 60 秒轮询或后台全量扫相册维护本机直读索引**：不采纳。60 秒盲区会导致保存后或 M3 释放空间后界面长时间显示错误归属态，后台全量扫描则带来高电量与隐私权限弹窗风险；事件驱动增量更新 + 读时单条惰性验活开销接近零且实时准确。
- **桌面端将 `ppf-decoder` 解出的 4K 高清图落盘缓存到 `.ppf/thumbs`**：不采纳。会直接打破电脑端 1x 占盘红线并触发 `check-disk-growth.py` 违规；3–5 张进程内存 LRU 已足够覆盖连续放大看图，关闭即零残留。
