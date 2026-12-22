import XCTest

// Rex 1.3 靠齐片1：模块异常自动暂停 + 流式内存累计保护纯逻辑。
// 暂停须真拦调用路径（JSModuleHost.runResolved 门禁查
// ModulePauseStore.pausedState）、恢复须真放行（resume 清状态后
// pausedState 回 nil），此处测策略/持久化/预算判定本身；
// 入口接线与角标 UI 无单测覆盖，靠 gate 针脚与真机（未关闭）。
final class ModulePauseTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var suiteName: String?

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(
                forName: suiteName)
        }
        suiteName = nil
        super.tearDown()
    }

    private func isolatedStore() -> ModulePauseStore {
        let name = "ModulePauseTests." + UUID().uuidString
        suiteName = name
        let defaults = UserDefaults(suiteName: name)!
        return ModulePauseStore(defaults: defaults, key: "pause.test")
    }

    // MARK: 策略：阈值/窗口/原因

    func testThresholdPausesOnThirdAnomalyInWindow() {
        var state = ModulePauseState()
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "search", now: t0)
        XCTAssertFalse(state.isPaused)
        state = ModulePausePolicy.recording(
            state, kind: .exception, entry: "detail",
            now: t0.addingTimeInterval(60))
        XCTAssertFalse(state.isPaused)
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "resolve",
            now: t0.addingTimeInterval(120))
        XCTAssertTrue(state.isPaused)
        XCTAssertEqual(state.pausedAt, t0.addingTimeInterval(120))
        XCTAssertEqual(state.pauseReason,
                       "10 分钟内超时 2 次、异常 1 次")
    }

    func testWindowExpiryPreventsPause() {
        var state = ModulePauseState()
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a", now: t0)
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(60))
        // 第三次落在窗口外：前两次已过期，只剩本次，不暂停
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(
                ModulePausePolicy.windowSeconds + 61))
        XCTAssertFalse(state.isPaused)
        XCTAssertEqual(state.events.count, 1)
    }

    func testOverLimitKindInReason() {
        var state = ModulePauseState()
        for i in 0..<3 {
            state = ModulePausePolicy.recording(
                state, kind: .overLimit, entry: "http",
                now: t0.addingTimeInterval(TimeInterval(i * 10)))
        }
        XCTAssertTrue(state.isPaused)
        XCTAssertEqual(state.pauseReason, "10 分钟内超限 3 次")
    }

    func testPausedStateDoesNotAppendOrChangeReason() {
        var state = ModulePauseState()
        for i in 0..<3 {
            state = ModulePausePolicy.recording(
                state, kind: .exception, entry: "a",
                now: t0.addingTimeInterval(TimeInterval(i)))
        }
        let paused = state
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "b",
            now: t0.addingTimeInterval(3600))
        XCTAssertEqual(state, paused)
    }

    func testSuccessClearsCountButDoesNotResumePaused() {
        var state = ModulePauseState()
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a", now: t0)
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(10))
        state = ModulePausePolicy.recordingSuccess(state)
        XCTAssertEqual(state.events.count, 0)
        XCTAssertFalse(state.isPaused)
        // 清零后两次异常不暂停（须重新累计到阈值）
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(20))
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(30))
        XCTAssertFalse(state.isPaused)
        // 已暂停后迟到成功不自动解停，只认一键恢复
        state = ModulePausePolicy.recording(
            state, kind: .timeout, entry: "a",
            now: t0.addingTimeInterval(40))
        XCTAssertTrue(state.isPaused)
        state = ModulePausePolicy.recordingSuccess(state)
        XCTAssertTrue(state.isPaused)
    }

    func testPausedMessageNamesReasonAndRecovery() {
        XCTAssertNil(ModulePausePolicy.pausedMessage(ModulePauseState()))
        var state = ModulePauseState()
        for i in 0..<3 {
            state = ModulePausePolicy.recording(
                state, kind: .timeout, entry: "a",
                now: t0.addingTimeInterval(TimeInterval(i)))
        }
        let message = ModulePausePolicy.pausedMessage(state)
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("已自动暂停"))
        XCTAssertTrue(message!.contains("超时 3 次"))
        XCTAssertTrue(message!.contains("恢复模块"))
    }

    // MARK: 失败分类（防双计/宿主错误误记）

    func testClassifyFailure() {
        // 超限已在 http 源头记 overLimit，入口分类回 nil 防双计
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "响应超过 32MiB 上限"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "文件超过 4MiB 上限"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "模块请求累计响应超限，已取消（并发合计上限 64MiB）"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "返回结果超过 32MiB 上限，已取消处理"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "请求体超过 32MiB 上限"))
        // 宿主侧错误不记模块异常
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "moduleConfig 不可 JSON 化，未运行: x"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "执行已取消（超时）"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "模块已自动暂停（10 分钟内超时 3 次），未执行本次调用"))
        XCTAssertNil(ModulePausePolicy.classifyFailure(
            message: "模块上次执行超时仍未恢复，已暂停重试（约 60 秒后再试）"))
        // 模块自身抛错记 exception
        XCTAssertEqual(ModulePausePolicy.classifyFailure(
            message: "站方返回 404"), .exception)
        XCTAssertEqual(ModulePausePolicy.classifyFailure(
            message: "模块没有 search 入口"), .exception)
    }

    // MARK: 持久化 store：暂停/恢复真放行

    func testStorePersistsPauseAndResumeClears() {
        let store = isolatedStore()
        for i in 0..<3 {
            store.recordAnomaly(
                moduleId: "mod.a", kind: .timeout, entry: "search",
                now: t0.addingTimeInterval(TimeInterval(i)))
        }
        XCTAssertNotNil(store.pausedState(moduleId: "mod.a"))
        XCTAssertEqual(store.pausedStates().count, 1)
        // 新实例同 defaults 读回：重启后仍暂停
        let name = suiteName!
        let reopened = ModulePauseStore(
            defaults: UserDefaults(suiteName: name)!, key: "pause.test")
        XCTAssertNotNil(reopened.pausedState(moduleId: "mod.a"))
        // 一键恢复清状态与计数：门禁查询回 nil 即放行
        reopened.resume(moduleId: "mod.a")
        XCTAssertNil(reopened.pausedState(moduleId: "mod.a"))
        XCTAssertNil(reopened.state(moduleId: "mod.a"))
        XCTAssertTrue(reopened.pausedStates().isEmpty)
        // 恢复后单次异常重新计数，不立即再暂停
        let after = reopened.recordAnomaly(
            moduleId: "mod.a", kind: .timeout, entry: "search",
            now: t0.addingTimeInterval(100))
        XCTAssertFalse(after.isPaused)
        XCTAssertEqual(after.events.count, 1)
    }

    func testStoreIgnoresProbeAndIsolatesModules() {
        let store = isolatedStore()
        for i in 0..<5 {
            store.recordAnomaly(
                moduleId: "probe", kind: .exception, entry: "__meta",
                now: t0.addingTimeInterval(TimeInterval(i)))
        }
        XCTAssertNil(store.state(moduleId: "probe"))
        for i in 0..<3 {
            store.recordAnomaly(
                moduleId: "mod.bad", kind: .exception, entry: "a",
                now: t0.addingTimeInterval(TimeInterval(i)))
        }
        XCTAssertNotNil(store.pausedState(moduleId: "mod.bad"))
        XCTAssertNil(store.pausedState(moduleId: "mod.good"))
        store.recordSuccess(moduleId: "mod.bad")
        XCTAssertNotNil(store.pausedState(moduleId: "mod.bad"))
        store.clear(moduleId: "mod.bad")
        XCTAssertNil(store.pausedState(moduleId: "mod.bad"))
    }

    func testStoreSuccessClearsPersistedCount() {
        let store = isolatedStore()
        store.recordAnomaly(moduleId: "mod.a", kind: .exception,
                            entry: "a", now: t0)
        store.recordAnomaly(moduleId: "mod.a", kind: .exception,
                            entry: "a",
                            now: t0.addingTimeInterval(10))
        store.recordSuccess(moduleId: "mod.a")
        XCTAssertNil(store.state(moduleId: "mod.a"))
    }

    // MARK: 累计字节预算

    func testByteBudgetAggregateCapAcrossRequests() {
        var budget = ModuleByteBudget()
        let mib = 1024 * 1024
        // 两个默认上限请求各缓冲 32MiB 恰达累计 64MiB
        XCTAssertTrue(budget.tryReserve(32 * mib,
                                        requestLimit: 32 * mib))
        XCTAssertTrue(budget.tryReserve(32 * mib,
                                        requestLimit: 32 * mib))
        XCTAssertEqual(budget.inFlightBytes, 64 * mib)
        // 第三个并发请求再来 1 字节即超累计，取消
        XCTAssertFalse(budget.tryReserve(1, requestLimit: 32 * mib))
        XCTAssertEqual(budget.inFlightBytes, 64 * mib)
        // 释放后额度归还，可再预留
        budget.release(32 * mib)
        XCTAssertTrue(budget.tryReserve(32 * mib,
                                        requestLimit: 32 * mib))
        budget.release(1024 * mib)
        XCTAssertEqual(budget.inFlightBytes, 0)
    }

    func testByteBudgetExplicitLargeRequestNotKilled() {
        var budget = ModuleByteBudget()
        let mib = 1024 * 1024
        // 显式 maxBytes 128MiB 单请求按自身上限放行
        XCTAssertTrue(budget.tryReserve(100 * mib,
                                        requestLimit: 128 * mib))
        XCTAssertTrue(budget.tryReserve(28 * mib,
                                        requestLimit: 128 * mib))
        XCTAssertFalse(budget.tryReserve(1,
                                         requestLimit: 128 * mib))
        // 并发默认请求在累计已超 64MiB 时被取消，不叠加
        XCTAssertFalse(budget.tryReserve(1, requestLimit: 32 * mib))
    }

    func testByteBudgetStoreReserveRelease() {
        let store = ModuleByteBudgetStore()
        let mib = 1024 * 1024
        XCTAssertTrue(store.tryReserve(moduleId: "m", bytes: 64 * mib,
                                       requestLimit: 32 * mib))
        XCTAssertFalse(store.tryReserve(moduleId: "m", bytes: 1,
                                        requestLimit: 32 * mib))
        // 另一模块额度独立
        XCTAssertTrue(store.tryReserve(moduleId: "n", bytes: 64 * mib,
                                       requestLimit: 32 * mib))
        XCTAssertEqual(store.inFlightBytes(moduleId: "m"), 64 * mib)
        store.release(moduleId: "m", bytes: 64 * mib)
        XCTAssertEqual(store.inFlightBytes(moduleId: "m"), 0)
        XCTAssertTrue(store.tryReserve(moduleId: "m", bytes: 1,
                                       requestLimit: 32 * mib))
    }

    // MARK: 限长累加器（导入下载流式）

    func testCappedAccumulatorRejectsOverLimitChunk() {
        var acc = CappedDataAccumulator(limit: 10)
        XCTAssertTrue(acc.append(Data(repeating: 1, count: 6)))
        XCTAssertTrue(acc.append(Data(repeating: 2, count: 4)))
        XCTAssertEqual(acc.data.count, 10)
        // 超限块整块拒绝，已收数据不被污染
        XCTAssertFalse(acc.append(Data([3])))
        XCTAssertEqual(acc.data.count, 10)
        var acc2 = CappedDataAccumulator(limit: 10)
        XCTAssertFalse(acc2.append(Data(repeating: 1, count: 11)))
        XCTAssertEqual(acc2.data.count, 0)
    }
}
