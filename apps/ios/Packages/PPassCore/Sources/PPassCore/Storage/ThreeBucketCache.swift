// 三桶有界 LRU 缓存（#2175 / #1732）：
// 位于 Library/Caches 下 3 个独立子目录：
//   - 桶 1 · 缩略图（256px，保底桶）：占 40%（封顶 600 MB，绝不被大图/视频挤出）
//   - 桶 2 · 1440 大图 / 临时原图（LRU）：占 30%（封顶 450 MB）
//   - 桶 3 · 视频流分片（LRU，预留给 M2.5）：占 30%（封顶 450 MB）
// 冷启动初始化时读一次设备可用空间，按 clamp(可用空间 × 5%, 150 MB, 1.5 GB) 计算定额并物理隔离。
// 低空间兜底（写入空间不足或可用空间 < 1 GB）：按「桶 3 → 桶 2 → 桶 1」优先级淘汰。
import Foundation

/// 三个物理隔离的缓存桶。
public enum CacheBucket: String, CaseIterable, Sendable {
    case thumb256
    case large1440
    case videoSegments

    /// 对应 `Library/Caches` 下的子目录名（与 DisconnectManifest 共用）。
    public var dirName: String {
        switch self {
        case .thumb256: return OriginalCachePaths.thumbBucketDirName
        case .large1440: return OriginalCachePaths.largeBucketDirName
        case .videoSegments: return OriginalCachePaths.videoSegmentsBucketDirName
        }
    }

    /// 低空间兜底时的淘汰优先级：桶 3 → 桶 2 → 桶 1。
    public static let lowSpaceEvictionOrder: [CacheBucket] = [.videoSegments, .large1440, .thumb256]
}

/// 三桶容量配额（字节）。
public struct ThreeBucketQuota: Equatable, Sendable {
    public static let minTotalBytes: Int64 = 150 * 1024 * 1024        // 150 MB
    public static let maxTotalBytes: Int64 = 1_536 * 1024 * 1024      // 1.5 GB
    public static let lowSpaceThresholdBytes: Int64 = 1_024 * 1024 * 1024 // 1 GB

    public static let maxThumb256Bytes: Int64 = 600 * 1024 * 1024     // 600 MB
    public static let maxLarge1440Bytes: Int64 = 450 * 1024 * 1024    // 450 MB
    public static let maxVideoSegmentsBytes: Int64 = 450 * 1024 * 1024 // 450 MB

    public let totalBytes: Int64
    public let thumb256Bytes: Int64
    public let large1440Bytes: Int64
    public let videoSegmentsBytes: Int64

    /// 按 `clamp(availableBytes × 5%, 150 MB, 1.5 GB)` 计算三桶定额。
    public static func compute(availableBytes: Int64?) -> ThreeBucketQuota {
        let raw = max(availableBytes ?? 0, 0) / 20
        let total = min(max(raw, minTotalBytes), maxTotalBytes)
        let b1 = min((total * 40) / 100, maxThumb256Bytes)
        let b2 = min((total * 30) / 100, maxLarge1440Bytes)
        let b3 = min((total * 30) / 100, maxVideoSegmentsBytes)
        return ThreeBucketQuota(totalBytes: total, thumb256Bytes: b1, large1440Bytes: b2, videoSegmentsBytes: b3)
    }

    public init(totalBytes: Int64, thumb256Bytes: Int64, large1440Bytes: Int64, videoSegmentsBytes: Int64) {
        self.totalBytes = totalBytes
        self.thumb256Bytes = thumb256Bytes
        self.large1440Bytes = large1440Bytes
        self.videoSegmentsBytes = videoSegmentsBytes
    }

    public func limit(for bucket: CacheBucket) -> Int64 {
        switch bucket {
        case .thumb256: return thumb256Bytes
        case .large1440: return large1440Bytes
        case .videoSegments: return videoSegmentsBytes
        }
    }
}

/// 三桶有界磁盘 LRU 缓存。每个桶独立目录、独立配额，互不挤占。
public final class ThreeBucketCache: @unchecked Sendable {
    public let cachesRoot: URL
    public let quota: ThreeBucketQuota
    private let availableBytesProvider: @Sendable () -> Int64?
    private let nowProvider: @Sendable () -> Date
    private let logger: CoreLogger
    private let lock = NSLock()
    /// 同秒内多次写入/读取时递增序号，保证 LRU 顺序确定性（不依赖文件系统时间戳粗粒度）。
    private var accessCounter: Int64 = 0
    private var accessOrder: [String: Int64] = [:]
    /// 活跃播放保护前缀计数（支持同一前缀多次 protect/unprotect 配对不提前失效）。
    private var protectedPrefixCounts: [String: Int] = [:]

    public init(cachesRoot: URL = ThreeBucketCache.defaultCachesRoot(),
                quota: ThreeBucketQuota? = nil,
                availableBytes: @escaping @Sendable () -> Int64? = ThreeBucketCache.systemAvailableBytes,
                now: @escaping @Sendable () -> Date = Date.init,
                logger: CoreLogger = NoopLogger()) {
        self.cachesRoot = cachesRoot
        self.availableBytesProvider = availableBytes
        self.nowProvider = now
        self.logger = logger
        self.quota = quota ?? ThreeBucketQuota.compute(availableBytes: availableBytes())
        for bucket in CacheBucket.allCases {
            try? FileManager.default.createDirectory(at: directory(for: bucket), withIntermediateDirectories: true)
        }
    }

    public static func defaultCachesRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    public static func systemAvailableBytes() -> Int64? {
        try? defaultCachesRoot()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    public func directory(for bucket: CacheBucket) -> URL {
        cachesRoot.appendingPathComponent(bucket.dirName, isDirectory: true)
    }

    /// 校验文件名：只允许安全字符（避免 `../` 逃逸、隐藏文件或 `.tmp` 临时文件冲突）。
    public static func isSafeKey(_ key: String) -> Bool {
        !key.isEmpty &&
        !key.hasPrefix(".") &&
        !key.hasSuffix(".tmp") &&
        !key.contains("..") &&
        key.utf8.count <= 128 &&
        key.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            b == 0x2D || b == 0x5F || b == 0x2E // - _ .
        }
    }

    /// 校验保护前缀：只允许安全字符且不能为空，避免空串或 `..` 误伤。
    public static func isSafePrefix(_ prefix: String) -> Bool {
        !prefix.isEmpty &&
        !prefix.hasPrefix(".") &&
        !prefix.contains("..") &&
        prefix.utf8.count <= 128 &&
        prefix.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || // 0-9
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            b == 0x2D || b == 0x5F || b == 0x2E // - _ .
        }
    }

    private func fileURL(bucket: CacheBucket, key: String) -> URL? {
        guard Self.isSafeKey(key) else { return nil }
        return directory(for: bucket).appendingPathComponent(key, isDirectory: false)
    }

    /// 为外部写入方（如 Rust 分片写盘）分配安全的目标路径并确保桶目录存在。
    public func fileURLForExternalWrite(bucket: CacheBucket, key: String) -> URL? {
        guard Self.isSafeKey(key) else { return nil }
        let dir = directory(for: bucket)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(key, isDirectory: false)
    }

    /// 读取缓存字节并刷新 LRU 访问时间。
    public func read(bucket: CacheBucket, key: String) -> Data? {
        lock.withLock {
            guard let url = fileURL(bucket: bucket, key: key),
                  let data = try? Data(contentsOf: url)
            else { return nil }
            touchUnlocked(url: url, bucket: bucket, key: key)
            return data
        }
    }

    /// 若缓存命中且文件为普通文件，刷新 LRU 访问序并返回其磁盘 URL（适用于流式分片与动图片段，避免整份拷进内存）。
    public func existingFileURL(bucket: CacheBucket, key: String) -> URL? {
        lock.withLock {
            guard let url = fileURL(bucket: bucket, key: key),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular
            else { return nil }
            touchUnlocked(url: url, bucket: bucket, key: key)
            return url
        }
    }

    /// 判断给定文件路径是否位于三桶缓存托管目录内（防止临时文件清理误删三桶缓存）。
    public static func isManagedCacheFile(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().lastPathComponent
        return CacheBucket.allCases.contains { $0.dirName == parent }
    }

    /// 检查某条目是否在缓存中（不刷新 LRU）。
    public func contains(bucket: CacheBucket, key: String) -> Bool {
        lock.withLock {
            guard let url = fileURL(bucket: bucket, key: key) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// 写入缓存字节：单条超过本桶上限直接跳过；低空间先按「桶 3 → 桶 2 → 桶 1」淘汰，再按本桶上限执行 LRU 淘汰。
    @discardableResult
    public func write(bucket: CacheBucket, key: String, data: Data) -> Bool {
        lock.withLock {
            guard let url = fileURL(bucket: bucket, key: key) else { return false }
            let limit = quota.limit(for: bucket)
            let size = Int64(data.count)
            guard size > 0, size <= limit else { return false }

            // 低空间检查（< 1 GB 时先按 桶 3 → 桶 2 → 桶 1 淘汰）
            if let free = availableBytesProvider(), free < ThreeBucketQuota.lowSpaceThresholdBytes {
                let targetReclaim = max(size, ThreeBucketQuota.lowSpaceThresholdBytes - free)
                _ = evictLowSpaceUnlocked(targetReclaimBytes: targetReclaim, excludingBucket: nil)
            }

            let dir = directory(for: bucket)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            // 原子写入：写临时文件再替换，遇 ENOSPC 触发低空间淘汰后重试一次
            let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
            var wrote = false
            do {
                try data.write(to: tmp, options: .atomic)
                wrote = true
            } catch let err as NSError where Self.isOutOfSpaceError(err) {
                try? FileManager.default.removeItem(at: tmp)
                _ = evictLowSpaceUnlocked(targetReclaimBytes: max(size * 2, 16 * 1024 * 1024), excludingBucket: nil)
                do {
                    try data.write(to: tmp, options: .atomic)
                    wrote = true
                } catch {
                    try? FileManager.default.removeItem(at: tmp)
                    logger.log("cache write retry failed after low-space eviction (\(bucket.rawValue)): \(error)")
                    return false
                }
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                logger.log("cache write failed (\(bucket.rawValue)): \(error)")
                return false
            }

            guard wrote else { return false }
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                try fm.moveItem(at: tmp, to: url)
            } catch {
                try? fm.removeItem(at: tmp)
                return false
            }
            touchUnlocked(url: url, bucket: bucket, key: key)
            enforceBucketLimitUnlocked(bucket)
            return true
        }
    }

    /// 登记外部写入方（如 Rust）落盘的文件：更新确定性 LRU 访问序、检查 `< 1 GB` 低空间并按配额裁剪（保留活跃播放保护条目）。
    @discardableResult
    public func registerExternalWrite(bucket: CacheBucket, key: String) -> Bool {
        lock.withLock {
            guard let url = fileURL(bucket: bucket, key: key),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular
            else { return false }

            touchUnlocked(url: url, bucket: bucket, key: key)

            if let free = availableBytesProvider(), free < ThreeBucketQuota.lowSpaceThresholdBytes {
                let targetReclaim = ThreeBucketQuota.lowSpaceThresholdBytes - free
                _ = evictLowSpaceUnlocked(
                    targetReclaimBytes: targetReclaim,
                    excludingBucket: nil,
                    excludingKey: orderKey(bucket, key)
                )
            }

            enforceBucketLimitUnlocked(bucket)
            return true
        }
    }

    /// 将指定前缀加入活跃播放保护名单；期间单桶 LRU 与 `< 1 GB` 低空间淘汰均不得删除匹配条目。
    public func protect(prefix: String) {
        guard Self.isSafePrefix(prefix) else { return }
        lock.withLock {
            protectedPrefixCounts[prefix, default: 0] += 1
        }
    }

    /// 解除对指定前缀的活跃播放保护；若对应桶当前超过配额，立即按 LRU 回收至配额上限。
    public func unprotect(prefix: String) {
        guard Self.isSafePrefix(prefix) else { return }
        lock.withLock {
            guard let count = protectedPrefixCounts[prefix] else { return }
            if count <= 1 {
                protectedPrefixCounts.removeValue(forKey: prefix)
                for bucket in CacheBucket.allCases {
                    enforceBucketLimitUnlocked(bucket)
                }
            } else {
                protectedPrefixCounts[prefix] = count - 1
            }
        }
    }

    /// 查询指定 key 当前是否受活跃播放保护（测试/诊断用）。
    public func isProtected(key: String) -> Bool {
        lock.withLock { isProtectedUnlocked(key) }
    }

    /// 显式触发低空间淘汰（按 桶 3 → 桶 2 → 桶 1 顺序，至少腾出 `targetReclaimBytes` 字节；返回实际腾出字节数）。
    @discardableResult
    public func evictForLowSpace(targetReclaimBytes: Int64) -> Int64 {
        lock.withLock {
            evictLowSpaceUnlocked(targetReclaimBytes: targetReclaimBytes, excludingBucket: nil)
        }
    }

    /// 单桶当前占用字节数。
    public func usedBytes(for bucket: CacheBucket) -> Int64 {
        lock.withLock { bucketEntriesUnlocked(bucket).reduce(0) { $0 + $1.size } }
    }

    /// 三桶当前总占用字节数（设置页只读展示用）。
    public func totalUsedBytes() -> Int64 {
        lock.withLock {
            CacheBucket.allCases.reduce(0) { sum, b in
                sum + bucketEntriesUnlocked(b).reduce(0) { $0 + $1.size }
            }
        }
    }

    /// 清空三桶所有缓存文件（只清三桶目录，绝不动离线索引与备份账本）。
    public func clearAll() {
        lock.withLock {
            let fm = FileManager.default
            for bucket in CacheBucket.allCases {
                let dir = directory(for: bucket)
                if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for f in files {
                        try? fm.removeItem(at: f)
                    }
                }
            }
            accessOrder.removeAll()
        }
    }

    /// 列出指定桶当前存活的 key（测试/诊断用）。
    public func keys(in bucket: CacheBucket) -> [String] {
        lock.withLock { bucketEntriesUnlocked(bucket).map(\.name) }
    }

    // MARK: - Internal LRU

    private struct Entry {
        let url: URL
        let name: String
        let size: Int64
        let mtime: TimeInterval
        let order: Int64
    }

    private func orderKey(_ bucket: CacheBucket, _ name: String) -> String {
        "\(bucket.rawValue)/\(name)"
    }

    private func isProtectedUnlocked(_ name: String) -> Bool {
        protectedPrefixCounts.keys.contains { name.hasPrefix($0) }
    }

    private func touchUnlocked(url: URL, bucket: CacheBucket, key: String) {
        accessCounter &+= 1
        accessOrder[orderKey(bucket, key)] = accessCounter
        try? FileManager.default.setAttributes([.modificationDate: nowProvider()], ofItemAtPath: url.path)
    }

    private func bucketEntriesUnlocked(_ bucket: CacheBucket) -> [Entry] {
        let fm = FileManager.default
        let dir = directory(for: bucket)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [Entry] = []
        out.reserveCapacity(urls.count)
        for u in urls {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard vals?.isRegularFile == true else { continue }
            let size = Int64(vals?.fileSize ?? 0)
            let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let name = u.lastPathComponent
            let ord = accessOrder[orderKey(bucket, name)] ?? 0
            out.append(Entry(url: u, name: name, size: size, mtime: mtime, order: ord))
        }
        return out
    }

    /// 最旧的在前：先按 mtime，再按进程内访问序号（同秒内仍保确定性 LRU）。
    private func sortedOldestFirst(_ entries: [Entry]) -> [Entry] {
        entries.sorted { a, b in
            if a.mtime != b.mtime { return a.mtime < b.mtime }
            if a.order != b.order { return a.order < b.order }
            return a.name < b.name
        }
    }

    private func enforceBucketLimitUnlocked(_ bucket: CacheBucket) {
        let limit = quota.limit(for: bucket)
        let entries = bucketEntriesUnlocked(bucket)
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > limit else { return }
        let fm = FileManager.default
        for entry in sortedOldestFirst(entries) {
            guard total > limit else { break }
            if isProtectedUnlocked(entry.name) { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
                accessOrder.removeValue(forKey: orderKey(bucket, entry.name))
            }
        }
    }

    private func evictLowSpaceUnlocked(
        targetReclaimBytes: Int64,
        excludingBucket: CacheBucket?,
        excludingKey: String? = nil
    ) -> Int64 {
        guard targetReclaimBytes > 0 else { return 0 }
        var reclaimed: Int64 = 0
        let fm = FileManager.default
        for bucket in CacheBucket.lowSpaceEvictionOrder {
            if bucket == excludingBucket { continue }
            guard reclaimed < targetReclaimBytes else { break }
            for entry in sortedOldestFirst(bucketEntriesUnlocked(bucket)) {
                guard reclaimed < targetReclaimBytes else { break }
                if let excludingKey, orderKey(bucket, entry.name) == excludingKey { continue }
                if isProtectedUnlocked(entry.name) { continue }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    reclaimed += entry.size
                    accessOrder.removeValue(forKey: orderKey(bucket, entry.name))
                }
            }
        }
        return reclaimed
    }

    private static func isOutOfSpaceError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isOutOfSpaceError(underlying)
        }
        return false
    }
}
