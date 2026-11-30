// 后台发生「被拒即清理」后落盘标记，下次打开 App 时在前台提示一次（断开清单为 KEEP 以活过本次清理）。
import Foundation

public struct PairingRemovedNoticeStore: Sendable {
    public static let fileName = "pairing_removed_notice"

    private let url: URL

    public init(directory: URL) {
        url = directory.appendingPathComponent(Self.fileName)
    }

    /// 记下：本地配对已被被拒即清理删掉，待说明。写盘失败抛出（不假装记下了）。
    public func record() throws {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url, options: .atomic)
    }

    /// 有没有待说明的移除。
    public func pending() -> Bool {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 用户看过了（或已经重新配对），不再说明。
    public func clear() {
        JSONFile.lock.lock(); defer { JSONFile.lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }
}
