import XCTest
import Photos
import PPassMedia

/// 在模拟器真 PhotoKit 上复现 3105 令牌失效：验证收件箱不抛错并重置自身令牌，缺口由对账按内容收敛。
/// token 不绑定图库，只有当旧位置超出新图库历史时才会报 3105，因此先写过超额变更。
final class TokenExpiryIT: XCTestCase {
    /// 第一轮多写的变更数，要明显多于第二轮全部集成测试会产生的变更数（目前十来次）。
    static let surplusChanges = 40

    private func env(_ key: String) throws -> URL {
        guard let path = ProcessInfo.processInfo.environment[key], !path.isEmpty else {
            throw XCTSkip("\(key) not set——由 scripts/test.sh 的两轮编排设置")
        }
        return URL(fileURLWithPath: path)
    }

    func testPhase1_BackUpLibraryAndKeepToken() throws {
        let tokenFile = try env("PPASS_MEDIA_TOKEN_DUMP")
        let desktop = try env("PPASS_MEDIA_DESKTOP_DIR")
        try IT.requireFullAccess()
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        for i in 0..<Self.surplusChanges { _ = try IT.createPhoto(label: "history-\(IT.nonce)-\(i)") }

        let all = PHAsset.fetchAssets(with: nil)
        var n = 0
        for asset in all.objects(at: IndexSet(integersIn: 0..<all.count)) {
            try IT.originalBytes(of: asset).write(to: desktop.appendingPathComponent("\(n).bin"))
            n += 1
        }
        try PhotoKitChangeHistory().currentToken().archived.write(to: tokenFile)
        print("IT-EXPIRY phase1 backed-up=\(n) token-bytes=\(try Data(contentsOf: tokenFile).count)")
    }

    func testPhase2_ExpiredTokenRescanConvergesByContent() throws {
        let tokenFile = try env("PPASS_MEDIA_FOREIGN_TOKEN")
        let desktop = try env("PPASS_MEDIA_DESKTOP_DIR")
        try IT.requireFullAccess()
        let staleG = ChangeToken(archived: try Data(contentsOf: tokenFile))
        let onDesktop = Set(try FileManager.default.contentsOfDirectory(at: desktop, includingPropertiesForKeys: nil).map { try Data(contentsOf: $0) })

        // 系统 API 原样：3105
        let decoded = try XCTUnwrap(try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: staleG.archived))
        XCTAssertThrowsError(try PHPhotoLibrary.shared().fetchPersistentChanges(since: decoded)) { error in
            let ns = error as NSError
            print("IT-EXPIRY raw fetchPersistentChanges error domain=\(ns.domain) code=\(ns.code)")
            XCTAssertEqual(ns.domain, PHPhotosErrorDomain)
            XCTAssertEqual(ns.code, PHPhotosError.persistentChangeTokenExpired.rawValue)
        }

        let newId = try IT.createPhoto(label: "after-expiry-\(IT.nonce)")

        // 收件箱拿着旧 token：不抛错、令牌重置为当前、打日志；缺口里的照片（含 newId）不进箱，交给下面的对账。
        let path = InboxIT.dbPath()
        let logs = LogBox()
        let inbox = try Inbox(path: path, history: PhotoKitChangeHistory(), log: logs.append)
        try InboxIT.plantToken(staleG.archived, at: path)
        XCTAssertEqual(try inbox.entries(after: 0, limit: 50), [], "令牌失效不抛错，缺口里的照片不进箱")
        print("IT-EXPIRY inbox logs=\(logs.all)")
        XCTAssertTrue(logs.all.contains { $0.contains("inbox: change token expired; reset to current") && $0.contains("tokenExpired") })

        // 全量重扫：范围 = 最近项目
        let albums = AlbumCatalog(library: PhotoKitLibrary()).listAlbums()
        let recents = try XCTUnwrap(albums.first { $0.kind == .library })
        let inScope = AlbumScope(library: PhotoKitLibrary()).assetIdentifiers(inAlbums: [recents.id])
        var transferred: [String] = []
        var deduped = 0
        for id in inScope.sorted() {
            let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject)
            if onDesktop.contains(try IT.originalBytes(of: asset)) { deduped += 1 } else { transferred.append(id) }
        }
        print("IT-EXPIRY phase2 in-scope=\(inScope.count) desktop-has=\(onDesktop.count) deduped=\(deduped) transferred=\(transferred.map(IT.filename))")
        // 第二轮里别的集成测试也会新建照片（文件名都是 ppit- 开头，第一轮的 ppit-history-* 在新图库里不存在）。
        // 判据：系统样例照片和 addmedia 灌的素材（第一轮就有的内容）全部判重；要传的只有第二轮新建的照片，且包含本测试新建的那张。
        let baseline = inScope.filter { !IT.filename(of: $0).hasPrefix("ppit-") }
        XCTAssertEqual(deduped, baseline.count, "第一轮就有的内容全部按内容判重，不重传")
        XCTAssertEqual(Set(transferred), inScope.subtracting(baseline))
        XCTAssertTrue(transferred.contains(newId))
        XCTAssertTrue(transferred.allSatisfy { !IT.filename(of: $0).hasPrefix("ppit-history-") })
        XCTAssertEqual(baseline.count, 9, "6 张系统样例 + a1.jpg / h1.heic / v1.mp4")

        // 重置后的令牌能继续用：之后的新照片照常进箱
        let later = try IT.createPhoto(label: "after-inbox-reset-\(IT.nonce)")
        XCTAssertEqual(try inbox.entries(after: 0, limit: 50).map(\.assetId), [later])
    }
}
