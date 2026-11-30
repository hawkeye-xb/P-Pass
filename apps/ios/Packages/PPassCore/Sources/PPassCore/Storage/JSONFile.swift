// 小 JSON 文件的原子读写：使用 Data.write(.atomic) 防并发踩踏；读取损坏时记日志并回退默认值；全进程共用一把锁防交错写。
import Foundation

enum JSONFile {
    static let lock = NSRecursiveLock()

    /// 读出原始 JSON 对象（store 自己解字段，便于兼容旧键）。nil = 文件不在或损坏。
    static func readObject(_ url: URL, logger: CoreLogger) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logger.log("storage: \(url.lastPathComponent) is not a JSON object; using defaults")
                return nil
            }
            return object
        } catch {
            logger.log("storage: \(url.lastPathComponent) unreadable (\(error.localizedDescription)); using defaults")
            return nil
        }
    }

    static func read<T: Decodable>(_ type: T.Type, _ url: URL, logger: CoreLogger) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        } catch {
            logger.log("storage: \(url.lastPathComponent) unreadable (\(error)); using defaults")
            return nil
        }
    }

    static func write<T: Encodable>(_ value: T, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}

/// 类型不匹配时按缺键处理。
extension Dictionary where Key == String, Value == Any {
    func bool(_ key: String) -> Bool? {
        guard let n = self[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
}
