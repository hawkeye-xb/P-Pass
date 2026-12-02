# 0.14（M2.5 + M3 合并）核心协议与手机安全释放空间护栏技术方案

- 状态：提议
- 日期：2026-12-02
- 关联：#2247（本方案追踪）、#847（视频边下边播）、#156（视频预览默认静音）、#151（inode 身份缓存）、#1732（照片查看与清理一体化）、#2145（0.13 M1 终局底座）

## 结论

在保持线协议 `PROTO_VER = 3`（向后兼容可选字段 + `Hello.capabilities` 协商）与桌面 1x 物理原文件布局不变的前提下，合并定稿 0.14（M2.5 + M3）四大核心支柱，供产品负责人拍板后分阶段拆卡：

1. **视频 Range 边下边播（#847 + #156）**：基于 `iroh-blobs` `ChunkRanges` 与 16 KiB BLAKE3 块组校验在 `crates/transport` 提供可取消、支持 `moov` 在尾随机读的 `VideoRangeStream`；Android 经 Media3 `IrohRangeDataSource` 桥接，iOS 采用进程内只读 `127.0.0.1:0` 回环 HTTP Range 桥接（带随机路径令牌，零外联/零 ATS 例外）；两端末尾退出即回收会话分片，视频默认静音并配手动开声开关，「保存/分享」仍走完整原文件下载。
2. **iPhone Live Photo 成对上传与全端播放**：扩展 `PHAsset` `.photoLive` 采集静图 + 配对 MOV，复用 M1 `asset_pair` 表与 `FlowFetchRequest` 预留字段（新增 `pair_primary_hash` / `pair_kind`、`AssetMeta.companion_hash`）；桌面按 1x 同目录同词干摆放并在时间线折叠伴随项只显示 1 条；对存量已备份静图提供幂等补传 MOV；三端补齐原生/角标播放与 iOS 完整还原。
3. **电脑端实盘 `stat` 验真（`asset.verify_present`）**：绝不凭手机或桌面 SQLite 账本（含现有只查库的 `backup.presence`）删除手机原图；新增 `Member` 专用批量实盘 `stat` 接口（每批 1–100 项，衔接 #151 `fs_dev`/`fs_ino`/`fs_mtime_ns` 缓存免全盘重算 hash），严格 fail-closed，任一非 `verified` 或磁盘异常绝不放行删除。
4. **手机安全释放空间五道护栏（M3 核心）**：叠加「iCloud 联动删除强提示与二次确认、Android 8–10（API 26–29）屏蔽一键释放、外部素材文件夹硬隔离、编辑后内容变化剔除重入队、回收站恢复按 BLAKE3 hash 零重传去重」，且只走系统 30 天回收站，绝不永久直删。

## 背景

1. **大视频 download-then-play 阻塞（#847 / #156）**：Android（`VideoScreen.kt` / `VideoPlayback.kt`）与 iOS（`MediaViewer.swift` / `LiveTimeline.swift`）当前播放电脑视频前须经 `asset.blob_ticket` + `fetch_blob` 下载完整原文件到缓存目录（并要求 2x + 64 MiB 预检空间），数百 MB 视频起播漫长且默认带声。底层 `crates/transport/src/blobs.rs` 已有基于 `ChunkRanges` + 16 KiB `GROUP_BYTES` 的 `fetch_byte_ranges` 能力，但尚未封装为面向播放器的流式随机读接口；另核实 `Blobs::push` 当前调 `add_path` 导入文件，面向大视频直出须确认为引用模式（`ImportMode::TryReference`）以免临时破坏桌面 1x 占盘。
2. **Live Photo 仅备份静图**：M1（[013 M1 方案](2026-11-30-013-m1-foundation.md)）已建 `asset_pair` 表与 `FlowFetchRequest.pair_group_id/pair_role` 预留字段，但 iOS `OriginalSource.swift` `selectOriginalResource` 仍明确丢弃 `.pairedVideo`，且 `asset_repo.rs` `timeline_page_filtered` 尚未折叠 `companion_hash`，缺少成对入库、老图补传与三端播控契约。
3. **缺实盘验真与防误删护栏（#151 / #1732）**：现有 `backup.presence`（`crates/daemon/src/backup.rs`）只查 SQLite 索引不碰磁盘，电脑原文件被删或外接盘拔出后仍可能返「存在」；同时 Android `minSdk = 26` 包含无系统回收站的 Android 8–10，iOS 开启 iCloud 照片时删除会联动清空全账号设备，均须先立核心协议与硬护栏再开代码卡。

## 决定

### 1. 协议增量与错误/状态枚举（`crates/proto`，保持 `PROTO_VER = 3`）

所有新增均采用向后兼容可选字段（`#[serde(default, skip_serializing_if = "Option::is_none")]`）与能力协商，不抬升 `PROTO_VER`：

- **`Hello.capabilities`（`crates/proto/src/msgs.rs` + `crates/daemon/src/router.rs` `SERVER_CAPABILITIES`）**：新增 `"video.range.v1"`、`"livephoto.v1"`、`"asset.verify_present.v1"`。
- **`FlowFetchRequest` & `AssetMeta`（`crates/proto/src/msgs.rs` + `crates/transport/src/mobile_ffi.rs` + 双端 `Proto.kt` / `Messages.swift`）**：
  - `FlowFetchRequest` 复用既有 `pair_group_id`、`pair_role`（`"primary"` | `"companion"`），新增可选 `pair_kind: Option<String>`（默认 `"live_photo"`）与 `pair_primary_hash: Option<String>`（上传伴随 MOV 时显式绑定主静图 64-hex BLAKE3，支撑跨重连与存量补传）。
  - `AssetMeta` 复用既有 `pair_id`、`pair_role`，新增可选 `companion_hash: Option<String>`（主静图携带 64-hex 伴随视频哈希）与 `pair_kind: Option<String>`（`"live_photo"` | `"motion_photo"`），避免时间线页二次 N+1 查询。
- **实盘验真 RPC `asset.verify_present`（`methods::ASSET_VERIFY_PRESENT`）**：
  - 鉴权：`crates/daemon/src/authz.rs` 仅放行 `Role::Member`（`Viewer` 拒 `RoleForbidden`，未配对拒 `NotPaired`）；帧上限沿用 `crates/daemon/src/frame_limits.rs` `METHOD_FRAME_DEFAULT`（64 KiB，单批 ≤ 100 项约 12 KiB）。
  - 请求 `AssetVerifyPresentRequest`：`{ items: Vec<AssetVerifyItem> }`，强制 `1 <= items.len() <= 100`（越界或非法 64-hex 拒回 `INVALID_REQUEST` / `bad_request`）。每项 `AssetVerifyItem` 含 `hash: String`、`expected_bytes: Option<u64>`、`companion_hash: Option<String>`、`companion_expected_bytes: Option<u64>`。
  - 响应 `AssetVerifyPresentReply`：`{ library_id: String, checked_at_ms: i64, results: Vec<AssetVerifyResult> }`；每项 `{ hash: String, status: VerifyStatus, actual_bytes: Option<u64> }`，其中 `VerifyStatus`（`snake_case`）枚举：

| `VerifyStatus` | 判定条件 | 手机释放侧处置（fail-closed） |
|---|---|---|
| `verified` | 索引存在 + 路径限域在库根内 + 实时 `stat` 为非空普通文件 + 字节数等于索引与 `expected_bytes` +（如含 `companion_hash`）配对视频同步通过 + inode/内容未漂移 | 唯一允许进入待释放集合的状态 |
| `missing` | 索引无此项（含 `supersede` 别名目标缺失），或磁盘文件不存在 / 非普通文件 / 0 字节 | 禁止删除；从候选集剔除并标需校准 |
| `size_mismatch` | 磁盘文件存在但字节数不匹配，或 `mtime`/inode 变动且内容复验不符 | 禁止删除；剔除并提示电脑副本已变更 |
| `companion_missing` | 主静图通过但 Live Photo 配对视频缺失或大小不符 | 禁止删除整张 Live Photo，防丢失动态部分 |
| `library_unavailable` | 电脑处于 `library_missing` / `relocating` 或 `stat` 报卷 IO 错误 | 立即中止整批释放，绝不继续 |
| `unauthorized` | 会话权限收回或请求归属不合法（顶层 `authz` 仍回 `NOT_AUTHORIZED`） | 立即中止整批释放并走配对态处理 |

### 2. SQLite Schema 增量（桌面 `0017` + iOS `OrderStore`）

- **桌面端 `crates/storage/migrations/0017_014_inode_and_verify.sql`**（衔接 #151，不改已有列语义）：
  - `ALTER TABLE asset ADD COLUMN fs_dev INTEGER;`、`fs_ino INTEGER;`、`fs_mtime_ns INTEGER;`（均允许 `NULL`，存量库零停机升级；Windows 可留 `NULL` 或映射卷序列号+文件索引）。
  - 新增部分索引 `CREATE INDEX idx_asset_fs_id ON asset(fs_dev, fs_ino) WHERE fs_dev IS NOT NULL AND fs_ino IS NOT NULL;`，供 `reconcile`/`watcher` 与 `asset.verify_present` 快速命中。
  - `crates/storage/src/asset_repo.rs` `timeline_page_filtered` 增加 `AND NOT EXISTS (SELECT 1 FROM asset_pair p WHERE p.companion_hash = a.hash)`，保证配对视频不作为独立项出现在图库与相册网格中；`source_repo.rs` `asset_meta_extras` 同步回填 `companion_hash` 与 `pair_kind`。
- **iOS 侧 `OrderStore.swift`（`backup-orders.db`）**：按产品硬规矩（iOS 无对外用户，本地格式直接演进），新增 `companion_orders(primary_media_id TEXT PRIMARY KEY, source_version TEXT NOT NULL, primary_hash TEXT NOT NULL, companion_hash TEXT, state TEXT NOT NULL, updated_at_ms INTEGER NOT NULL)`，专管 Live Photo 配对 MOV 上传与存量幂等补传，不破坏主静图 `orders` 计数口径。

### 3. 支柱一：视频 Range 边下边播（#847 + #156 默认静音）

- **Rust 传输内核（`crates/transport/src/{blobs,mobile_ffi}.rs`）**：
  - 核查并改造 `Blobs::push`（服务侧 `asset.blob_ticket`）：大文件导入须优先采用 `ImportMode::TryReference` 零拷贝引用 `originals/` 原文件，避免为播放把数百 MB 视频复制进 `.ppf/blobs` 破坏桌面 1x 占盘。
  - 新增 UniFFI 对象 `VideoRangeStream`（由 `CtrlClient::open_video_range_stream(ticket, declared_bytes, segment_dir, window_bytes, stall_ms)` 创建）：
    - 首次打开拉取 `ChunkRanges::last_chunk()` 核验 BLAKE3 总长度 `== declared_bytes`（防超声明大小）；
    - `read_range(offset, len, cancel)` 按 `GROUP_BYTES = 16 KiB` 对齐并做 256–512 KiB 顺序预读，完整支持 MP4 `moov` 在文件末尾的「先读尾、再读头」随机读；
    - 新 seek 抵达时自动触发旧请求 `CancellationToken` 取消在飞 QUIC 拉取，优先拉取当前点位块组，复用 NET-29 `drive_with_stall`（默认 20s 无字节即断重拨）。
    - 分片滑动窗口默认上限 `min(64 MiB, 桶 3 配额)`，会话 `close()` 时立即关闭连接并删除该会话子目录。
- **Android 接入（Media3 ExoPlayer 1.9.4）**：
  - 新增 `IrohRangeDataSource : BaseDataSource`（`apps/android/.../ui/IrohRangeDataSource.kt`），映射 `DataSpec(position, length)` 到 `VideoRangeStream.read_range`；
  - `VideoPlayback.kt` / `VideoScreen.kt` 新增 `VideoSource.RemoteStream`，优先直读本机 URI，远端直接进 `ExoPlayer` + `DefaultMediaSourceFactory` 流式起播；默认 `player.volume = 0f`（#156）并在控制栏提供静音切换按钮；`DisposableEffect.onDispose` 立即释放播放器与流句柄。
- **iOS 接入方案对比与推荐**：
  - 对比 `AVAssetResourceLoaderDelegate`（自定义 scheme）与进程内 `127.0.0.1:0` 只读 HTTP Range 服务（见下节备选）：**推荐在 `crates/transport/src/mobile_ffi.rs` 内置轻量 `LoopbackRangeServer`**（由 `VideoRangeStream::start_loopback_http(ext)` 启动）：
    - 仅监听 `127.0.0.1:0`（随机端口），拒绝非 loopback 对端；URL 带 128-bit CSPRNG 一次性路径令牌 `http://127.0.0.1:<port>/<token>/media.<ext>`，仅放行 `GET`/`HEAD`；
    - 标准实现 `206 Partial Content`、`Accept-Ranges: bytes`、`Content-Range`、`Content-Length`、`Content-Type`，原生适配 `AVPlayer` 首包 `Range: bytes=0-1` 探测、尾部 `moov` 读取及拖动断连即取消在飞 `ChunkRanges`；
    - **合规**：iOS ATS 默认豁免 `127.0.0.1` 回环明文 HTTP，**无需**修改 `Info.plist` 加 `NSAllowsArbitraryLoads`；Rust 侧用 `tokio::net::TcpListener::bind("127.0.0.1:0")` 不引入 `reqwest`/`hyper`、不触发 `tools/check-egress.py` 外联规则（且单向只回环不出网）；
    - 落点：`MediaViewer.swift`（`VideoPlaybackModel` + `InlineVideo` 初始化 `player.isMuted = true` 满足 #156 并配声音开关）、`LiveTimeline.swift`（新增流式会话接口；`original()` 保持完整原文件下载供「保存/分享」专用）。
- **占盘 1x 与清理**：两端流式会话目录均落在既有桶 3（iOS `Caches/ppass-cache-video-segments/`、Android `cacheDir/cache-video-segments/`，均已在 `DisconnectManifest` 登记），退出播放器即删会话目录，冷启动清扫残留子目录，确保退播后无视频文件留存。

### 4. 支柱二：iPhone Live Photo 成对上传与全端播放

- **成对采集与上传（iOS → Desktop）**：
  - `apps/ios/Packages/PPassMedia/Sources/PPassMedia/Originals/OriginalSource.swift` 扩展识别 `asset.mediaSubtypes.contains(.photoLive)`，同时解析主静图（`.fullSizePhoto` 优先否则 `.photo`）与配对视频（`.fullSizePairedVideo` 优先否则 `.pairedVideo`），分别流式计算 BLAKE3 哈希。
  - 上传顺序为**先主静图、后配对视频**：主静图走既有 `flow.offer`（带 `pair_group_id`、`pair_role = "primary"`、`pair_kind = "live_photo"`）；主静图 `CONFIRMED` 拿到 `primary_hash` 后，若桌面声明 `"livephoto.v1"`，再发配对 MOV（带 `pair_role = "companion"`、`pair_primary_hash = primary_hash`）。
- **桌面 1x 摆放、去重与灾备不拆散**：
  - `crates/core-index/src/ingest.rs` `place_blocking` 收到 `pair_role == "companion"` 且主静图存在时，优先落盘在与主静图**同目录、同词干**位置（如 `originals/<dev>/2026/12/IMG_1234.HEIC` 与 `IMG_1234.MOV`，重名按 `-1` 退避），绝不硬链/软链/复制；若该 MOV 的 BLAKE3 已存在库中（去重快路），不写第二份物理文件，仅幂等 `upsert_asset_pair`。
  - 灾备重建：`albums_snapshot.rs`（`.ppf/albums.json`）可选增记 `pairs` 快照，同时 `rebuild.rs` 支持依据同目录同词干 + Apple QuickTime `com.apple.quicktime.content.identifier` / EXIF `ContentIdentifier` 兜底重建 `asset_pair`，防止删索引后拆散为两项。
- **存量老图幂等补传**：握手见 `"livephoto.v1"` 时，iOS 扫描已 `CONFIRMED` 且为 `.photoLive`、但在 `companion_orders` 中未确认的资产，**仅上传配对 MOV** 并携带原 `primary_hash`，绝不重传主静图字节；重复补传在桌面 `upsert_asset_pair` 天然幂等。
- **三端播放与还原**：
  - **iOS**（`MediaViewer.swift`、`LiveMedia.swift`）：图库与相册只展 1 项并标 `LIVE` 角标；本机命中直读 `PHLivePhoto`，仅电脑态按需拉静图 + 配对 MOV（2–5 MB，入桶 2）用 `PHLivePhoto.request(withResourceFileURLs:...)` 合成在 `PHLivePhotoView` 播放；「保存到相册」经 `PHAssetCreationRequest` 同时写入 `.photo` + `.pairedVideo` 还原完整 Live Photo。
  - **Android**（`PhotosScreen.kt` / `MediaViewerState.kt`）：展示静图首帧 + `LIVE` 角标，点击角标或长按原位叠加 ExoPlayer 静音（可开声）播放配对 MOV，播完/松手切回静图。
  - **Desktop**（`PhotoViewer.svelte`、`apps/desktop/src-tauri/src/lib.rs`）：复用 `allow_media_scope(companion_hash)` 单文件授权，展示静图 + `LIVE` 角标，悬停/点击角标原位 `<video muted playsinline>` 播放 MOV。

### 5. 支柱三：电脑端实盘 `stat` 验真实现与 #151 衔接

- **实现落点**：`crates/daemon/src/query.rs`（新增 `verify_present`）与 `crates/daemon/src/router.rs`（分发 `asset.verify_present`）。
- **逐项验真流程**（在 `spawn_blocking` 中执行磁盘 `stat`，不阻塞异步事件循环）：
  1. 先查桌面库状态（`library_missing` / `relocating`）→ 任一异常整批直接判 `library_unavailable`；
  2. 查索引 `get_asset(hash)`（若无则查 `alias_target` 兼容 `#851` `supersede` 替换后的新哈希），索引无记录 → `missing`；
  3. 调 `core_index::resolve_in_library` 校验路径不逃逸库根（禁软链越界），再执行实时 `std::fs::metadata`（`stat`）：不存在 / 非普通文件 / `len == 0` → `missing`；`len != asset.bytes` 或 `expected_bytes.is_some_and(|e| e != len)` → `size_mismatch`；
  4. **衔接 #151 inode 缓存**：若 `asset` 已存 `(fs_dev, fs_ino, fs_mtime_ns)` 且与本次 `stat` 完全一致 → 直接判过（**零内容读盘、免重算 BLAKE3**）；若 `len` 相等但 `(fs_dev, fs_ino, fs_mtime_ns)` 变化或尚未落库 → 对该文件单次校验 BLAKE3（限批预算内；哈希一致则回写最新 `(fs_dev, fs_ino, fs_mtime_ns)`，不一致判 `size_mismatch`，超时/IO 错判 `library_unavailable`）；
  5. 若请求带 `companion_hash`（Live Photo），对伴随视频按步骤 2–4 同等验真，未通过则整项判 `companion_missing`。

### 6. 支柱四：手机安全释放空间五道护栏（M3 核心）

| 护栏 | 风险根因 | 硬性技术措施与代码落点 |
|---|---|---|
| **1. iCloud 强提示** | 开启 iCloud 照片时 `PHAssetChangeRequest.deleteAssets` 会同步清空 iCloud 及同账号所有苹果设备，且纯云端占位不省本机空间 | iOS 复用 `PhotoKitOriginalSource.isLocal(_:)` 自动排除 `isLocal == false` 纯云端占位项（不进默认释放清单）；无论是否检出云端占位，进入释放确认前**必须展示不可跳过的 iCloud 联动删除强提醒 + 显式勾选确认**，随后再唤起系统 `deleteAssets`（移入 30 天最近删除）。 |
| **2. Android 8–10 屏蔽** | `minSdk = 26`，API 26–29 缺乏 Android 11+ `MediaStore.createTrashRequest`，调 `ContentResolver.delete` 会永久直删 | 通过 `Build.VERSION.SDK_INT < Build.VERSION_CODES.R` 双重判断，在 Android 8–10 **完全隐藏/禁用一键释放入口**，仅展示不支持回收站的说明；API 30+ 仅允许调用 `MediaStore.createTrashRequest(..., true)` 进 30 天回收站。 |
| **3. 素材文件夹隔离** | Android SAF（`FOLDER_VOLUME` / `FolderRegistry` bit 62 ID）与 iOS `FolderMediaSource`（`folder:` 前缀）均无 OS 回收站 | 候选集构造器在数据层硬过滤，仅纳入系统相册 `CONFIRMED` 条目；所有 `folder:` / `FOLDER_VOLUME` 条目永不入候选集，界面仅显示已备份核对态。 |
| **4. 编辑后变化剔除** | 备份后用户在相册裁剪/滤镜编辑，本地已变但新版本未备份，误删会永久丢编辑稿 | 筛选期与删除前二次重查本地 `sourceVersion`（iOS `OriginalContentReader.read`，`degraded == true` 一律保守剔除；Android `sourceVersionOf(dateModified, size)` + 拦截 `location_redacted == 1` 未升级行），凡与 `OrderStore` `CONFIRMED` 行不符立即剔除出释放集并触发增量重传。 |
| **5. 回收站恢复去重** | 30 天内从回收站恢复或批量存回相册时，OS 分配新 `localIdentifier` / `MediaStore._ID`，易触发重复上传 | 新本地 ID 算出 BLAKE3 `content_hash` 后，先命中 `orders_content_hash` + 桌面 `complete_duplicate_flow_grant`（`has_durable_copy == true` 零字节快路），回写新 `media_id` 为 `CONFIRMED` 并更新 `asset_source`，**零字节重传、桌面占盘维持 1x**。 |

## 理由

- **本质保证**：看视频与删原图都必须守住「1x 占盘、端到端 BLAKE3 内容真值、零不可逆误删」三条底线。视频流式直接在 `iroh-blobs` 校验层按 16 KiB 块组拉取，免去服务端转码切片；删原图把真值从「手机/桌面数据库缓存」升级为「电脑实盘实时 `stat` + inode/内容核验 + OS 30 天回收站」，把单点失误挡在物理删除之前。
- **标准对齐**：视频流遵循 HTTP/1.1 Range（RFC 9110）与 Media3 `DataSource` 规范；清理遵循 Android 11+ Scoped Storage `createTrashRequest` 与 Apple PhotoKit `PHAssetChangeRequest` 回收站模型；Live Photo 对齐 Apple `PHLivePhoto` 双资源组合与 `ContentIdentifier` 语义。
- **可控偏离**：iOS 放弃 `AVAssetResourceLoaderDelegate` 改用 Rust 进程内回环 HTTP Range 桥接，是因为前者对大视频随机 `moov` 探测与字节分块存在版本兼容顽疾，而回环 `127.0.0.1:0` + 随机路径令牌既完全隔离网络出口，又能与 Android 共用一套 Rust `VideoRangeStream` 状态机。

## 后果

### 1. 代码落点与占盘 1x / 门禁审计

| 模块 | 关键文件 | 改动与门禁审计 |
|---|---|---|
| 核心协议（人控） | `crates/proto/src/msgs.rs`、`crates/daemon/src/{authz,frame_limits,router}.rs`、双端 `Proto.kt` / `Messages.swift` | 增量可选字段与 `asset.verify_present`；维持 `PROTO_VER = 3` |
| 传输与 FFI（人控） | `crates/transport/src/{blobs,mobile_ffi}.rs` | `Blobs::push` `TryReference` 核查；`VideoRangeStream` + `LoopbackRangeServer`（`127.0.0.1:0`，不触碰 `tools/check-egress.py` 外联规则，无新增 `.ppf/` 目录） |
| 存储与索引（人控） | `crates/storage/migrations/0017_014_inode_and_verify.sql`、`crates/storage/src/{asset_repo,source_repo}.rs`、`crates/core-index/src/{ingest,rebuild,albums_snapshot}.rs` | `fs_dev/fs_ino/fs_mtime_ns` 列；时间线隐藏 `companion_hash`；同目录同词干 1x 落位；`.ppf/albums.json` 复用既有 `tools/disk-growth-registry.txt` 登记 |
| 手机与桌面端（盯梢/人控） | Android `VideoScreen.kt` / `VideoPlayback.kt` / `IrohRangeDataSource.kt` / 清理模块；iOS `MediaViewer.swift` / `LiveTimeline.swift` / `OriginalSource.swift` / `OrderStore.swift` / 清理模块；Desktop `PhotoViewer.svelte` / `src-tauri/src/lib.rs` | 复用桶 3（退播即删，E3 必测 `du -sh`）；默认静音；五道护栏与释放闭环 |

### 2. 非目标边界与风险矩阵

- **0.14 明确不做**：① 桌面端不做删除原图；② 手机端不做绕过系统回收站的永久删除；③ 不做服务端 HLS/DASH 转码切片缓存；④ Android 私有 Motion Photo 保持原文件无损与静图浏览，暂不强拆尾部 MP4。
- **风险与缓解**：① 大视频 `Blobs::push` 若未走 `TryReference` 会导致桌面临时 2x 占盘 → Phase A 首卡必带 `du -sh` 与引用模式反证测试；② `asset.verify_present` 若退化为只查 SQLite 会导致删最后一份副本 → 必带反证测试（电脑物理删原文件但未对账，验真必返 `missing`）；③ 释放流程中电脑突然断连或部分文件被编辑 → 严格「整批先验真再唤系统弹窗 + 删前二次核对 `sourceVersion`」，绝不边验边删；④ 迁移 `0017` 与既有 `is_schema_newer_than_binary` 一致，回滚只需保留升级前 `index.sqlite` 备份，原文件目录无破坏。

### 3. M2.5 → M3 分阶段拆卡路线图

1. **阶段 A（M2.5 协议与流式底座 · 人控）**：`0017` 迁移 + `proto` 扩展 + `Blobs::push` 零拷贝引用 + `VideoRangeStream` / `LoopbackRangeServer` UniFFI。
2. **阶段 B（M2.5 播放与 Live Photo · 盯梢）**：Android `IrohRangeDataSource` + 默认静音（#847/#156）；iOS `AVPlayer` 回环流式 + 默认静音；iOS Live Photo 成对采集与存量补传；三端 Live Photo 播放与还原。
3. **阶段 C（M3 实盘验真与安全释放 · 人控+盯梢）**：Daemon `asset.verify_present` + #151 inode 联动；手机端五道护栏释放引擎与回收站恢复去重；看/删一体入口 UI 与真机反证验收。

### 4. 待产品负责人拍板清单（二选一 + 推荐）

| # | 取舍点 | 选项 A（推荐） | 选项 B |
|---|---|---|---|
| D1 | 退出视频播放器后桶 3 分片处置 | 退出即删该视频分片目录（严守 #847 验收「不留视频文件」与 1x 占盘） | 按桶 3 LRU 配额保留近期分片（重播秒开，但常驻额外空间） |
| D2 | 释放空间默认防误删保护范围 | 默认保护「最近 30 天」与「系统已收藏」项（默认不勾选，允许手动取消） | 默认全选全部已验真项，仅靠清单页人工核对 |
| D3 | iOS 检出 iCloud 照片时的策略 | 自动排除纯云端占位项（`isLocal == false`），对其余项强制不可跳过提醒 + 二次勾选后允许释放 | 只要检出任意云端占位项，直接屏蔽整机一键释放 |
| D4 | 单批验真遇「部分项非 `verified`」 | 自动剔除未通过项并明示跳过数量，仅放行其余 `verified` 项（库不可用仍整批中止） | 批次内只要有任意 1 项未通过即中止整批释放 |

## 备选

- **备选 1：iOS 使用 `AVAssetResourceLoaderDelegate` 自定义 URL Scheme 实现边下边播**：不采纳。`AVURLAsset` 在该代理下对 `moov` 探测常发整段无界请求且在 HEVC/MOV 封装与不同 iOS 版本下行为不一致，调试与兼容成本高；进程内 `127.0.0.1:0` 回环 HTTP Range 服务贴合 `AVPlayer` 原生路径且可由 Rust 统一实现与单测覆盖。
- **备选 2：复用现有 `backup.presence` 直接作为释放空间前的存在性校验**：不采纳。`backup.presence` 只查 SQLite `asset` 表、不碰磁盘，无法拦截电脑端刚被删除或外接盘掉线的原文件，存在误删全网最后一份副本的致命风险。
- **备选 3：Android 8–10 降级为 `ContentResolver.delete` + 弹窗警告**：不采纳。无 30 天回收站兜底的批量永久删除违背安全释放红线，宁可屏蔽并引导用户在系统相册手动处理。
- **备选 4：桌面端为视频流式播放预转码 HLS/DASH 切片缓存**：不采纳。引入额外持久化转码产物违背「占盘 1x」与低后台功耗原则。
