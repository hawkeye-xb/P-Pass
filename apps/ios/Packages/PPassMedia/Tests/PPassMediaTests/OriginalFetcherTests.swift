import XCTest
import Photos
@testable import PPassMedia

/// 可编排的原图来源：按块吐字节，可在第 k 块后抛错，或在某一块之后挂起等取消。
final class FakeOriginalSource: OriginalResourceSource, @unchecked Sendable {
    enum Step { case chunk(Data), fail(Error), hangUntilCancelled }

    var resolveResult: Result<OriginalResourceInfo, OriginalFetchFailure>
    var resolvePairedVideoResult: Result<PairedVideoResolution, OriginalFetchFailure>
    var steps: [Step]
    private(set) var progressReported: [Double] = []

    init(
        filename: String = "IMG_0001.HEIC",
        pairedVideoResult: Result<PairedVideoResolution, OriginalFetchFailure> = .success(.noPairedVideo),
        steps: [Step]
    ) {
        resolveResult = .success(OriginalResourceInfo(assetId: "asset-1", originalFilename: filename, uniformTypeIdentifier: "public.heic", resourceType: .photo))
        resolvePairedVideoResult = pairedVideoResult
        self.steps = steps
    }

    func resolveOriginal(assetId: String) throws -> OriginalResourceInfo { try resolveResult.get() }

    func resolvePairedVideo(assetId: String) throws -> PairedVideoResolution { try resolvePairedVideoResult.get() }

    /// nil = 不实现判定（走协议默认）。
    var local: Bool?
    func isLocal(_ resource: OriginalResourceInfo) async -> Bool? { local }

    func streamData(of resource: OriginalResourceInfo, progress: @escaping @Sendable (Double) -> Void, chunk: @escaping (Data) throws -> Void) async throws {
        for (i, step) in steps.enumerated() {
            switch step {
            case .chunk(let data):
                try chunk(data)
                let p = Double(i + 1) / Double(steps.count)
                progressReported.append(p)
                progress(p)
            case .fail(let error):
                throw error
            case .hangUntilCancelled:
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
                // 对齐 PhotoKit：被 cancelDataRequest 后完成回调带 3072。
                throw NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.userCancelled.rawValue)
            }
        }
    }
}

/// 取原图流式写入、清理与错误分类测试。
final class OriginalFetcherTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fetcher-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func leftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    }

    func testChunksAreStreamedToTempFileWithOriginalExtensionAndDiscardCleansUp() async throws {
        let source = FakeOriginalSource(steps: [.chunk(Data("ab".utf8)), .chunk(Data("cd".utf8)), .chunk(Data("e".utf8))])
        let fetcher = OriginalFetcher(source: source, tempRoot: root)

        let fetched = try await fetcher.fetch(assetId: "asset-1")

        XCTAssertEqual(try Data(contentsOf: fetched.fileURL), Data("abcde".utf8))
        XCTAssertEqual(fetched.sizeBytes, 5)
        XCTAssertEqual(fetched.fileURL.pathExtension, "HEIC")
        XCTAssertEqual(fetched.info.mimeType, "image/heic")
        XCTAssertEqual(source.progressReported.count, 3)
        fetched.discard()
        fetched.discard()
        XCTAssertEqual(leftovers(), [], "discard 删掉这次的目录，重复调用无害")
    }

    /// 锁屏文件保护加固（#2203）：临时目录与流式落盘原图均显式写入 completeUntilFirstUserAuthentication，
    /// 即使父目录保护级别为 .complete 也不会继承导致锁屏后台写盘失败。
    func testTempDirectoryAndStreamedFileHaveCompleteUntilFirstUserAuthenticationProtection() async throws {
        let fm = ProtectionRecordingFileManager()
        let source = FakeOriginalSource(steps: [.chunk(Data("hello".utf8))])
        let fetcher = OriginalFetcher(source: source, tempRoot: root, fileManager: fm)
        let fetched = try await fetcher.fetch(assetId: "asset-1")
        defer { fetched.discard() }

        let dirPath = fetched.fileURL.deletingLastPathComponent().standardizedFileURL.path
        let filePath = fetched.fileURL.standardizedFileURL.path
        XCTAssertEqual(
            fm.createdDirProtection[dirPath],
            .completeUntilFirstUserAuthentication,
            "临时目录必须显式设置 completeUntilFirstUserAuthentication"
        )
        XCTAssertEqual(
            fm.createdFileProtection[filePath],
            .completeUntilFirstUserAuthentication,
            "流式落盘文件必须显式设置 completeUntilFirstUserAuthentication"
        )
        #if !targetEnvironment(simulator)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dirPath)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: filePath)
        XCTAssertEqual(dirAttrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(fileAttrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif

        // 反证场景：父目录为 .complete 时，仍显式传 completeUntilFirstUserAuthentication，避免继承 .complete。
        let strictRoot = root.appendingPathComponent("strict-parent", isDirectory: true)
        try FileManager.default.createDirectory(
            at: strictRoot,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        let strictFetcher = OriginalFetcher(source: FakeOriginalSource(steps: [.chunk(Data("world".utf8))]), tempRoot: strictRoot, fileManager: fm)
        let strictFetched = try await strictFetcher.fetch(assetId: "asset-2")
        defer { strictFetched.discard() }

        let strictDirPath = strictFetched.fileURL.deletingLastPathComponent().standardizedFileURL.path
        let strictFilePath = strictFetched.fileURL.standardizedFileURL.path
        XCTAssertEqual(fm.createdDirProtection[strictDirPath], .completeUntilFirstUserAuthentication)
        XCTAssertEqual(fm.createdFileProtection[strictFilePath], .completeUntilFirstUserAuthentication)
        #if !targetEnvironment(simulator)
        let strictDirAttrs = try FileManager.default.attributesOfItem(atPath: strictDirPath)
        let strictFileAttrs = try FileManager.default.attributesOfItem(atPath: strictFilePath)
        XCTAssertEqual(strictDirAttrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(strictFileAttrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
    }

    /// 已知时在开始读之前汇报一次原图是否在本机；未知时不汇报。
    func testLocalityIsReportedOnceBeforeReadingAndOnlyWhenKnown() async throws {
        let source = FakeOriginalSource(steps: [.chunk(Data("ab".utf8))])
        let fetcher = OriginalFetcher(source: source, tempRoot: root)
        let seen = LockedValues()

        source.local = false
        try await fetcher.fetch(assetId: "asset-1", onLocality: { seen.append($0) }).discard()
        source.local = true
        try await fetcher.fetch(assetId: "asset-1", onLocality: { seen.append($0) }).discard()
        source.local = nil
        try await fetcher.fetch(assetId: "asset-1", onLocality: { seen.append($0) }).discard()

        XCTAssertEqual(seen.values, [false, true])
    }

    func testReleasingWithoutDiscardStillCleansUp() async throws {
        let fetcher = OriginalFetcher(source: FakeOriginalSource(steps: [.chunk(Data([1, 2, 3]))]), tempRoot: root)
        var fetched: FetchedOriginal? = try await fetcher.fetch(assetId: "asset-1")
        XCTAssertEqual(leftovers().count, 1)
        fetched = nil
        XCTAssertNil(fetched)
        XCTAssertEqual(leftovers(), [], "调用方忘了 discard，对象释放时兜底删除")
    }

    func testHashIsComputedOverTheWholeFileAndHashFailureCleansUp() async throws {
        let fetcher = OriginalFetcher(source: FakeOriginalSource(steps: [.chunk(Data("he".utf8)), .chunk(Data("llo".utf8))]), tempRoot: root)

        let (fetched, hash) = try await fetcher.fetchAndHash(assetId: "asset-1") { url in
            "len=\(try Data(contentsOf: url).count)"
        }
        XCTAssertEqual(hash, "len=5", "哈希函数拿到的是完整文件")
        fetched.discard()

        struct HasherBroke: Error {}
        do {
            _ = try await fetcher.fetchAndHash(assetId: "asset-1") { _ in throw HasherBroke() }
            XCTFail("expected hasher error")
        } catch is HasherBroke {}
        XCTAssertEqual(leftovers(), [], "哈希失败也不留临时文件")
    }

    // MARK: D4 分类：网络 → 等待、不计次；不可得 → 计次；源已删；本地空间

    func testNetworkFailureMidDownloadIsWaitNotFailureAndLeavesNothing() async {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let source = FakeOriginalSource(steps: [.chunk(Data(repeating: 7, count: 1024)), .fail(offline)])
        let fetcher = OriginalFetcher(source: source, tempRoot: root)

        do {
            _ = try await fetcher.fetch(assetId: "asset-1")
            XCTFail("expected failure")
        } catch let failure as OriginalFetchFailure {
            guard case .network = failure else { return XCTFail("got \(failure)") }
            XCTAssertFalse(failure.countsAgainstFailureBudget, "网络原因不扣失败预算")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(leftovers(), [], "下到一半断网，半截文件已删")
    }

    func testUnavailableResourceCountsAgainstBudget() async {
        let missing = NSError(domain: PHPhotosErrorDomain, code: PHPhotosError.missingResource.rawValue)
        let fetcher = OriginalFetcher(source: FakeOriginalSource(steps: [.fail(missing)]), tempRoot: root)
        do {
            _ = try await fetcher.fetch(assetId: "asset-1")
            XCTFail("expected failure")
        } catch let failure as OriginalFetchFailure {
            guard case .unavailable = failure else { return XCTFail("got \(failure)") }
            XCTAssertTrue(failure.countsAgainstFailureBudget)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testSourceMissingAndNoOriginalResourcePassThroughUntouched() async {
        for expected in [OriginalFetchFailure.sourceMissing, .unavailable(reason: "no original resource")] {
            let source = FakeOriginalSource(steps: [])
            source.resolveResult = .failure(expected)
            do {
                _ = try await OriginalFetcher(source: source, tempRoot: root).fetch(assetId: "gone")
                XCTFail("expected failure")
            } catch {
                XCTAssertEqual(error as? OriginalFetchFailure, expected)
            }
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testLocalWriteOutOfSpaceIsItsOwnCategory() async {
        let full = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                           userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        let fetcher = OriginalFetcher(source: FakeOriginalSource(steps: [.fail(full)]), tempRoot: root)
        do {
            _ = try await fetcher.fetch(assetId: "asset-1")
            XCTFail("expected failure")
        } catch let failure as OriginalFetchFailure {
            guard case .localStorageFull = failure else { return XCTFail("got \(failure)") }
            XCTAssertFalse(failure.countsAgainstFailureBudget, "手机没空间不是这张照片的错")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testCancellationStopsDownloadThrowsCancellationErrorAndCleansUp() async throws {
        let source = FakeOriginalSource(steps: [.chunk(Data(repeating: 1, count: 4096)), .hangUntilCancelled])
        let fetcher = OriginalFetcher(source: source, tempRoot: root)

        let task = Task { try await fetcher.fetch(assetId: "asset-1") }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(leftovers().count, 1, "下载进行中，临时目录存在")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(leftovers(), [], "取消后半截文件已删")
    }

    func testPurgeLeftoversClearsCrashRemnants() throws {
        let stale = root.appendingPathComponent("crashed-run")
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data([1]).write(to: stale.appendingPathComponent("original.jpg"))
        OriginalFetcher(source: FakeOriginalSource(steps: []), tempRoot: root).purgeLeftovers()
        XCTAssertEqual(leftovers(), [])
    }

    // MARK: 分类表

    func testClassifierTable() {
        func c(_ domain: String, _ code: Int, underlying: NSError? = nil) -> OriginalFetchFailure {
            var info: [String: Any] = [:]
            if let underlying { info[NSUnderlyingErrorKey] = underlying }
            return OriginalFetchErrorClassifier.classify(NSError(domain: domain, code: code, userInfo: info))
        }
        func kind(_ f: OriginalFetchFailure) -> String {
            switch f {
            case .sourceMissing: return "missing"
            case .network: return "network"
            case .localStorageFull: return "space"
            case .unavailable: return "unavailable"
            }
        }
        XCTAssertEqual(kind(c(NSURLErrorDomain, NSURLErrorTimedOut)), "network")
        XCTAssertEqual(kind(c(NSURLErrorDomain, NSURLErrorNetworkConnectionLost)), "network")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3169)), "network", "PHPhotosErrorNetworkError")
        XCTAssertEqual(kind(c(NSPOSIXErrorDomain, Int(ENETUNREACH))), "network")
        XCTAssertEqual(kind(c("CloudPhotoLibraryErrorDomain", 1005, underlying: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))), "network",
                       "外层是 iCloud 的错误、里层是断网：按里层归为网络")
        XCTAssertEqual(kind(c("CloudPhotoLibraryErrorDomain", 1005)), "unavailable", "认不出原因的 iCloud 错误不许猜成网络")
        XCTAssertEqual(kind(c(NSURLErrorDomain, NSURLErrorCancelled)), "unavailable", "URL 层的取消不是网络问题")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3164)), "unavailable", "networkAccessRequired 只会在没开网络时出现，是编码错误，不等网络")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3303)), "unavailable", "missingResource")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3302)), "unavailable", "invalidResource")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3306)), "unavailable", "requestNotSupportedForAsset")
        XCTAssertEqual(kind(c(PHPhotosErrorDomain, 3305)), "space", "notEnoughSpace")
        XCTAssertEqual(kind(c(NSPOSIXErrorDomain, Int(ENOSPC))), "space")
        XCTAssertTrue(OriginalFetchErrorClassifier.isUserCancelled(NSError(domain: PHPhotosErrorDomain, code: 3072)))
    }

    // MARK: 资源选择

    func testOriginalResourceSelection() {
        // 未编辑 × 照片 / 视频
        XCTAssertEqual(selectOriginalResource(types: [.photo], mediaType: .image), 0, "未编辑照片取 .photo")
        XCTAssertEqual(selectOriginalResource(types: [.video], mediaType: .video), 0, "未编辑视频取 .video")
        // 编辑过 × 照片 / 视频
        XCTAssertEqual(selectOriginalResource(types: [.photo, .adjustmentData, .fullSizePhoto], mediaType: .image), 2, "编辑过的照片取 .fullSizePhoto")
        XCTAssertEqual(selectOriginalResource(types: [.fullSizeVideo, .video, .adjustmentData], mediaType: .video), 0, "编辑过的视频取 .fullSizeVideo")
        // 其他
        XCTAssertEqual(selectOriginalResource(types: [.photo, .pairedVideo], mediaType: .image), 0, "实况只取静态图")
        XCTAssertEqual(selectOriginalResource(types: [.photo, .pairedVideo, .fullSizePhoto, .fullSizePairedVideo], mediaType: .image), 2, "编辑过的实况只取编辑后静态图")
        XCTAssertEqual(selectOriginalResource(types: [.photo, .alternatePhoto], mediaType: .image), 0, "RAW+JPEG 取 .photo")
        XCTAssertEqual(selectOriginalResource(types: [.fullSizePhoto], mediaType: .image), 0, "只有渲染结果也取它")
        XCTAssertNil(selectOriginalResource(types: [.adjustmentData], mediaType: .image), "没有任何图片资源：不可得")
        XCTAssertNil(selectOriginalResource(types: [.photo], mediaType: .video), "类型不匹配：不可得")
        XCTAssertNil(selectOriginalResource(types: [.audio], mediaType: .audio))
    }

    // MARK: Live Photo 配对视频（.pairedVideo）提取

    func testPairedVideoResourceSelection() {
        XCTAssertEqual(
            selectPairedVideoResource(types: [.photo, .pairedVideo], mediaType: .image, mediaSubtypes: [.photoLive]),
            1,
            "未编辑实况取 .pairedVideo"
        )
        XCTAssertEqual(
            selectPairedVideoResource(
                types: [.photo, .pairedVideo, .adjustmentData, .fullSizePhoto, .fullSizePairedVideo],
                mediaType: .image,
                mediaSubtypes: [.photoLive]
            ),
            4,
            "编辑后仍为实况的取 .fullSizePairedVideo"
        )
        XCTAssertEqual(
            selectPairedVideoResource(
                types: [.photo, .pairedVideo, .adjustmentData, .fullSizePhoto],
                mediaType: .image,
                mediaSubtypes: [.photoLive]
            ),
            1,
            "仍含 .photoLive 但未单另渲染视频时回退取 .pairedVideo"
        )
        XCTAssertNil(
            selectPairedVideoResource(
                types: [.photo, .pairedVideo, .adjustmentData, .fullSizePhoto],
                mediaType: .image,
                mediaSubtypes: []
            ),
            "反证：被编辑成静图（关闭实况，无 .photoLive）即使库里留着回退底座 .pairedVideo 也必须返回 nil"
        )
        XCTAssertNil(
            selectPairedVideoResource(types: [.photo], mediaType: .image, mediaSubtypes: [.photoLive]),
            "标记实况但缺配对视频资源时返回 nil"
        )
        XCTAssertNil(
            selectPairedVideoResource(types: [.photo], mediaType: .image, mediaSubtypes: []),
            "普通静图返回 nil"
        )
        XCTAssertNil(
            selectPairedVideoResource(types: [.video, .pairedVideo], mediaType: .video, mediaSubtypes: []),
            "纯视频返回 nil"
        )
    }

    func testPhotoKitResourceRequestOptionsAllowNetworkAccess() {
        let options = PhotoKitOriginalSource.makeResourceRequestOptions()
        XCTAssertTrue(options.isNetworkAccessAllowed, "iCloud 优化存储下的实况 MOV 必须允许走网络拉取")
    }

    func testFetchPairedVideoStreamsMovAndHashAndCleansUpTempFile() async throws {
        let movInfo = OriginalResourceInfo(
            assetId: "live-1",
            originalFilename: "IMG_0001.MOV",
            uniformTypeIdentifier: "com.apple.quicktime-movie",
            resourceType: .pairedVideo
        )
        let source = FakeOriginalSource(
            pairedVideoResult: .success(.resource(movInfo)),
            steps: [.chunk(Data("ftypqt  ".utf8)), .chunk(Data("moovdata".utf8))]
        )
        source.local = false
        let fetcher = OriginalFetcher(source: source, tempRoot: root)
        let localities = LockedValues()

        let result = try await fetcher.fetchPairedVideoAndHash(
            assetId: "live-1",
            onLocality: { localities.append($0) },
            hashFile: { url in "blake3:\(try Data(contentsOf: url).count)" }
        )
        guard case let .fetched(original, hash) = result else {
            return XCTFail("expected .fetched, got \(result)")
        }
        XCTAssertEqual(try Data(contentsOf: original.fileURL), Data("ftypqt  moovdata".utf8))
        XCTAssertEqual(original.sizeBytes, 16)
        XCTAssertEqual(original.fileURL.pathExtension, "MOV")
        XCTAssertEqual(original.info.resourceType, .pairedVideo)
        XCTAssertEqual(original.info.mimeType, "video/quicktime")
        XCTAssertEqual(hash, "blake3:16")
        XCTAssertEqual(localities.values, [false])
        XCTAssertEqual(leftovers().count, 1)

        original.discard()
        XCTAssertEqual(leftovers(), [], "上传/哈希后立即清理临时 MOV 文件（1x temp 不变量）")
    }

    func testFetchPairedVideoReturnsNoPairedVideoWhenEditedToStillAndLeavesZeroTempFiles() async throws {
        let source = FakeOriginalSource(pairedVideoResult: .success(.noPairedVideo), steps: [])
        let fetcher = OriginalFetcher(source: source, tempRoot: root)

        let rawResult = try await fetcher.fetchPairedVideo(assetId: "edited-still-1")
        guard case .noPairedVideo = rawResult else {
            return XCTFail("expected .noPairedVideo")
        }
        let hashedResult = try await fetcher.fetchPairedVideoAndHash(assetId: "edited-still-1") { _ in
            XCTFail("noPairedVideo 不应调用哈希函数")
            return "never"
        }
        guard case .noPairedVideo = hashedResult else {
            return XCTFail("expected .noPairedVideo")
        }
        XCTAssertEqual(leftovers(), [], "无配对视频时不落任何临时文件")
    }

    func testFetchPairedVideoRejectsZeroByteStreamAndNonPairedResourceType() async {
        // 0 字节返回绝不允许当作真实 MOV 放行，且临时目录必须立即删除。
        let movInfo = OriginalResourceInfo(
            assetId: "live-empty",
            originalFilename: "IMG_0002.MOV",
            uniformTypeIdentifier: "com.apple.quicktime-movie",
            resourceType: .pairedVideo
        )
        let emptyFetcher = OriginalFetcher(
            source: FakeOriginalSource(pairedVideoResult: .success(.resource(movInfo)), steps: []),
            tempRoot: root
        )
        do {
            _ = try await emptyFetcher.fetchPairedVideo(assetId: "live-empty")
            XCTFail("expected unavailable failure for zero-byte paired video")
        } catch let failure as OriginalFetchFailure {
            guard case .unavailable = failure else { return XCTFail("got \(failure)") }
            XCTAssertTrue(failure.countsAgainstFailureBudget)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(leftovers(), [])

        // 资源类型不是 .pairedVideo / .fullSizePairedVideo 也绝不允许放行。
        let wrongInfo = OriginalResourceInfo(
            assetId: "live-wrong",
            originalFilename: "IMG_0002.HEIC",
            uniformTypeIdentifier: "public.heic",
            resourceType: .photo
        )
        let wrongFetcher = OriginalFetcher(
            source: FakeOriginalSource(pairedVideoResult: .success(.resource(wrongInfo)), steps: [.chunk(Data([1, 2, 3]))]),
            tempRoot: root
        )
        do {
            _ = try await wrongFetcher.fetchPairedVideo(assetId: "live-wrong")
            XCTFail("expected unavailable failure for non-pairedVideo resource")
        } catch let failure as OriginalFetchFailure {
            guard case .unavailable = failure else { return XCTFail("got \(failure)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(leftovers(), [])
    }

    func testFetchPairedVideoPropagatesSourceMissingNetworkHashFailureAndCancellationWithCleanup() async throws {
        // sourceMissing
        let missingSource = FakeOriginalSource(pairedVideoResult: .failure(.sourceMissing), steps: [])
        do {
            _ = try await OriginalFetcher(source: missingSource, tempRoot: root).fetchPairedVideo(assetId: "deleted")
            XCTFail("expected sourceMissing")
        } catch {
            XCTAssertEqual(error as? OriginalFetchFailure, .sourceMissing)
        }

        // 中途断网 → network（不扣失败预算）且删掉半截临时文件
        let movInfo = OriginalResourceInfo(
            assetId: "live-net",
            originalFilename: "IMG_0003.MOV",
            uniformTypeIdentifier: "com.apple.quicktime-movie",
            resourceType: .fullSizePairedVideo
        )
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let netSource = FakeOriginalSource(
            pairedVideoResult: .success(.resource(movInfo)),
            steps: [.chunk(Data(repeating: 9, count: 512)), .fail(offline)]
        )
        do {
            _ = try await OriginalFetcher(source: netSource, tempRoot: root).fetchPairedVideo(assetId: "live-net")
            XCTFail("expected network failure")
        } catch let failure as OriginalFetchFailure {
            guard case .network = failure else { return XCTFail("got \(failure)") }
            XCTAssertFalse(failure.countsAgainstFailureBudget)
        }
        XCTAssertEqual(leftovers(), [])

        // 哈希失败或返回空白哈希 → 立即删临时文件
        let okSource = FakeOriginalSource(pairedVideoResult: .success(.resource(movInfo)), steps: [.chunk(Data("mov".utf8))])
        struct HashBoom: Error {}
        do {
            _ = try await OriginalFetcher(source: okSource, tempRoot: root).fetchPairedVideoAndHash(assetId: "live-net") { _ in
                throw HashBoom()
            }
            XCTFail("expected HashBoom")
        } catch is HashBoom {}
        XCTAssertEqual(leftovers(), [])

        do {
            _ = try await OriginalFetcher(source: okSource, tempRoot: root).fetchPairedVideoAndHash(assetId: "live-net") { _ in
                "   "
            }
            XCTFail("expected unavailable for blank hash")
        } catch let failure as OriginalFetchFailure {
            guard case .unavailable = failure else { return XCTFail("got \(failure)") }
        }
        XCTAssertEqual(leftovers(), [])

        // 取消时立刻清理半截临时文件
        let hangSource = FakeOriginalSource(
            pairedVideoResult: .success(.resource(movInfo)),
            steps: [.chunk(Data(repeating: 1, count: 1024)), .hangUntilCancelled]
        )
        let (chunkStream, chunkContinuation) = AsyncStream<Void>.makeStream()
        let fetcher = OriginalFetcher(source: hangSource, tempRoot: root)
        let task = Task {
            try await fetcher.fetchPairedVideo(assetId: "live-net", progress: { _ in
                chunkContinuation.yield()
            })
        }
        for await _ in chunkStream { break }
        XCTAssertEqual(leftovers().count, 1)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(leftovers(), [])
    }
}

private final class LockedValues: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Bool] = []
    func append(_ v: Bool) { lock.lock(); _values.append(v); lock.unlock() }
    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return _values }
}

private final class ProtectionRecordingFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private var dirProtection: [String: FileProtectionType] = [:]
    private var fileProtection: [String: FileProtectionType] = [:]

    var createdDirProtection: [String: FileProtectionType] { lock.lock(); defer { lock.unlock() }; return dirProtection }
    var createdFileProtection: [String: FileProtectionType] { lock.lock(); defer { lock.unlock() }; return fileProtection }

    override func createDirectory(
        at url: URL,
        withIntermediateDirectories createIntermediates: Bool,
        attributes: [FileAttributeKey: Any]? = nil
    ) throws {
        if let protection = attributes?[.protectionKey] as? FileProtectionType {
            lock.lock(); dirProtection[url.standardizedFileURL.path] = protection; lock.unlock()
        }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }

    override func createFile(
        atPath path: String,
        contents data: Data?,
        attributes attr: [FileAttributeKey: Any]? = nil
    ) -> Bool {
        if let protection = attr?[.protectionKey] as? FileProtectionType {
            lock.lock(); fileProtection[URL(fileURLWithPath: path).standardizedFileURL.path] = protection; lock.unlock()
        }
        return super.createFile(atPath: path, contents: data, attributes: attr)
    }
}
