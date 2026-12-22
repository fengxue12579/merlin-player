import XCTest

// 重封装卡住双判/重试封顶/进度总时长口径（2026-12-22 真机
// 「卡住就续播不了」）：纯逻辑单源 RemuxStallLogic。
// 注意：该类型现定义在 Sources/RemuxRoute.swift，未编入测试
// target（拖 RemuxKit/Network/UIKit），test-closure-audit 会报
// 泄漏——收口须把 RemuxStallLogic 原样迁到已编入测试的
// StallMemory.swift 或抽纯文件入 project.yml 两 target，
// 迁完本文件零改动即可跑。见 gate 报告针脚建议。
final class RemuxStallTests: XCTestCase {

    private func verdict(headStall: Int = 0, producedStall: Int = 0,
                         produced: Double = 100, head: Double = 50,
                         finished: Bool = false, paused: Bool = false,
                         suppressed: Bool = false, isLive: Bool = false)
        -> RemuxStallLogic.Verdict {
        RemuxStallLogic.verdict(
            headStallSeconds: headStall, producedStallSeconds: producedStall,
            produced: produced, head: head, finished: finished,
            paused: paused, suppressed: suppressed, isLive: isLive)
    }

    // MARK: 双判

    func testProducedStallAtEdgeRebuilds() {
        XCTAssertEqual(verdict(producedStall: 10, produced: 51, head: 50),
                       .rebuildProducedStall)
        // produced==0 首片不出同样判（旧 produced>0 守卫放行冻帧）
        XCTAssertEqual(verdict(producedStall: 10, produced: 0, head: 0),
                       .rebuildProducedStall)
        // 产出领先远（背压暂停）停滞不判
        XCTAssertEqual(verdict(producedStall: 30, produced: 500, head: 50),
                       .ok)
        XCTAssertEqual(verdict(producedStall: 9, produced: 51, head: 50),
                       .ok)
    }

    func testHeadStallWithDataAheadRebuilds() {
        // 产出在涨/数据在前但播放头冻住（EVENT 新片到不续播）
        XCTAssertEqual(verdict(headStall: 12, produced: 200, head: 50),
                       .rebuildHeadStall)
        XCTAssertEqual(verdict(headStall: 11, produced: 200, head: 50), .ok)
        // 直播 8s
        XCTAssertEqual(verdict(headStall: 8, produced: 200, head: 50,
                               isLive: true), .rebuildHeadStall)
    }

    func testCatchUpWaitDoesNotRebuild() {
        // 续播追赶：产出远低于续播位且在涨，播放头不动只等+提示
        XCTAssertEqual(verdict(headStall: 60, producedStall: 0,
                               produced: 120, head: 1800), .waitEdge)
        // 追赶中产出也停了：产出停滞判重建（不死等）
        XCTAssertEqual(verdict(headStall: 60, producedStall: 10,
                               produced: 120, head: 1800),
                       .rebuildProducedStall)
    }

    func testPausedSuppressedFinishedNeverRebuild() {
        XCTAssertEqual(verdict(headStall: 99, producedStall: 99,
                               produced: 51, head: 50, paused: true), .ok)
        XCTAssertEqual(verdict(headStall: 99, producedStall: 99,
                               produced: 51, head: 50, suppressed: true), .ok)
        XCTAssertEqual(verdict(headStall: 99, producedStall: 99,
                               produced: 51, head: 50, finished: true), .ok)
    }

    func testWaitEdgeHintThreshold() {
        XCTAssertEqual(verdict(headStall: 2, produced: 51, head: 50),
                       .waitEdge)
        XCTAssertEqual(verdict(headStall: 1, produced: 51, head: 50), .ok)
        XCTAssertEqual(verdict(headStall: 5, produced: 200, head: 50), .ok)
    }

    // MARK: 重试封顶

    func testRebuildCap() {
        XCTAssertTrue(RemuxStallLogic.canRebuild(attempts: 0))
        XCTAssertTrue(RemuxStallLogic.canRebuild(attempts: 2))
        XCTAssertFalse(RemuxStallLogic.canRebuild(attempts: 3))
        XCTAssertFalse(RemuxStallLogic.canRebuild(attempts: 4))
    }

    // MARK: 进度总时长固定

    func testDisplayTotalFixedWhenKnown() {
        // 探到真总长：产出涨分母不动（不一段段加）
        for produced in [0.0, 60, 600, 3599] {
            XCTAssertEqual(RemuxStallLogic.displayTotal(
                knownTotal: 3600, produced: produced, finished: false), 3600)
        }
        // 产出明显越过探值（探值严重偏小）认现实抬升
        XCTAssertEqual(RemuxStallLogic.displayTotal(
            knownTotal: 600, produced: 900, finished: false), 900)
    }

    func testDisplayTotalUnknownFallsBackToProduced() {
        XCTAssertEqual(RemuxStallLogic.displayTotal(
            knownTotal: 0, produced: 123, finished: false), 123)
        XCTAssertEqual(RemuxStallLogic.displayTotal(
            knownTotal: 0, produced: 0, finished: false), 0)
    }

    // MARK: 等待提示文案

    func testEdgeWaitHint() {
        XCTAssertEqual(RemuxStallLogic.edgeWaitHint(
            produced: 120, head: 1800, knownTotal: 3600),
            "重封装产出追赶中：已产出 2:00 / 续播位 30:00")
        XCTAssertEqual(RemuxStallLogic.edgeWaitHint(
            produced: 600, head: 599, knownTotal: 3600),
            "等待重封装产出：已产出 10:00 / 总 60:00")
        XCTAssertEqual(RemuxStallLogic.edgeWaitHint(
            produced: 600, head: 599, knownTotal: 0),
            "等待重封装产出：已产出 10:00")
    }
}
