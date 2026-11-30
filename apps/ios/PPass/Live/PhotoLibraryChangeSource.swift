import Foundation
import Photos
import PPassCore
import PPassMedia

/// 照片库的注册入口。生产是 `PHPhotoLibrary.shared()`，测试里换成假的（真库需要授权，测试进程拿不到）。
protocol PhotoLibraryRegistering: AnyObject {
    func register(_ observer: PHPhotoLibraryChangeObserver)
    func unregister(_ observer: PHPhotoLibraryChangeObserver)
}

final class SystemPhotoLibrary: PhotoLibraryRegistering {
    func register(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().register(observer) }
    func unregister(_ observer: PHPhotoLibraryChangeObserver) { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
}

/// `PHPhotoLibraryChangeObserver` 适配：仅作变更信号用，新照片由引擎收件箱/对账发现（limited 下只收可见范围通知）。
final class PhotoLibraryChangeSource: NSObject, MediaChangeSource, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let library: PhotoLibraryRegistering
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?

    init(library: PhotoLibraryRegistering = SystemPhotoLibrary()) { self.library = library }

    func start(_ onChange: @escaping @Sendable () -> Void) {
        lock.lock(); handler = onChange; lock.unlock()
        library.register(self)
    }

    func stop() {
        library.unregister(self)
        lock.lock(); handler = nil; lock.unlock()
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) { notify() }

    func notify() {
        lock.lock(); let h = handler; lock.unlock()
        h?()
    }

    /// 未问过 / 拒绝 / 受限时不注册（系统不会向未授权 App 发通知）。
    static func unavailableReason(level: PhotoAccessLevel) -> String? {
        switch level {
        case .full, .limited: return nil
        case .notDetermined, .denied, .restricted: return "photo access \(level.rawValue)"
        }
    }
}
