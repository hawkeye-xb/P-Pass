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
}
