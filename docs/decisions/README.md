# 架构决策记录（ADR）

改动核心（`.github/core-paths.txt` 圈住的身份、签名、协议、数据、更新链、门禁）之前，先在这里写一份
ADR，验收人拍板后再拆卡实现。代码注释里出现的 ADR-003、ADR-004、ADR-006 等编号出自早期设计文档，
不在本目录。产品层面的决策仍然记在 `docs/product/` 下。

## 索引

| 日期 | 决策 | 状态 |
|---|---|---|
| 2026-11-02 | [每台测试设备只有一个安装槽](2026-11-02-one-install-per-test-device.md) | 提议 |
| 2026-11-03 | [自动备份规则缓存的到期判据](2026-11-03-flow-rule-cache-sentinel.md) | 已采纳 |
| 2026-11-03 | [onboarding 闸门与「连过这台电脑」判据](2026-11-03-onboarding-gate.md) | 已采纳 |
| 2026-11-05 | [发布链 hdiutil 遇到「Resource busy」时退避重试](2026-11-05-release-hdiutil-busy-retry.md) | 已采纳 |
| 2026-11-06 | [macOS runner 全仓统一 macos-26](2026-11-06-macos-runner-26.md) | 已废弃 |
| 2026-11-06 | [发版闸接进 release.yml：按「[验收] <正式 tag>」找台账](2026-11-06-release-acceptance-gate.md) | 已采纳 |
| 2026-11-06 | [test 版本号自动补丁与发版路径惰性登记](2026-11-06-release-test-next-patch-and-inert-paths.md) | 已采纳 |
| 2026-11-06 | [test-channel：写入与收敛分权，收敛单点跑一次、失败只告警](2026-11-06-release-test-channel-single-writer.md) | 已采纳 |
| 2026-11-09 | [服务启停与自启纳入核心名单](2026-11-09-core-paths-service-lifecycle.md) | 已采纳 |
| 2026-11-09 | [Windows 服务形态：「启动后台服务」必须真的启动](2026-11-09-windows-service-start.md) | 已采纳 |
| 2026-11-10 | [CI 与发布链外部下载的韧性与缓存](2026-11-10-ci-download-resilience.md) | 已采纳 |
| 2026-11-12 | [升级 sqlx 0.9 修复 bundled SQLite 的 CVE](2026-11-12-sqlx-0.9-cve.md) | 已废弃 |
| 2026-11-12 | [发版不冻结合入：删掉「main 前进就拒绝」的守卫](2026-11-12-release-no-merge-freeze.md) | 已采纳 |
| 2026-11-12 | [两个 Release run 重叠：test 发布按 test-channel 全局串行排队](2026-11-12-release-test-channel-concurrency.md) | 已采纳 |
| 2026-11-13 | [本地授权目录作为照片和视频备份来源](2026-11-13-local-folder-media-source.md) | 已采纳 |
| 2026-11-13 | [Windows 普通 MP4 用独立视频 decoder（Media Foundation）生成真缩略图](2026-11-13-windows-video-decoder.md) | 已采纳 |
| 2026-11-16 | [统一自动备份范围：相册与文件夹同源选择、按拍摄时间过滤](2026-11-16-unified-backup-scope.md) | 已采纳 |
| 2026-11-18 | [崩溃续传先清传输缓存，再按订单重建引用](2026-11-18-crash-resume-gc.md) | 已采纳 |
| 2026-11-18 | [NET-29 用虚拟时钟验证「一次 serve 只等一个 deadline」](2026-11-18-net29-virtual-clock.md) | 已采纳 |
| 2026-11-18 | [沙箱预检的「未知」不许写成「已起来」：超时三态化，不进成功缓存](2026-11-18-sandbox-preflight-unknown-state.md) | 已采纳 |
| 2026-11-21 | [研发工作流升级 V3：结果真值门禁、核心黑名单与串行合入重验](2026-11-21-v3-outcome-driven-collab-flow.md) | 已采纳 |
| 2026-11-25 | [macOS runner 全仓统一升级为 xcode-27](2026-11-25-macos-runner-xcode-27.md) | 已采纳 |
| 2026-11-26 | [发版闸与 CHANGELOG 以「已 Publish 的正式 Release」为基准](2026-11-26-release-gate-published-formal.md) | 已采纳 |
| 2026-11-26 | [桌面端「设置 → 关于」外链按最小权限白名单放行](2026-11-26-desktop-about-opener-allowlist.md) | 已采纳 |
| 2026-11-26 | [桌面端设备管理：已配对设备先断开再允许移除](2026-11-26-desktop-device-disconnect-before-remove.md) | 已采纳 |
| 2026-11-28 | [桌面端注册只读缩略图自定义协议 `ppf-thumb` 并放行 CSP `img-src`](2026-11-28-desktop-thumb-protocol.md) | 已采纳 |
| 2026-11-30 | [0.13 M1 终局底座技术方案（数据表、重复归属、1440 预览与公共相册权限）](2026-11-30-013-m1-foundation.md) | 已采纳 |
| 2026-12-01 | [iOS 后台上传增强核心技术方案（夜间插电双通道与 iOS 26 `BGContinuedProcessingTask`）](2026-12-01-ios-background-continued-and-nightly-tasks.md) | 已采纳 |
| 2026-12-02 | [0.13.1 纯局域网底座（mDNS + 直连 IP 兜底）与地区默认传输模式分流](2026-12-02-lan-only-foundation-and-region-defaults.md) | 提议 |
| 2026-12-03 | [0.13 M2.5 视频边下边播、三桶缓存补齐与统一动态照片技术方案](2026-12-03-m25-video-streaming-and-motion-photos.md) | 已采纳 |
| 2026-12-04 | [Release 发版前验证门禁改为严格白名单 fail-closed，且 TestFlight 不得绕过草稿门禁](2026-12-04-release-verify-gate-fail-closed.md) | 已采纳 |
| 2026-12-08 | [0.13.2 核心传输底座（iroh 1.6.0、#1180 短窗换端）与 Android MediaStore 限条查询（#2318）](2026-12-08-0132-core-transport-and-mediastore-limit.md) | 已采纳 |
| 2026-12-10 | [0.13 M3 手机端安全释放空间核心技术方案（实盘 stat 验真、高危护栏与零重传闭环）](2026-12-10-013-m3-safe-cleanup.md) | 已采纳 |
| 2026-12-10 | [0.13.3 四端查看原图、物理四桶缓存与实况交互技术方案](2026-12-10-0133-originals-and-four-bucket-cache.md) | 已采纳 |
| 2026-12-10 | [0.13 M3 iOS StoreKit 2 一次性买断与「30+7 试用 → 永久只读」技术方案](2026-12-10-013-m3-ios-storekit2-buyout.md) | 已采纳 |
| 2026-12-14 | [官方中继、手机双通道同步（#535）与运维（#1144）](2026-12-14-official-relay-and-mobile-sync.md) | 提议 |
| 2026-12-16 | [0.14.1 存储核心（#1629 升 sqlx 0.9.1 与 #1505 内存库丢表）](2026-12-16-0141-core-storage-sqlx09-and-in-memory-db.md) | 已采纳 |
| 2026-12-16 | [TransportConfig::loopback 改绑 127.0.0.1 消除 macOS 测试防火墙弹窗](2026-12-16-transport-loopback-bind-localhost.md) | 已采纳 |
| 2026-12-21 | [macOS 更新校验使用系统临时目录并记录失败阶段](2026-12-21-macos-updater-tempdir-and-diagnostics.md) | 已采纳 |
| 2026-12-25 | [四端统一 i18n 工程化架构方案（中立注册表、6 桶解耦、离线生成与并行多语言 CI）](2026-12-25-i18n-architecture.md) | 已采纳 |
| 2026-12-28 | [流式同步数据面、权威状态与推送三层边界方案（#2479）](2026-12-28-0142-flow-control-data-plane-boundary.md) | 已采纳 |
| 2026-12-28 | [外部素材目录零拷贝导入、写入中冷却与来源元数据持久化方案（#2482）](2026-12-28-0142-folder-import-and-source-kind.md) | 已采纳 |
| 2026-12-28 | [对账时区分路径缺失与读取失败，原子提交外部删除（#2481）](2026-12-28-0142-reconcile-io-uncertainty-and-atomic-remove.md) | 已采纳 |
| 2026-12-28 | [Android 订单账本逐级迁移与整链回滚（#2515）](2026-12-28-0142-android-order-store-migrations.md) | 已采纳 |
| 2026-12-28 | [备份与流式交付按完整方法名授权（#2485）](2026-12-28-0142-authz-explicit-method-allowlist.md) | 已采纳 |
| 2026-12-29 | [同步阶段与未完成、失败明细（#2508）](2026-12-29-0142-sync-stage-and-pending-failure-detail.md) | 已采纳 |

## 写法

文件名用 `YYYY-MM-DD-<slug>.md`，中文书写，先写结论再展开细节，控制在 300 行以内。每份 ADR
包含以下几节：

- **背景**：现状如何，遇到了什么问题（附 issue 号）。
- **决定**：具体怎么做，写到代码位置，能直接拆成卡。
- **理由**：这件事本质上要保证什么；业界的标准做法是什么，我们怎么对齐，哪里偏离、为什么偏离。
- **后果**：会带来哪些变化和代价，哪些东西不再被覆盖。
- **备选**：考虑过但没有采纳的方案，以及不采纳的原因。

状态分三种：提议、已采纳、已废弃。一份 ADR 被新的取代时，不删旧文件：把它的状态改成「已废弃」，
并链接到取代它的那一份。
