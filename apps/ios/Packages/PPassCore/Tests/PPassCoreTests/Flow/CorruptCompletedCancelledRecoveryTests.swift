// #2480（INV-2480-4 / TC-CORE-038）：验证生产旧端 iOS 解析桌面针对已证坏件 completed 元组返回的
// `cancelled` 状态时，将其归类为可无损路径重试的 `.pathFailure("cancelled")` 并触发携带新 provider 票据的
// 重新 `flow.offer`、单件失败计数不增（attempts == 0）；反证：`not_found` 会抛出 `InconsistentReply`
// 并被 `classifyDeliveryFailure` 归类为 `.itemFailure` 消耗失败计数。
import Foundation
import XCTest
@testable import PPassCore

final class CorruptCompletedCancelledRecoveryTests: XCTestCase {

    func testProductionParserClassifiesCancelledAsLosslessPathRetryAndNotFoundAsItemFailure() throws {
        // 1) 正证：生产 `flowStatusPollOutcome` 收到桌面坏件返回的 "cancelled" → `.cancelled`（不抛错）。
        let cancelledReply = FlowStatusReply(state: "cancelled", receipt: nil, taskRunning: false)
        XCTAssertEqual(try flowStatusPollOutcome(cancelledReply), .cancelled)

        // 2) 反证：若桌面错误返回 "not_found" → 生产解析抛 `InconsistentReply` → 归类为 `.itemFailure` 耗费失败计数。
        let notFoundReply = FlowStatusReply(state: "not_found", receipt: nil, taskRunning: false)
        do {
            _ = try flowStatusPollOutcome(notFoundReply)
            XCTFail("not_found 必须抛 InconsistentReply")
        } catch {
            XCTAssertTrue(error is InconsistentReply, "expected InconsistentReply, got \(error)")
            let classified = classifyDeliveryFailure(error)
            if case .itemFailure = classified {
                // 符合生产旧端行为：not_found 会扣减单件失败预算。
            } else {
                XCTFail("not_found 应归类为 itemFailure，实得 \(classified)")
            }
        }
    }

    func testFlowDeliveryPortAndEngineReofferOnCancelledWithoutIncrementingItemFailures() async throws {
        let harness = PortHarness()
        harness.timings.localStatusRecheckMs = 0
        harness.timings.statusPollDelayScale = 0

        let offerCount = Locked(0)
        harness.desktop.statusReply.set {
            // 首次轮询收到桌面因原盘文件已坏而返回的 `cancelled`（不返 not_found）。
            FlowStatusReply(state: "cancelled", receipt: nil, taskRunning: false)
        }

        // 1) 单次 deliver 收到 status="cancelled" 必须返回 `.pathFailure("cancelled")` 并暂停供数，
        //    绝不判 `.itemFailure`、绝不无票据自拉。
        let firstOutcome = try await harness.deliver()
        XCTAssertEqual(firstOutcome, .pathFailure("cancelled"))
        XCTAssertEqual(harness.desktop.offers.get().count, 1)
        XCTAssertEqual(harness.desktop.statusCalls.get(), 1)
        XCTAssertTrue(harness.provider.events.get().contains("pause:\(harness.orderId)"))

        // 2) 接入生产 `FlowEngine`：首轮收到 `.pathFailure("cancelled")` 后触发同轮重新 offer（带新 provider 票据），
        //    二次 offer 收到完好补传后的 `completed` 回执并确认入账，且单件失败计数 `attempts == 0`。
        let rig = try Rig()
        rig.photo(1, generation: 1)
        rig.delivery.script.update { script in
            script.append { _ in
                offerCount.update { $0 += 1 }
                return firstOutcome
            }
            script.append { req in
                offerCount.update { $0 += 1 }
                return FakeDelivery.confirmed(req)
            }
        }
        await rig.start()
        await rig.trigger()

        XCTAssertEqual(offerCount.get(), 2, "收到 cancelled 后必须重新触发携带新票据的 offer")
        XCTAssertEqual(try rig.state(1), .confirmed)
        XCTAssertEqual(try rig.current(1)?.attempts, 0, "cancelled 触发的重提不得增加单件失败计数")
    }
}
