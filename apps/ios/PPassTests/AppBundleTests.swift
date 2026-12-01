#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
import PPassCore
import XCTest

/// 宿主 App 能被装进模拟器、测试 bundle 能注入并读到它的 Info.plist。
/// 这是脚手架的冒烟测试——测的是「工程能构建、能跑测试」，不是业务行为。
final class AppBundleTests: XCTestCase {
    func testHostAppBundleIsLoaded() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["CFBundleExecutable"] as? String, "PPass")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "P-Pass")
        let bundleId = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertFalse(bundleId.isEmpty)
        XCTAssertFalse(bundleId.hasSuffix(".tests"), "Bundle.main 应是宿主 App，不是测试 bundle")
    }

    func testBackgroundTaskIdentifiersIncludeNightlyAndContinuedWildcardWithoutExtraModes() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let ids = try XCTUnwrap(info["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        XCTAssertEqual(
            Set(ids),
            Set([
                "com.hawkeyexb.ppass.backup",
                "com.hawkeyexb.ppass.backup.nightly",
                "com.hawkeyexb.ppass.refresh",
                "com.hawkeyexb.ppass.continued.*",
            ])
        )
        let modes = try XCTUnwrap(info["UIBackgroundModes"] as? [String])
        XCTAssertEqual(Set(modes), Set(["processing", "fetch"]), "不新增 UIBackgroundModes")
    }

    /// 路径 A 锁屏隐私红线（#2204）：中英文灵动岛/锁屏文案仅包含通用标题与项序号/百分比，
    /// 不接受且不包含文件名、相册名、电脑名或节点 ID 占位符。
    func testContinuedBackupLocalizedCopyIsGenericAndPrivacySafe() throws {
        for lang in ["zh-Hans", "en"] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj").flatMap(Bundle.init(path:)))
            let title = bundle.localizedString(forKey: "continued_backup_title", value: "__missing__", table: "IOS")
            let subtitleFormat = bundle.localizedString(forKey: "continued_backup_subtitle", value: "__missing__", table: "IOS")
            XCTAssertNotEqual(title, "__missing__", "\(lang) 缺 continued_backup_title")
            XCTAssertNotEqual(subtitleFormat, "__missing__", "\(lang) 缺 continued_backup_subtitle")
            XCTAssertFalse(title.contains("%@"), "\(lang) 标题不得拼接任意字符串（防文件名/设备名泄露）")
            XCTAssertFalse(subtitleFormat.contains("%@"), "\(lang) 副标题不得拼接任意字符串（防文件名/相册名泄露）")
            let rendered = String(format: subtitleFormat, locale: Locale(identifier: lang), 2, 10, 45)
            XCTAssertTrue(rendered.contains("2") && rendered.contains("10") && rendered.contains("45%"), "\(lang) 渲染结果应包含项计数与百分比：\(rendered)")
        }
    }

    func testStorageRootAppliesLockScreenFileProtectionInAppSandbox() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("storage-root-fp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = try StorageRoot.resolve(appPrivateDirectory: base, logger: NoopLogger())
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.url.path))
        #if !targetEnvironment(simulator)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.url.path)
        XCTAssertEqual(
            attrs[.protectionKey] as? FileProtectionType,
            .completeUntilFirstUserAuthentication,
            "真机沙盒内 StorageRoot 必须真实落盘 completeUntilFirstUserAuthentication"
        )
        #endif
    }

    /// 路径 A（#2204）：在 iOS 26+ 真机上核实 `Info.plist` 通配符 `com.hawkeyexb.ppass.continued.*` 可通过系统动态注册。
    func testContinuedWildcardIdentifierRegistersOnIOS26Device() {
        #if canImport(BackgroundTasks) && !targetEnvironment(simulator)
        if #available(iOS 26.0, *) {
            let id = BackgroundWakePlanner.makeContinuedIdentifier()
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                task.setTaskCompleted(success: true)
            }
            XCTAssertTrue(registered, "iOS 26+ 真机必须接受 com.hawkeyexb.ppass.continued.* 动态标识注册")
        }
        #endif
    }
}
