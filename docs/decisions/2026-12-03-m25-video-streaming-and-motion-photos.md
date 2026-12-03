# 0.13 M2.5 视频边下边播、三桶缓存补齐与统一动态照片技术方案

- 状态：已采纳（产品负责人 2026-12-03 拍板采纳，排入 0.13 M2.5 里程碑推进）
- 日期：2026-12-03
- 关联：#2247（本方案追踪）、#847（视频边下边播）、#156（视频预览默认静音）、#1732（照片查看与清理一体化）、#2145（[0.13 M1 终局底座](2026-11-30-013-m1-foundation.md)）

## 结论

本方案从原 M2.5+M3 合并草稿拆出，专注落盘 **M2.5 核心查看与动图闭环**（M3 电脑实盘 `stat` 验真与手机安全释放空间另立独立技术方案，互不阻塞）。在维持线协议 `PROTO_VER = 3` 与电脑端 1x 占盘前提下，推进三大支柱：

1. **视频 Range 边下边播（#847 + #156，零新增第三方依赖）**：复用 `iroh-blobs` `fetch_byte_ranges` 与 16 KiB BLAKE3 块组校验在 `crates/transport` 提供支持任意拖动抢占取消的 `VideoRangeStream`；Android 接入现有 Media3 `ExoPlayer` 自定义 `IrohRangeDataSource`，iOS 采用 `tokio` 进程内只读 `127.0.0.1:0` 回环 HTTP Range 桥接 `AVPlayer`（切后台或切网回前台自动重连恢复）；电脑端确认 `ImportMode::TryReference` 零拷贝直读原文件，退播分片归桶 3 有界管理，视频默认静音并配开声开关。
2. **三桶有界缓存接口补齐（不新增第 4 桶）**：确立「动图 2–5 MiB 短片段归桶 2、长视频流分片归桶 3」分工，补齐双端 `ThreeBucketCache` 对 Rust 落盘视频分片的扁平计量、对称外部写入登记以及活跃播放保护名单。
3. **统一动态照片抽象 `MotionClip(blob_hash, offset, length, kind)`**：以同一只读协议与三端 UI 抽象兼容 **iPhone Live Photo**（同目录同词干双文件）与 **Android 标准 Motion Photo**（原文件 1x 不拆开，解析 XMP Motion Photo 1.0 与旧版 `MicroVideoOffset` 并校验合法 MP4 `ftyp` 盒子）；存量 iPhone 实况照片接入现成真图流式备份通道，连家里 Wi-Fi 自动后台补传 MOV。

## 背景

1. **大视频起播阻塞（#847 / #156）**：Android（`VideoScreen.kt`）与 iOS（`MediaViewer.swift` / `LiveTimeline.swift`）当前播放电脑端大视频仍须先下载完整原文件，数百 MB 视频等待漫长且默认带声；同时 `crates/transport/src/blobs.rs` 虽有 `fetch_byte_ranges`，但 `Blobs::push` 与播放器之间尚无流式随机读封装，且需核实原视频入 `iroh-blobs` 走引用模式并控制临时引用/outboard 增长。
2. **三桶缓存存在 3 处接口缺口**：双端已落地 `ThreeBucketCache`（桶 1 `256px` 40%/600 MiB、桶 2 `1440` 30%/450 MiB、桶 3 视频分片 30%/450 MiB，低空间 `< 1 GB` 按桶 3→桶 2→桶 1 淘汰），但当前仅按单个小文件整体读进内存设计，存在：① 不扫描子目录导致子目录分片无法计容与淘汰；② iOS 缺少对称的「Rust 外部写盘登记」入口；③ 缺少「当前正在播放的视频」防 LRU 误删保护。
3. **动态照片双端格式差异与真图红线**：iOS `OriginalSource.swift` 当前丢弃 `.pairedVideo`，Android Motion Photo 只存原文件、无法在三端播放。此外若仅按 XMP 标签打 `LIVE` 角标，经社交软件压缩截断尾部 MP4 的图片会报假错误；而存量 iPhone 实况补传必须拿回真 MOV 才能标记完成，不能影响未来 M3 释放空间时的数据安全。

## 决定

### 1. 支柱一：视频 Range 边下边播（#847 + #156，零新增依赖）

- **Rust 传输与 1x 占盘约束（`crates/transport/src/{blobs,mobile_ffi}.rs`）**：
  - 核查并锁定服务侧 `Blobs::push` 采用 `ImportMode::TryReference` 零拷贝引用 `originals/` 原视频（落地首卡必带播放 1 GB 视频前后 `du -sh` 反证）；为临时 blob tag 与 `.ppf/blobs` outboard 建立有界上限与按需回收清理，登记入 `tools/disk-growth-registry.txt`。
  - 新增 UniFFI 对象 `VideoRangeStream`（由 `CtrlClient::open_video_range_stream` 创建）：首帧校验 `ChunkRanges::last_chunk()` 总长度等于声明大小；`read_range(offset, len, cancel)` 按 16 KiB `GROUP_BYTES` 对齐，允许播放器先读文件头或尾部 `moov` 索引表并仅向后顺延预读 256–512 KiB（绝不后台拉全片）；任意进度条拖动立即触发旧请求 `CancellationToken` 抢占取消在飞 QUIC 拉取，全部带宽服务最新点位。
- **双端播放器接入与后台恢复**：
  - **Android**：复用仓内已有 `androidx.media3:media3-exoplayer:1.9.4`，新增约 80 行 `IrohRangeDataSource : BaseDataSource` 直连 `VideoRangeStream.read_range`；默认 `player.volume = 0f` 并配静音切换。
  - **iOS**：在 `crates/transport/src/mobile_ffi.rs` 内用既有 `tokio` 绑 `127.0.0.1:0` 实现轻量只读回环 HTTP `206 Partial Content` 服务（128-bit 随机路径令牌，仅放行 `GET`/`HEAD`，零 ATS 例外且不触发 `tools/check-egress.py` 外联规则）喂给原生 `AVPlayer`；默认 `player.isMuted = true`。**切后台或切网恢复**：回前台检测到回环端口或传输通道被系统挂起时，自动重建流会话并 seek 回当前秒数，复用已写入桶 3 的分片。
  - **保存与分享**：继续走完整原文件下载通道，保证用户存回本机的是完整无损视频。
- **跨端编码兼容与未来按需转码演进边界**：
  - M2.5 采用原文件直出，不做入库预转码（守住 1x 占盘）。播放器遇到不支持的编码（如旧设备或无扩展的 Windows 遇到 10-bit HEVC / 杜比视界）时捕获解码错误，明确提示「当前设备不支持直接播放该视频格式，可保存原文件后用系统播放器打开」，不误报网络失败；M2.5 落地 E3 必拿 iPhone 17e、三星 S24 Ultra、Mac、Windows 四台真机互拍 4K 杜比视界与常规视频摸底。
  - **按需实时转码预留（不阻断 M2.5）**：如真机摸底或后续版本确认需要兼容全端播放，桌面端不直接复用一次性 4–30s 超时的 `ppf-decoder` / `ppf-video-decoder` 进程，而是**复用同一套 `platform::isolated` 沙箱隔离与看门狗底座**新建长生命周期流式硬编子进程：仅在播放端不兼容时按需把原文件实时硬件转码为 H.264 推流，退播即杀清零，绝不落永久副本。

### 2. 支柱二：三桶有界缓存接口补齐（不新增第 4 桶）

- **分工规则（正式拍板 D1）**：
  - 桶 1（缩略图 40%/600 MiB）：不变。
  - 桶 2（大图 30%/450 MiB）：除 `1440` 大图与临时原图外，**收纳动态照片 2–5 MiB 短片段**（包括 iPhone 配对 MOV 与按偏移拉取的 Android 动图尾部 MP4）。
  - 桶 3（视频流分片 30%/450 MiB）：退出视频播放后**保留在桶 3 按 450 MiB 上限执行有界 LRU 淘汰**，空间不足 `< 1 GB` 时按「桶 3 → 桶 2 → 桶 1」最先清空，断开电脑或用户手动清理缓存全清。
- **补齐双端 `ThreeBucketCache` 3 个真实接口缺口**（`ThreeBucketCache.swift` & `ThreeBucketCache.kt`）：
  1. **扁平固定粒度分片计量**：桶 3 视频流缓存按固定约 1–2 MiB 分片文件（`<hash>_<seg>.seg`）或目录级整体条目直接落在桶 3 根目录，确保 `usedBytes` 与 LRU 扫描精确计量并可单个/整部淘汰。
  2. **双端对称外部写入登记**：iOS 补齐与 Android `onFileWritten` 对称的 `registerExternalWrite(bucket:key:)`，允许 Rust 写完分片后通知缓存管家更新访问序、检查低空间并裁剪配额。
  3. **活跃播放保护名单**：新增 `protect(prefix)` / `unprotect(prefix)`，播放期间保护当前正在观看的视频分片不被同桶 LRU 或低空间跨桶清理误删，退出播放器即解除保护。

### 3. 支柱三：统一动态照片抽象 `MotionClip`（iPhone + Android）

- **统一只读抽象与线协议（维持 `PROTO_VER = 3`）**：
  - `Hello.capabilities` 新增 `"video.range.v1"`、`"livephoto.v1"`；`FlowFetchRequest` 复用既有 `pair_group_id` / `pair_role` 并增选填 `pair_kind`、`pair_primary_hash`。
  - `AssetMeta` 新增选填 `motion_clip: Option<MotionClip>`（`{ blob_hash: String, offset: u64, length: u64, kind: String }`，`kind` 为 `"live_photo"` | `"motion_photo"`），与旧版未知字段安全兼容；时间线主网格不再单独暴露伴随视频项。

| 来源形态 | 电脑端物理存储（严格 1x） | `MotionClip` 映射 |
|---|---|---|
| **iPhone Live Photo** | 同目录同词干双文件（如 `IMG_1234.HEIC` + `IMG_1234.MOV`） | `{ blob_hash: companion_hash, offset: 0, length: mov_len, kind: "live_photo" }` |
| **Android Motion Photo** | 原文件 1x 原样落盘（绝不拆出第二份 MP4） | `{ blob_hash: primary_hash, offset: mp4_offset, length: mp4_len, kind: "motion_photo" }` |

- **Android 标准解析与防假角标验证（`crates/core-media` + `crates/storage/migrations/0017_m25_motion_clip.sql`）**：
  - 迁移 `0017` 为 `asset` 表增可选列 `motion_offset INTEGER`、`motion_bytes INTEGER`、`motion_kind TEXT`（不改动 M1 已有列与 `asset_pair` 语义），并在 `asset_repo.rs` 时间线查询中折叠 `asset_pair.companion_hash`。
  - `core-media` 在入库与索引重建时解析两套公开标准：**Android 11+ Motion Photo 1.0**（XMP `Container:Directory` + `Item:Length`）与旧版 **`GCamera:MicroVideoOffset`**。
  - **防假 `LIVE` 硬校验**：解析出 `(offset, length)` 后必须实测目标位置存在有效 ISO BMFF `ftyp` 盒子且 `offset + length <= file_size`，校验不过一律当普通静图，绝不对微信转发或编辑截断的图片挂假 `LIVE` 角标。
- **iPhone Live Photo 成对上传与存量真图自动补传（已拍板选项 A）**：
  - 新上传：iOS `OriginalSource.swift` 识别 `.photoLive`，先上传主静图拿回 `primary_hash` 后紧跟上传配对 MOV；桌面 `ingest.rs` 落盘同目录同词干并在去重命中时只幂等写 `asset_pair`。
  - 存量补传：`OrderStore.swift` 新增 `companion_orders` 表（本地无对外用户直接演进），当握手见 `"livephoto.v1"` 且用户开启自动备份时，扫描已确认的 `.photoLive` 资产，**完全复用现成原图流式备份通道**（受 Wi-Fi / 电量 / 自动备份总开关约束，接入统一进度与灵动岛提示，`isNetworkAccessAllowed = true` 按张从本机或 iCloud 拉取真 MOV 字节算 BLAKE3，传给电脑确认落盘后立刻删除手机临时文件，没拿到真 MOV 绝不标完成；遇已被编辑成非实况资产标记跳过不卡死队列）。
- **定时对账、灾备重建与三端播控存回**：
  - 定时对账 `Reconcile` 发现电脑 `.MOV` 被手动删/移时清除失效 `asset_pair`，时间线平滑退化为普通静图；删索引 `rebuild` 优先从 `.ppf/albums.json` 快照恢复配对，缺失时按「同目录同词干 + Apple QuickTime/EXIF `ContentIdentifier`」重建苹果配对，并重新扫头恢复 Android 动图偏移。
  - 三端图库展 1 条并标 `LIVE`；本机双端态优先直读系统原生，仅电脑态按 `MotionClip` 复用 Range 能力拉取 2–5 MiB 片段入桶 2（iOS 合成 `PHLivePhotoView` 播放，Android / Desktop 静图叠原位静音播放）；「保存到相册」时 iOS 合成双资源还原真 Live Photo，Android 存回原文件即原生动图。

## 理由

- **本质保证**：把跨系统格式差异收口在电脑 `core-media` 与 `MotionClip` 抽象层，实现「不破坏 1x 占盘、不增服务端转码成本、不写死品牌特例、三端统一播放与存回」；流式观看与动图片段全纳入有界三桶体系，手机端永不失控膨胀。
- **标准对齐**：视频流遵循 HTTP/1.1 Range（RFC 9110）与 `Media3 DataSource`；Android 动图优先对齐 Google XMP Motion Photo 1.0 与 `MicroVideoOffset` 公开标准；流式安全与回环端口复用现有进程隔离与零外联红线。

## 后果

- **拆卡执行路线图（采纳后分 4 卡推进）**：
  1. **卡 1（核心 · 流式传输底座与协议）**：`VideoRangeStream` + `127.0.0.1:0` 回环服务、`Blobs::push` `TryReference` 核查与 `du -sh` 反证、临时 blob 回收登记、`AssetMeta.motion_clip` 与 `Hello.capabilities` 扩展（保持 `PROTO_VER = 3`）。
  2. **卡 2（盯梢 · 三桶接口补齐与双端边下边播）**：`ThreeBucketCache` 3 处缺口补齐、Android `IrohRangeDataSource` / iOS `AVPlayer` 回环接入、默认静音（#156）、切后台重连恢复，以及四台真机 4K 杜比视界/HEVC 兼容性 E3 摸底。
  3. **卡 3（核心 · `MotionClip` 后端与 iOS 成对上传/补传）**：`0017` 迁移、`core-media` 动图标准解析与 `ftyp` 硬校验、`ingest` / `Reconcile` / `rebuild`、iOS 成对上传与存量真图流式补传 MOV（遵守停备红线与灵动岛进度）。
  4. **卡 4（盯梢 · 三端动图播放与还原）**：三端图库折叠 + `LIVE` 角标、桶 2 短片段复用 Range 播放，以及 iPhone `PHLivePhoto` 还原与 Android 单文件原样存回。
- **未覆盖边界与最坏失效**：① M2.5 不含实时转码，无 HEVC 扩展的 Windows 或极老机型播 4K 杜比视界可能提示需保存后用系统播放器打开；② 极少数未使用 Google 公开 XMP 标准的厂商私有安卓动图先以原图留存、看静图，待拿到样本后只在 `core-media` 补识别规则；③ 首次升级连接家里 Wi-Fi 时，存量 Live Photo 用户会产生一次按张后台补传 MOV 流量（仅增量无损、不影响静图）。
- **兼容与回滚**：所有协议扩展为选填字段，老版本忽略新字段继续看静图与普通下载；迁移 `0017` 仅加可空列，原文件目录零变动。

## 备选

- **继续把 M3 安全释放空间与 M2.5 捆绑同一份方案**：不采纳。M3 涉实盘 `stat` 协议、#151 inode 缓存及多条产品确认交互，拆出另立方案可先让视频边下边播与动图闭环立即开工。
- **iOS 禁止 `isNetworkAccessAllowed = true` 补传存量 Live Photo MOV**：不采纳。纯靠本机残留 MOV 会在开过 iCloud 优化存储的设备上漏传大量动态视频，未来做 M3 释放空间时反而可能误删未完整备份的 Live Photo；接入现有受控真备份通道可确保 `CONFIRMED` 等于 100% 真文件落盘。
- **M2.5 入库即全量 FFmpeg 转码代理视频或立即自建实时转码管线**：不采纳。前者破坏 1x 占盘，后者需处理多平台硬解硬编适配而阻塞核心看删闭环；按先原片实测摸底、必时再复用 `platform::isolated` 单开流式转码子进程路径演进最稳。
