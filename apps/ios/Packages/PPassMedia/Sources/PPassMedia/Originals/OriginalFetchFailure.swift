import Foundation
import Photos

/// 取原图失败分类，映射至 PPassCore `ImportResult`（取消直接抛 `CancellationError`）：
/// - ``sourceMissing`` → `.sourceMissing`
/// - ``network`` → `.originalUnavailable(reason:)`（不计失败预算，等网络）
/// - ``localStorageFull`` → `.localStorageFull(reason:)`（整体等待空间释放，不计失败预算）
/// - ``unavailable`` → 抛错计入单张失败。
public enum OriginalFetchFailure: Error, Equatable {
    /// 照片库里已经没有这一项。
    case sourceMissing
    /// 因网络拉不下来（iCloud 优化存储下原图不在本机）。暂时性的，不计失败预算。
    case network(reason: String)
    /// 手机本地空间不足，临时文件写不下。
    case localStorageFull(reason: String)
    /// 资源确实不可得（没有原图资源、资源校验失败、系统不支持等）。计入失败。
    case unavailable(reason: String)

    /// 这次失败要不要扣这张照片的失败预算。
    public var countsAgainstFailureBudget: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

enum OriginalFetchErrorClassifier {
    /// 把 PhotoKit / 系统返回的错误归类。顺着 `NSUnderlyingErrorKey` 链往下找：iCloud 下载失败时，
    /// 外层常常是 PhotoKit 或 CloudPhotoLibrary 的错误，真正的原因（断网、超时）在里层。
    /// **只有能认定是网络原因时才归为 ``OriginalFetchFailure/network``**：归错了会让这张照片一直卡在队头，
    /// 它既不计次，也不推进 G。认不出来的一律归为 ``OriginalFetchFailure/unavailable``。
    static func classify(_ error: Error) -> OriginalFetchFailure {
        let chain = errorChain(error as NSError)
        let summary = chain.map { e in "\(e.domain)#\(e.code)" }.joined(separator: " <- ")
        if chain.contains(where: isNetwork) { return .network(reason: summary) }
        if chain.contains(where: isOutOfSpace) { return .localStorageFull(reason: summary) }
        return .unavailable(reason: summary)
    }

    static func isUserCancelled(_ error: Error) -> Bool {
        errorChain(error as NSError).contains { e in e.domain == PHPhotosErrorDomain && e.code == PHPhotosError.userCancelled.rawValue }
    }

    private static func errorChain(_ error: NSError) -> [NSError] {
        var out: [NSError] = []
        var current: NSError? = error
        while let e = current, out.count < 8 {
            out.append(e)
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return out
    }

    /// 断网、超时、连接被重置这一类 POSIX 错误。
    private static let networkPOSIX: Set<Int32> = [ENETDOWN, ENETUNREACH, ENETRESET, ECONNABORTED, ECONNRESET, ETIMEDOUT, ECONNREFUSED, EHOSTDOWN, EHOSTUNREACH, ENOTCONN]

    private static func isNetwork(_ e: NSError) -> Bool {
        switch e.domain {
        case NSURLErrorDomain:
            // 取消不是网络问题；其余 NSURLError 都是传输层的问题。
            return e.code != NSURLErrorCancelled
        case PHPhotosErrorDomain:
            return e.code == PHPhotosError.networkError.rawValue // 3169
        case NSPOSIXErrorDomain:
            return networkPOSIX.contains(Int32(e.code))
        default:
            return false
        }
    }

    private static func isOutOfSpace(_ e: NSError) -> Bool {
        switch e.domain {
        case PHPhotosErrorDomain: return e.code == PHPhotosError.notEnoughSpace.rawValue // 3305
        case NSCocoaErrorDomain: return e.code == NSFileWriteOutOfSpaceError
        case NSPOSIXErrorDomain: return Int32(e.code) == ENOSPC || Int32(e.code) == EDQUOT
        default: return false
        }
    }
}
