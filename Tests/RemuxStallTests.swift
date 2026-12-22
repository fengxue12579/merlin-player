import XCTest

// 重封装卡住双判/重试封顶/进度总时长口径（2026-12-22 真机
// 「卡住就续播不了」）：纯逻辑单源 RemuxStallLogic。
// RemuxStallLogic 已迁入 Sources/StallMemory.swift（r5 收口，
// 已编入测试 target），本文件可直接跑。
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

// Rex 1.3 靠齐片2 播放链纯逻辑（2026-12-22）：提前结束判定/
// 重连封顶与清零/倍速切换不暂停/seek 落点防回退。接线在
// NativePlayer（直用）与 AetherKit/FSKit（独立 target 同口径
// 复刻常量 10s/20s/2 次/30s/4s/1.5s，改口径须三处同改）。
final class PlaybackRecoveryLogicTests: XCTestCase {

    // MARK: 提前结束

    func testPrematureEndMidway() {
        XCTAssertTrue(PlaybackRecoveryLogic.isPrematureEnd(
            position: 600, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
        // 预加载未起播即 ended（pos=0、总长已知）同样判
        XCTAssertTrue(PlaybackRecoveryLogic.isPrematureEnd(
            position: 0, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
    }

    func testPrematureEndNearTailIsRealEnd() {
        // 距片尾 <=10s 是真播完/片尾 seek，不重连不跳集误判
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 3595, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 3590, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
        XCTAssertTrue(PlaybackRecoveryLogic.isPrematureEnd(
            position: 3589, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
    }

    func testPrematureEndGuards() {
        // 直播无总长不走此判（各内核走断流明示/换路）
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 600, duration: 3600, isLive: true,
            wantsPlayback: true, suppressed: false))
        // 用户已暂停/抑制期（PiP/后台/中断）不重连不抢播
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 600, duration: 3600, isLive: false,
            wantsPlayback: false, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 600, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: true))
        // 总长未知/短片不判（探值误差占比太高）
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 0, duration: 0, isLive: false,
            wantsPlayback: true, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: 5, duration: 20, isLive: false,
            wantsPlayback: true, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.isPrematureEnd(
            position: .nan, duration: 3600, isLive: false,
            wantsPlayback: true, suppressed: false))
    }

    // MARK: 重连封顶/清零

    func testReconnectCap() {
        XCTAssertEqual(PlaybackRecoveryLogic.reconnectVerdict(attempts: 0),
                       .reconnect)
        XCTAssertEqual(PlaybackRecoveryLogic.reconnectVerdict(attempts: 1),
                       .reconnect)
        XCTAssertEqual(PlaybackRecoveryLogic.reconnectVerdict(attempts: 2),
                       .giveUp)
        XCTAssertEqual(PlaybackRecoveryLogic.reconnectVerdict(attempts: 3),
                       .giveUp)
    }

    func testReconnectResetOnlyAfterRealAdvance() {
        // 原地反复提前结束不清零，封顶真封顶
        XCTAssertFalse(PlaybackRecoveryLogic
            .shouldResetReconnectAttempts(position: 605,
                                          lastReconnectPosition: 600))
        XCTAssertFalse(PlaybackRecoveryLogic
            .shouldResetReconnectAttempts(position: 630,
                                          lastReconnectPosition: 600))
        // 真推进 >30s 视为自愈，长片下次断网给满额
        XCTAssertTrue(PlaybackRecoveryLogic
            .shouldResetReconnectAttempts(position: 631,
                                          lastReconnectPosition: 600))
        XCTAssertFalse(PlaybackRecoveryLogic
            .shouldResetReconnectAttempts(position: 3600,
                                          lastReconnectPosition: nil))
    }

    // MARK: 倍速切换不暂停

    func testRateChangeResume() {
        XCTAssertTrue(PlaybackRecoveryLogic.rateChangeShouldResume(
            wantsPlayback: true, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.rateChangeShouldResume(
            wantsPlayback: false, suppressed: false))
        XCTAssertFalse(PlaybackRecoveryLogic.rateChangeShouldResume(
            wantsPlayback: true, suppressed: true))
        XCTAssertFalse(PlaybackRecoveryLogic.rateChangeShouldResume(
            wantsPlayback: false, suppressed: true))
    }

    // MARK: seek 落点防回退

    func testSeekForwardHoldUntilLanded() {
        // 前拖未落点：轮询旧位不得覆盖乐观目标
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 100, target: 600, seekFrom: 100, elapsed: 1),
            .holdOptimistic)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 598, target: 600, seekFrom: 100, elapsed: 1),
            .holdOptimistic)
        // 落点容差内/落点后继续推进越过目标都算落点
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 599, target: 600, seekFrom: 100, elapsed: 1),
            .landed)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 620, target: 600, seekFrom: 100, elapsed: 2),
            .landed)
    }

    func testSeekBackwardHoldUntilLanded() {
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 600, target: 100, seekFrom: 600, elapsed: 1),
            .holdOptimistic)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 102, target: 100, seekFrom: 600, elapsed: 1),
            .holdOptimistic)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 101, target: 100, seekFrom: 600, elapsed: 1),
            .landed)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 90, target: 100, seekFrom: 600, elapsed: 1),
            .landed)
    }

    func testSeekGraceExpiryAcceptsPolled() {
        // 缓存段外/慢网 4s 未落点认轮询真值，不冻显示冒充已播到
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 100, target: 600, seekFrom: 100, elapsed: 4.1),
            .acceptPolled)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 600, target: 100, seekFrom: 600, elapsed: 10),
            .acceptPolled)
    }

    func testSeekSmallStepLandsImmediately() {
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 100, target: 101, seekFrom: 100, elapsed: 0.5),
            .landed)
        XCTAssertEqual(PlaybackRecoveryLogic.seekPollVerdict(
            polled: 100, target: 100, seekFrom: 100, elapsed: 0.5),
            .landed)
    }
}
