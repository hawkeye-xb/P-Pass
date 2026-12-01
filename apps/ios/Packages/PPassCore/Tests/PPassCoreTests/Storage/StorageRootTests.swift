// 存储根位于 App 私有目录且整体排除备份的测试。
import Foundation
import XCTest
@testable import PPassCore

final class StorageRootTests: XCTestCase {

    func testRootIsUnderTheAppPrivateDirectory() throws {
        let tmp = TempDir()
        let logger = RecordingLogger()
        let root = try StorageRoot.resolve(appPrivateDirectory: tmp.file("private"), logger: logger)
        XCTAssertEqual(root.url.path, tmp.file("private/PPass").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.url.path))
        XCTAssertTrue(logger.contains("storage: using app container"), "\(logger.lines)")
    }

    /// 目录位置被普通文件占住：建不出存储根就抛出，不换别处凑合。
    func testUnwritableDirectoryThrows() throws {
        let tmp = TempDir()
        tmp.write("private", "not a directory")
        XCTAssertThrowsError(try StorageRoot.resolve(appPrivateDirectory: tmp.file("private"), logger: RecordingLogger()))
    }

    /// 存储根整个不进备份。
    func testRootIsExcludedFromBackup() throws {
        let tmp = TempDir()
        let root = try StorageRoot.resolve(appPrivateDirectory: tmp.file("private"), logger: RecordingLogger())
        XCTAssertEqual(try root.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, root.url.path)
    }

    /// 锁屏文件保护加固（#2203）：新建与已存在的存储根均显式设置 completeUntilFirstUserAuthentication，保证夜间锁屏后台可写盘。
    func testRootSetsCompleteUntilFirstUserAuthenticationProtection() throws {
        let tmp = TempDir()
        let fm = ProtectionRecordingFileManager()
        let root = try StorageRoot.resolve(appPrivateDirectory: tmp.file("private"), fileManager: fm, logger: RecordingLogger())
        XCTAssertEqual(
            fm.createdDirProtection[root.url.standardizedFileURL.path],
            .completeUntilFirstUserAuthentication,
            "新建存储根必须显式传 completeUntilFirstUserAuthentication"
        )
        XCTAssertEqual(
            fm.appliedProtection[root.url.standardizedFileURL.path],
            .completeUntilFirstUserAuthentication,
            "resolve 必须对目录显式 setAttributes 设 completeUntilFirstUserAuthentication"
        )
        #if !targetEnvironment(simulator)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.url.path)
        XCTAssertEqual(
            attrs[.protectionKey] as? FileProtectionType,
            .completeUntilFirstUserAuthentication,
            "真实文件系统读回须为 completeUntilFirstUserAuthentication"
        )
        #endif

        // 模拟既有老目录曾为更严格的 complete（或未显式设定）：再次 resolve 须补齐为 completeUntilFirstUserAuthentication。
        let existingDir = tmp.file("existing/PPass")
        try FileManager.default.createDirectory(
            at: existingDir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        let upgraded = try StorageRoot.resolve(appPrivateDirectory: tmp.file("existing"), fileManager: fm, logger: RecordingLogger())
        XCTAssertEqual(
            fm.appliedProtection[upgraded.url.standardizedFileURL.path],
            .completeUntilFirstUserAuthentication,
            "已存在的存储根也必须通过 setAttributes 加固为 completeUntilFirstUserAuthentication"
        )
        #if !targetEnvironment(simulator)
        let upgradedAttrs = try FileManager.default.attributesOfItem(atPath: upgraded.url.path)
        XCTAssertEqual(
            upgradedAttrs[.protectionKey] as? FileProtectionType,
            .completeUntilFirstUserAuthentication,
            "已存在的存储根读回也必须为 completeUntilFirstUserAuthentication"
        )
        #endif
    }
}

private final class ProtectionRecordingFileManager: FileManager {
    private(set) var createdDirProtection: [String: FileProtectionType] = [:]
    private(set) var appliedProtection: [String: FileProtectionType] = [:]

    override func createDirectory(
        at url: URL,
        withIntermediateDirectories createIntermediates: Bool,
        attributes: [FileAttributeKey: Any]? = nil
    ) throws {
        if let protection = attributes?[.protectionKey] as? FileProtectionType {
            createdDirProtection[url.standardizedFileURL.path] = protection
        }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            appliedProtection[URL(fileURLWithPath: path).standardizedFileURL.path] = protection
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
