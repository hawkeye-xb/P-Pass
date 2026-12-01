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

    func testBackgroundTaskIdentifiersIncludeNightlyWithoutExtraModes() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let ids = try XCTUnwrap(info["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        XCTAssertEqual(
            Set(ids),
            Set(["com.hawkeyexb.ppass.backup", "com.hawkeyexb.ppass.backup.nightly", "com.hawkeyexb.ppass.refresh"])
        )
        let modes = try XCTUnwrap(info["UIBackgroundModes"] as? [String])
        XCTAssertEqual(Set(modes), Set(["processing", "fetch"]), "不新增 UIBackgroundModes")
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
}
