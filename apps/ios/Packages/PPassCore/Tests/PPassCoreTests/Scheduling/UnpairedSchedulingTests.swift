// 未配对后台任务门禁与断开全部取消测试。
import Foundation
import XCTest
@testable import PPassCore

final class UnpairedSchedulingTests: XCTestCase {
    private func scheduler(_ dir: TempDir, _ submitter: RecordingSubmitter, paired: Locked<Bool>) -> PlannedWakeScheduler {
        PlannedWakeScheduler(directory: dir.url, submitter: submitter, logger: NoopLogger(), isPaired: { paired.get() })
    }

    /// 未配对时不向系统提交任何后台任务，配对后恢复提交。
    func testNothingIsSubmittedWhileUnpaired() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let paired = Locked(false)
        let s = scheduler(dir, submitter, paired: paired)
        s.ensureScheduled()
        s.ensureShortScheduled()
        s.scheduleUnreachableProbes()
        s.scheduleWhenConditionsMet(.wifi)
        s.setBacklog(true)
        s.didRun(.periodic)
        XCTAssertEqual(submitter.submitted.get().count, 0, "未配对不挂长任务与夜间长任务")
        XCTAssertEqual(submitter.shorts.get().count, 0, "未配对不挂短任务")

        paired.set(true)
        s.ensureScheduled()
        s.ensureShortScheduled()
        XCTAssertEqual(submitter.submitted.get().map(\.identifier), [BackgroundWakePlanner.identifier, BackgroundWakePlanner.nightlyIdentifier])
        XCTAssertEqual(submitter.shorts.get().count, 1)
    }

    /// 断开删除计划并取消所有长/短后台请求，之后重排不再提交。
    func testStopCancelsEverythingAndNothingComesBackAfterwards() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let paired = Locked(true)
        let s = scheduler(dir, submitter, paired: paired)
        s.scheduleUnreachableProbes()
        s.setBacklog(true)
        s.ensureShortScheduled()
        XCTAssertEqual(submitter.submitted.get().map(\.identifier), [BackgroundWakePlanner.identifier, BackgroundWakePlanner.nightlyIdentifier])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.file(PlannedWakeScheduler.fileName).path))

        s.stop()
        paired.set(false) // 清理删了配对记录
        XCTAssertEqual(submitter.cancels.get(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.file(PlannedWakeScheduler.fileName).path))
        s.ensureScheduled()
        s.ensureShortScheduled()
        s.cancelUnreachableProbes()
        s.setBacklog(true)
        XCTAssertEqual(submitter.submitted.get().count, 2, "取消之后不再有新的提交（含 nightly）")
        XCTAssertEqual(submitter.shorts.get().count, 1)
    }

    /// 试用到期或账本不可读（allowsScheduling=false）时取消待执行后台请求、保留唤醒计划，恢复可写后无需重配自动续挂。
    func testEntitlementSuspensionCancelsSystemRequestsWithoutDeletingPlanAndResumesWhenAllowed() {
        let dir = TempDir()
        let submitter = RecordingSubmitter()
        let allowed = Locked(true)
        let s = PlannedWakeScheduler(
            directory: dir.url,
            submitter: submitter,
            logger: NoopLogger(),
            isPaired: { true },
            allowsScheduling: { allowed.get() }
        )

        s.setBacklog(true)
        s.ensureShortScheduled()
        XCTAssertEqual(submitter.submitted.get().count, 1)
        XCTAssertEqual(submitter.shorts.get().count, 1)
        let planURL = dir.file(PlannedWakeScheduler.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: planURL.path))
        let savedPlanBefore = s.plan

        allowed.set(false)
        s.cancelPendingRequests()
        XCTAssertEqual(submitter.cancels.get(), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: planURL.path), "试用到期不得删除后台唤醒计划文件")
        XCTAssertEqual(s.plan, savedPlanBefore)

        s.ensureScheduled()
        s.ensureShortScheduled()
        s.setBacklog(true)
        XCTAssertEqual(submitter.submitted.get().count, 1, "只读门禁期间禁止新增提交")
        XCTAssertEqual(submitter.shorts.get().count, 1)

        allowed.set(true)
        s.ensureScheduled()
        s.ensureShortScheduled()
        XCTAssertEqual(submitter.submitted.get().count, 3, "解锁或宽限激活后按既有计划无缝恢复提交")
        XCTAssertEqual(submitter.shorts.get().count, 2)
    }
}
