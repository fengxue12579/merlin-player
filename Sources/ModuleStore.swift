import Foundation
import Combine

struct ModuleImportResult {
    var title: String
    var isSubscription = false
    var installed = 0
    var updated = 0
    var removed = 0
    var skipped: [String] = []
    var failures: [String] = []
    var notes: [String] = []
    var summary: String {
        var parts = ["\(title)：新增 \(installed) 个"]
        if updated > 0 { parts.append("更新 \(updated) 个") }
        if removed > 0 { parts.append("移除 \(removed) 个") }
        if !skipped.isEmpty { parts.append("跳过旧版/同版 \(skipped.count) 个") }
        var text = parts.joined(separator: "，")
        if !skipped.isEmpty {
            text += "\n跳过 \(skipped.count) 个（现行版保留，不降版）：\n" + skipped.joined(separator: "\n")
        }
        if !failures.isEmpty {
            text += "\n失败 \(failures.count) 个（旧版保留）：\n" + failures.joined(separator: "\n")
        }
        if !notes.isEmpty {
            text += "\n" + notes.joined(separator: "\n")
        }
        return text
    }
}

/// Rex 式模块更新：检查新版只报不装，一键更新才落盘。
struct ModuleUpdateInfo: Identifiable, Equatable {
    var id: String { moduleId }
    var moduleId: String
    var name: String
    var currentVersion: String?   // nil = 订阅新增、尚未安装
    var remoteVersion: String
    var sourceLabel: String       // 订阅名 / 直链
    var sourceURL: String = ""    // 来源直链，检查失败时保留旧新版提示认它
    var isHotfix = false          // 同版代码哈希不同
    var line: String {
        if let cur = currentVersion {
            return isHotfix ? "\(name)：v\(cur) 同版热修（\(sourceLabel)）"
                            : "\(name)：v\(cur) → v\(remoteVersion)（\(sourceLabel)）"
        }
        return "\(name)：新增 v\(remoteVersion)（\(sourceLabel)）"
    }
}

struct ModuleUpdateCheckResult {
    var updates: [ModuleUpdateInfo] = []
    var checkedSources = 0        // 尝试检查的来源数
    var succeededSources = 0      // 真正拉到并解析成功的来源数
    var failedSourceURLs: [String] = []
    var noSource: [String] = []   // 文件/粘贴导入、无直链可查
    var failures: [String] = []
    var summary: String {
        var lines: [String] = []
        if !updates.isEmpty {
            lines.append("发现 \(updates.count) 个模块有新版：")
            lines.append(contentsOf: updates.map { "· " + $0.line })
            lines.append("点「一键更新全部」即可更新。")
            if !failures.isEmpty {
                lines.append("另有来源检查失败，不能确认全部最新。")
            }
        } else if succeededSources == 0 {
            // 全失败/无可查来源绝不谎报最新
            lines.append(failures.isEmpty
                ? "没有可检查的来源，不能确认是否最新。"
                : "检查失败，未能确认是否最新（旧版保留）。")
        } else if !failures.isEmpty || !noSource.isEmpty {
            lines.append("已检查的 \(succeededSources) 个来源没有新版，但有来源未查成，不能确认全部最新。")
        } else {
            lines.append("已是最新：检查了 \(succeededSources) 个来源，没有新版。")
        }
        if !noSource.isEmpty {
            lines.append("无直链无法检查 \(noSource.count) 个（文件/粘贴导入）："
                + noSource.joined(separator: "、"))
        }
        if !failures.isEmpty {
            lines.append("检查失败 \(failures.count) 个（旧版保留）：\n" + failures.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Rex 1.3 靠齐片1：模块异常自动暂停 + 流式内存累计保护
// 纯逻辑落本文件：测试 target 只编 ModuleStore.swift 不编
// JSModuleHost.swift（project.yml 口径），暂停策略/累计预算/
// 限长累加器在此才有单测覆盖；JSModuleHost 只做接线
// （入口门禁、异常上报、http 流式预留），不另写一份判定。

/// 行为异常分型：入口超时 / 响应或请求超限 / 入口抛错。
/// 业务性抛错（如站方 404 后模块 throw）与真异常在宿主层
/// 无法可靠区分，同记 exception；靠「短时多次 + 成功清零」
/// 避免偶发失败误停，暂停后角标明示、一键恢复（Rex 口径）。
enum ModuleAnomalyKind: String, Codable, Equatable {
    case timeout
    case overLimit
    case exception
    var label: String {
        switch self {
        case .timeout: return "超时"
        case .overLimit: return "超限"
        case .exception: return "异常"
        }
    }
}

struct ModuleAnomalyEvent: Codable, Equatable {
    var kind: ModuleAnomalyKind
    var entry: String
    var at: Date
}

/// 单模块暂停状态：events 为窗口内异常流水（暂停原因据此
/// 生成），pausedAt 非空即已暂停、只认用户一键恢复或模块
/// 更新/删除清掉，不随时间自动解停（用户须看见并确认）。
struct ModulePauseState: Codable, Equatable {
    var events: [ModuleAnomalyEvent] = []
    var pausedAt: Date?
    var pauseReason: String?
    var isPaused: Bool { pausedAt != nil }
}

enum ModulePausePolicy {
    /// 短时窗口与触发阈值：10 分钟内累计 3 次异常即暂停。
    /// 单入口超时另有 JSRunLimiter 120 秒毒化先行拦截，
    /// 这里管跨入口/跨类型的整模块暂停。
    static let windowSeconds: TimeInterval = 600
    static let threshold = 3

    /// 非暂停态只留窗口内事件（恰在窗口边缘的旧事件过期）；
    /// 已暂停态原样保留，原因流水不随时间消失。
    static func pruned(_ state: ModulePauseState,
                       now: Date) -> ModulePauseState {
        if state.isPaused { return state }
        var next = state
        next.events = state.events.filter {
            now.timeIntervalSince($0.at) < windowSeconds
        }
        return next
    }

    /// 记一次异常：已暂停时不追加（在途并行调用的迟到失败
    /// 不改写首次暂停原因）；达阈值当场置暂停并生成原因。
    static func recording(_ state: ModulePauseState,
                          kind: ModuleAnomalyKind, entry: String,
                          now: Date) -> ModulePauseState {
        if state.isPaused { return state }
        var next = pruned(state, now: now)
        next.events.append(ModuleAnomalyEvent(kind: kind,
                                              entry: entry, at: now))
        if next.events.count >= threshold {
            next.pausedAt = now
            next.pauseReason = reasonText(events: next.events)
        }
        return next
    }

    /// 入口成功清零未暂停计数：间歇性站方故障不累积误停。
    /// 已暂停态成功（暂停前在途调用迟到成功）不自动解停，
    /// 只认一键恢复，避免角标刚出现就被迟到成功抹掉。
    static func recordingSuccess(_ state: ModulePauseState)
        -> ModulePauseState {
        if state.isPaused { return state }
        var next = state
        next.events = []
        return next
    }

    /// 暂停原因人话：按分型计数，如「10 分钟内超时 2 次、异常 1 次」。
    static func reasonText(events: [ModuleAnomalyEvent]) -> String {
        let order: [ModuleAnomalyKind] = [.timeout, .overLimit, .exception]
        let parts = order.compactMap { kind -> String? in
            let count = events.filter { $0.kind == kind }.count
            return count > 0 ? "\(kind.label) \(count) 次" : nil
        }
        let minutes = Int(windowSeconds / 60)
        return "\(minutes) 分钟内" + parts.joined(separator: "、")
    }

    /// 暂停时入口快速失败文案：明示原因与恢复路径，
    /// 不冒充无源/超时让用户猜（Rex 角标+一键恢复口径）。
    static func pausedMessage(_ state: ModulePauseState) -> String? {
        guard state.isPaused else { return nil }
        let reason = state.pauseReason ?? "行为异常"
        return "模块已自动暂停（\(reason)），未执行本次调用；"
            + "在媒体库长按该模块点「恢复模块」后重试"
    }

    /// 入口失败分类：回 nil 表示不记异常——超限已在 http
    /// 源头按 overLimit 记过（此处再记会一次失败计两次），
    /// 宿主侧错误（配置序列化/引擎初始化/取消/暂停与毒化
    /// 快速失败）不是模块行为异常。超时走 timedOut 标记
    /// 单独记，不经此分类。其余入口抛错记 exception。
    static func classifyFailure(message: String) -> ModuleAnomalyKind? {
        let hostPrefixes = [
            "moduleConfig", "params 序列化失败", "JS 引擎初始化失败",
            "执行已取消", "模块已自动暂停", "模块上次执行超时",
            "loadDetail 缺 link",
        ]
        if hostPrefixes.contains(where: { message.hasPrefix($0) }) {
            return nil
        }
        if message.contains("MiB 上限")
            || message.contains("累计响应超限")
            || message.contains("返回结果超过") {
            return nil
        }
        return .exception
    }
}

extension Notification.Name {
    /// 暂停状态变更（暂停/恢复/清除）：ModuleStore 监听后
    /// 刷新 @Published pausedModules，媒体库角标随之更新。
    static var modulePauseDidChange: Notification.Name {
        Notification.Name("MerlinModulePauseDidChange")
    }
}

/// 暂停状态持久化（UserDefaults JSON，重启后仍暂停+角标）：
/// 线程安全单例，JS 入口在任意队列上报/查询，UI 在主线程
/// 读 ModuleStore.pausedModules 快照。defaults/key 可注入
/// 供单测隔离，不污染真实数据。
final class ModulePauseStore {
    static let shared = ModulePauseStore()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String
    private var states: [String: ModulePauseState]

    init(defaults: UserDefaults = .standard,
         key: String = "modulePause.v1") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [String: ModulePauseState].self, from: data) {
            states = decoded
        } else {
            // 无记录或旧数据损坏：空表起步不崩；损坏原值在
            // 下次写入时覆盖（暂停状态可由异常重新触发，
            // 不值得为它进恢复模式挡住模块库）
            states = [:]
        }
    }

    private func persistLocked() {
        if states.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(states) {
            defaults.set(data, forKey: key)
        }
    }

    private func notifyChanged() {
        NotificationCenter.default.post(
            name: .modulePauseDidChange, object: nil)
    }

    /// 当前状态（非暂停态窗口外事件已修剪视图）；无记录回 nil。
    func state(moduleId: String,
               now: Date = Date()) -> ModulePauseState? {
        lock.lock(); defer { lock.unlock() }
        guard let raw = states[moduleId] else { return nil }
        return ModulePausePolicy.pruned(raw, now: now)
    }

    func pausedState(moduleId: String) -> ModulePauseState? {
        lock.lock(); defer { lock.unlock() }
        guard let raw = states[moduleId], raw.isPaused else { return nil }
        return raw
    }

    /// 全部已暂停模块（媒体库角标/横幅数据源）。
    func pausedStates() -> [String: ModulePauseState] {
        lock.lock(); defer { lock.unlock() }
        return states.filter { $0.value.isPaused }
    }

    /// 上报一次异常并持久化；probe/空 id 不记（导入探针
    /// 失败不连坐正式模块）。回更新后状态供接线层判暂停。
    @discardableResult
    func recordAnomaly(moduleId: String, kind: ModuleAnomalyKind,
                       entry: String,
                       now: Date = Date()) -> ModulePauseState {
        guard !moduleId.isEmpty, moduleId != "probe" else {
            return ModulePauseState()
        }
        lock.lock()
        let before = states[moduleId] ?? ModulePauseState()
        let after = ModulePausePolicy.recording(
            before, kind: kind, entry: entry, now: now)
        if after != before {
            states[moduleId] = after
            persistLocked()
        }
        lock.unlock()
        if after != before { notifyChanged() }
        return after
    }

    /// 入口成功清零计数（已暂停不解停，见策略注释）。
    func recordSuccess(moduleId: String) {
        guard !moduleId.isEmpty, moduleId != "probe" else { return }
        lock.lock()
        var changed = false
        if let before = states[moduleId] {
            let after = ModulePausePolicy.recordingSuccess(before)
            if after != before {
                if after.events.isEmpty && !after.isPaused {
                    states[moduleId] = nil
                } else {
                    states[moduleId] = after
                }
                persistLocked()
                changed = true
            }
        }
        lock.unlock()
        if changed { notifyChanged() }
    }

    /// 一键恢复：清暂停与计数，入口调用立即放行。
    func resume(moduleId: String) { clear(moduleId: moduleId) }

    /// 清除全部状态（恢复/删模块/模块更新换新代码共用）。
    func clear(moduleId: String) {
        lock.lock()
        let existed = states.removeValue(forKey: moduleId) != nil
        if existed { persistLocked() }
        lock.unlock()
        if existed { notifyChanged() }
    }
}

/// 单模块并发响应累计预算（流式内存保护补缺口）：单请求
/// 已有 32MiB 默认限长，但同模块并行多请求各自缓冲可
/// 累计撑爆内存；此处按模块合计在途字节封顶 64MiB，
/// 超限取消该请求。显式 maxBytes 大于 64MiB 的单请求
/// （模块明示需要）按其自身上限放行，合计仍以该上限
/// 为界，不因累计预算误杀合法大文件下载。
struct ModuleByteBudget: Equatable {
    static let aggregateLimit = 64 * 1024 * 1024
    private(set) var inFlightBytes = 0

    mutating func tryReserve(_ bytes: Int, requestLimit: Int) -> Bool {
        if bytes <= 0 { return true }
        let cap = max(Self.aggregateLimit, requestLimit)
        if inFlightBytes + bytes > cap { return false }
        inFlightBytes += bytes
        return true
    }

    mutating func release(_ bytes: Int) {
        inFlightBytes = max(0, inFlightBytes - bytes)
    }
}

/// 累计预算线程安全登记表：http 流式 delegate 在各自队列
/// 预留/释放，请求完成/取消/重定向时归还，不泄漏额度。
final class ModuleByteBudgetStore {
    static let shared = ModuleByteBudgetStore()
    private let lock = NSLock()
    private var budgets: [String: ModuleByteBudget] = [:]

    func tryReserve(moduleId: String, bytes: Int,
                    requestLimit: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var budget = budgets[moduleId] ?? ModuleByteBudget()
        let ok = budget.tryReserve(bytes, requestLimit: requestLimit)
        if ok { budgets[moduleId] = budget }
        return ok
    }

    func release(moduleId: String, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var budget = budgets[moduleId] else { return }
        budget.release(bytes)
        budgets[moduleId] = budget.inFlightBytes > 0 ? budget : nil
    }

    func inFlightBytes(moduleId: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return budgets[moduleId]?.inFlightBytes ?? 0
    }
}

/// 限长累加器：流式下载逐块追加，累计超限即拒（已收
/// 数据不被超限块污染），供模块导入下载替代整包入内存
/// 后再查大小（服务端发超大响应时内存先被撑爆）。
struct CappedDataAccumulator: Equatable {
    let limit: Int
    private(set) var data = Data()

    mutating func append(_ chunk: Data) -> Bool {
        if data.count + chunk.count > limit { return false }
        data.append(chunk)
        return true
    }
}

@MainActor
final class ModuleStore: ObservableObject {
    @Published var modules: [JSModule] = []
    @Published var importProgress: String?
    /// P0-6 可见状态：保存失败 / 已用备份恢复 / 双槽损坏暂停保存时非空，
    /// 界面应展示（导入结果也会带上）；保存成功后清除。禁止静默吞错。
    @Published var dataError: String?
    /// 双槽都不可读时为 true：暂停一切自动保存防覆盖原文件，
    /// 直到用户确认 discardCorruptDataAndResume() 隔离损坏文件。
    @Published private(set) var dataRecoveryBlocked = false
    /// Rex 式更新状态：检查出的新版（角标/横幅认它）、检查中、上次检查时刻
    @Published private(set) var availableUpdates: [ModuleUpdateInfo] = []
    @Published private(set) var checkingUpdates = false
    @Published private(set) var lastUpdateCheck: Date?
    /// 异常自动暂停快照（Rex 1.3 靠齐片1）：媒体库角标/
    /// 横幅认它；ModulePauseStore 变更通知驱动刷新，
    /// 入口真拦截在 JSModuleHost 查同一 store，不认快照。
    @Published private(set) var pausedModules: [String: ModulePauseState] = [:]
    private var pauseObserver: NSObjectProtocol?
    private var importing = false
    private let key = "modules.v1"
    private let guarded = GuardedFileStore<[JSModule]>(name: "模块库", fileName: "modules.json")

    init() {
        load()
        pausedModules = ModulePauseStore.shared.pausedStates()
        pauseObserver = NotificationCenter.default.addObserver(
            forName: .modulePauseDidChange, object: nil,
            queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPausedModules()
            }
        }
    }

    func refreshPausedModules() {
        pausedModules = ModulePauseStore.shared.pausedStates()
    }

    /// 一键恢复被自动暂停的模块：清暂停与异常计数，
    /// 入口调用立即放行（JSModuleHost 查同一 store）。
    func resumeModule(moduleId: String) {
        ModulePauseStore.shared.resume(moduleId: moduleId)
        refreshPausedModules()
    }

    /// 一键恢复全部已暂停模块（媒体库横幅）。
    func resumeAllPausedModules() {
        for moduleId in Array(pausedModules.keys) {
            ModulePauseStore.shared.resume(moduleId: moduleId)
        }
        refreshPausedModules()
    }

    func load() {
        switch guarded.load() {
        case .loaded(let list):
            modules = list
            dataRecoveryBlocked = false
            dataError = nil
            // 已装 icon 为空当场派生回填落盘（G114）：清单与
            // 多数模块代码都不带 icon，只等刷新订阅永远补不上
            backfillDerivedIcons(persist: true)
        case .recoveredFromBackup(let list, let primaryError):
            // 恢复上一版到内存；损坏主文件保留未覆盖，下次保存时隔离留档
            modules = list
            // 只回填内存不落盘：不抢在用户确认前触发损坏文件隔离
            backfillDerivedIcons(persist: false)
            dataRecoveryBlocked = false
            dataError = "modules.json 无法读取（\(primaryError)），已恢复上一版备份（\(list.count) 个模块）；损坏文件已保留，下次保存时隔离留档。"
        case .empty:
            dataRecoveryBlocked = false
            // 旧版 UserDefaults 迁移（仅双槽都不存在时；文件损坏绝不走此路覆盖）
            guard let data = UserDefaults.standard.data(forKey: key) else { return }
            do {
                modules = try JSONDecoder().decode([JSModule].self, from: data)
                backfillDerivedIcons(persist: false)
                if save() {
                    // 已落双槽文件，删旧 UD 副本防日后文件被删时古董数据复活
                    UserDefaults.standard.removeObject(forKey: key)
                }
            } catch {
                // 旧数据损坏：原样保留在 UserDefaults 不删不覆盖，状态可见；
                // 新数据写文件不销毁它，故不暂停保存
                dataError = "旧版模块数据（UserDefaults）无法读取（\(error.localizedDescription)），已保留未删除；新导入的模块将存入 modules.json。"
                DataGuard.logger.error("模块库旧 UserDefaults 数据解码失败，保留未动：\(error.localizedDescription, privacy: .public)")
            }
        case .corrupt(let primaryError, let backupError):
            modules = []
            dataRecoveryBlocked = true
            dataError = "modules.json 与备份均无法读取（主文件：\(primaryError)；备份：\(backupError ?? "无")）。原文件已保留并暂停自动保存以防覆盖，确认放弃后可隔离损坏文件恢复保存。"
        }
    }

    /// 已装模块 icon 回填（G114）：空 icon 按候选链首档派生
    /// （代码字面量 icon 优先、site favicon 兜底），空串清成
    /// nil 不堵后续回填；emoji/短文本 icon 原样保留。persist
    /// 只在正常载入时落盘，恢复/迁移路只改内存。
    private func backfillDerivedIcons(persist: Bool) {
        var changed = false
        for i in modules.indices
        where modules[i].libraryIconText == nil
            && JSModule.normalizedIcon(modules[i].icon) == nil {
            if let derived = modules[i].libraryIconURLs.first {
                modules[i].icon = derived
                changed = true
            } else if modules[i].icon != nil {
                modules[i].icon = nil
                changed = true
            }
        }
        if changed && persist { save() }
    }

    /// 保存失败可见：返回 false 并置 dataError + 日志，磁盘保留上一版。
    @discardableResult
    private func save(allowEmptyOverwrite: Bool = false) -> Bool {
        if dataRecoveryBlocked {
            dataError = "模块数据文件损坏待恢复，已暂停保存以防覆盖原文件（内存中 \(modules.count) 个模块未落盘）。"
            DataGuard.logger.error("模块库处于恢复模式，拒绝保存以防覆盖损坏原文件")
            return false
        }
        do {
            try guarded.save(modules, allowEmptyOverwrite: allowEmptyOverwrite)
            dataError = nil
            return true
        } catch {
            dataError = "模块保存失败：\(error.localizedDescription)（内存中 \(modules.count) 个模块，磁盘仍为上一版）。"
            DataGuard.logger.error("模块库保存失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 用户确认放弃损坏数据后调用：隔离双槽损坏文件（保留原字节）并恢复保存。
    @discardableResult
    func discardCorruptDataAndResume() -> Bool {
        do {
            try guarded.quarantineCorruptFiles()
        } catch {
            dataError = "隔离损坏模块文件失败：\(error.localizedDescription)"
            DataGuard.logger.error("模块库隔离损坏文件失败：\(error.localizedDescription, privacy: .public)")
            return false
        }
        dataRecoveryBlocked = false
        return save(allowEmptyOverwrite: true)
    }
    enum UpsertOutcome {
        case installed
        case updated
        /// 同版但代码哈希不同（热修）：已强制替换（P0-10）
        case replacedSameVersion
        case skipped(existingVersion: String)
        /// 已归属其他订阅，拒绝被接管（P0-10 冒认防护）
        case blocked(reason: String)
    }

    static func codeHash(_ code: String) -> String { HamoFile.sha256(code) }

    /// 版本比较：容忍 v 前缀、x.y.z、缺段补 0、非数字段按数字前缀+字符串兜底。
    /// 返回 -1（a<b）/ 0（相等）/ 1（a>b）。
    static func compareVersions(_ a: String, _ b: String) -> Int {
        func segments(_ v: String) -> [String] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("v") { s.removeFirst() }
            if s.isEmpty { return ["0"] }
            return s.split(separator: ".").map(String.init)
        }
        // 预发布后缀（-beta 等）单独比：主版本相等时无后缀 > 有后缀
        func splitPre(_ v: String) -> (String, String?) {
            let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let dash = s.firstIndex(of: "-") else { return (s, nil) }
            return (String(s[..<dash]), String(s[s.index(after: dash)...]).lowercased())
        }
        let (mainA, preA) = splitPre(a)
        let (mainB, preB) = splitPre(b)
        func leadingNumber(_ s: String) -> (Int?, String) {
            let digits = s.prefix(while: { $0.isNumber })
            return (Int(digits), String(s.dropFirst(digits.count)))
        }
        let sa = segments(mainA), sb = segments(mainB)
        for i in 0..<max(sa.count, sb.count) {
            let x = i < sa.count ? sa[i] : "0"
            let y = i < sb.count ? sb[i] : "0"
            if x == y { continue }
            let (nx, rx) = leadingNumber(x)
            let (ny, ry) = leadingNumber(y)
            if let nx, let ny {
                if nx != ny { return nx < ny ? -1 : 1 }
                if rx != ry { return rx < ry ? -1 : 1 }
            } else {
                return x < y ? -1 : 1
            }
        }
        switch (preA, preB) {
        case (nil, nil): return 0
        case (nil, _): return 1
        case (_, nil): return -1
        case let (x?, y?): return x == y ? 0 : (x < y ? -1 : 1)
        }
    }

    /// 版本择优落盘：传入版严格更高才更新；同版代码哈希不同视为热修强制替换（P0-10），
    /// 同版同码只补订阅归属；旧版不覆盖。effectiveVersion 为实际比较口径（订阅取清单/脚本两者较低者）。
    @discardableResult
    func upsertVersioned(_ m: JSModule, effectiveVersion: String? = nil) -> UpsertOutcome {
        var m = m
        // 落盘前派生 icon 首档（G114）：meta/清单都无 icon 时认
        // 代码字面量与 site favicon，相对路径 icon 解析成绝对；
        // emoji/短文本 icon 不覆盖。skipped 两路回填认此 m.icon，
        // 已装空 icon 刷新订阅即补上、不必删重装
        if m.libraryIconText == nil, let first = m.libraryIconURLs.first {
            m.icon = first
        }
        let incoming = effectiveVersion ?? m.version
        if let i = modules.firstIndex(where: { $0.id == m.id }) {
            let existing = modules[i]
            // 冒认防护：已归属其他订阅的模块不被另一订阅认领/替换（P0-10）
            if let existSub = existing.subscriptionId, let inSub = m.subscriptionId,
               existSub != inSub {
                return .blocked(reason: "已归属订阅「\(existing.subscriptionName ?? existSub)」，拒绝被其他订阅接管")
            }
            let cmp = Self.compareVersions(existing.version, incoming)
            if cmp > 0 {
                // 现行更高被 skipped 也回填来源/订阅归属（监工F1残留：
                // 先文件导入后被.rex收编，sourceURL不回填则更新检查
                // 按url匹配不到、恒报新增角标不清）
                if let src = m.sourceURL { modules[i].sourceURL = src }
                if modules[i].icon == nil { modules[i].icon = m.icon }
                if let subId = m.subscriptionId {
                    modules[i].subscriptionId = subId
                    modules[i].subscriptionName = m.subscriptionName
                    if let url = m.subscriptionURL { modules[i].subscriptionURL = url }
                }
                save()
                return .skipped(existingVersion: existing.version)
            }
            if cmp == 0 && Self.codeHash(existing.code) == Self.codeHash(m.code) {
                // 同版同码订阅重导只补订阅归属（长按更新入口/同步删除），不换代码；
                // 契约字段同码迁移（旧导入无 paramsJSON 时重导补齐，
                // 导入成功后 commit 落契约/空契约清旧，监工 F4）
                var changed = false
                if modules[i].icon != m.icon, m.icon != nil {
                    modules[i].icon = m.icon
                    changed = true
                }
                if modules[i].requiredVersion != m.requiredVersion
                    || modules[i].contentType != m.contentType
                    || modules[i].paramsJSON != m.paramsJSON
                    || modules[i].actionsJSON != m.actionsJSON
                    || modules[i].i18nJSON != m.i18nJSON
                    || modules[i].baseUrl != m.baseUrl
                    || modules[i].capabilities != m.capabilities {
                    modules[i].requiredVersion = m.requiredVersion
                    modules[i].contentType = m.contentType
                    modules[i].paramsJSON = m.paramsJSON
                    modules[i].actionsJSON = m.actionsJSON
                    modules[i].i18nJSON = m.i18nJSON
                    modules[i].baseUrl = m.baseUrl
                    modules[i].capabilities = m.capabilities
                    changed = true
                }
                // 同版同码回填 sourceURL（监工F1残留，口径同上）
                if let src = m.sourceURL, modules[i].sourceURL != src {
                    modules[i].sourceURL = src
                    changed = true
                }
                if let subId = m.subscriptionId {
                    modules[i].subscriptionId = subId
                    modules[i].subscriptionName = m.subscriptionName
                    // 文件/粘贴重导无直链（subscriptionURL=nil）不冲掉已存订阅直链，
                    // 否则长按「更新订阅」入口丢失（FEAT-04 边界）
                    if let url = m.subscriptionURL { modules[i].subscriptionURL = url }
                    changed = true
                }
                if changed { save() }
                commitContract(modules[i])
                return .skipped(existingVersion: existing.version)
            }
            // cmp < 0 正常更新；cmp == 0 哈希不同 = 同版热修，强制替换（P0-10）
            var next = m
            if next.subscriptionId == nil {
                // 手动导入不冲掉订阅归属/直链，否则长按「更新订阅」入口丢失
                next.subscriptionId = existing.subscriptionId
                next.subscriptionName = existing.subscriptionName
                next.subscriptionURL = existing.subscriptionURL
            } else if next.subscriptionURL == nil,
                      existing.subscriptionId == next.subscriptionId {
                next.subscriptionURL = existing.subscriptionURL
            }
            modules[i] = next
            save()
            commitContract(next)
            // 换了新代码给重新机会：旧版异常暂停不连坐新版
            ModulePauseStore.shared.clear(moduleId: next.id)
            JSModuleHost.clearResultCache(moduleId: next.id)
            return cmp == 0 ? .replacedSameVersion : .updated
        }
        modules.append(m)
        save()
        commitContract(m)
        ModulePauseStore.shared.clear(moduleId: m.id)
        return .installed
    }
    /// 导入成功后提交 Rex 契约（meta 探针不 persist，监工 F4）：
    /// 有契约落兜底、空契约清旧 rexContract；提交失败可见化。
    private func commitContract(_ m: JSModule) {
        if let err = RexContract.commit(for: m) {
            dataError = "模块 \(m.name) 契约提交失败：\(err)"
        }
        // 导入调 Validator 落诊断台（片⑤集成）：contractDiagnostics
        // 内走 ModuleValidator.validate（落盘声明拼回 metadata），
        // 结果逐条落 moduleDiag.contract.<id>，诊断台直读；
        // 无诊断清旧键不留过期报错。旧 Hamo 无 Rex 声明回空不误报
        let diags = m.contractDiagnostics
        let key = "moduleDiag.contract.\(m.id)"
        if diags.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(
                diags.map { "\($0.field)：\($0.issue)" }, forKey: key)
        }
    }
    func remove(_ m: JSModule) {
        modules.removeAll { $0.id == m.id }
        // 显式删除允许删到空落盘（否则空覆盖守卫会拒绝，删掉的模块下次复活）
        save(allowEmptyOverwrite: true)
        purgeModuleData(m)
        // 该订阅模块删光后解绑来源，允许日后换源重新导入（P0-10）
        if let subId = m.subscriptionId,
           !modules.contains(where: { $0.subscriptionId == subId }) {
            setSubscriptionSource(subId, nil)
        }
    }

    /// P0-11：删模块同步清数据，同 id 重装不继承旧 token/config/文件/历史。
    /// 桌面文件夹/顺序由 LibraryGrid reconcile 按现存条目自动修剪，不在此处理。
    /// 已知边界：kv 键为 kv.<id>.cache./storage. 前缀式，id 恰以 .cache/.storage
    /// 结尾的模块与短 id 模块可能前缀相撞（KVStore.clearPrefix 同口径既有问题）。
    private func purgeModuleData(_ m: JSModule) {
        let defaults = UserDefaults.standard
        // KV 全清走运行时单源（监工二轮片②-5）：storageClear
        // 清 Keychain 新旧两格式+storageIndex、cacheClear 清
        // escaped/legacy 前缀、cookie jar 同清；旧版只扫 UD
        // 未转义前缀，Keychain token/escaped 键/jar 全残留，
        // 同 id 重装继承旧登录态
        JSModuleHost.purgeModuleData(moduleId: m.id)
        for k in defaults.dictionaryRepresentation().keys
            where k.hasPrefix("kv.\(m.id).cache.")
                || k.hasPrefix("kv.\(m.id).storage.")
                || k.hasPrefix("kv.\(m.id).storageIndex") {
            defaults.removeObject(forKey: k)
        }
        defaults.removeObject(forKey: "moduleConfig.\(m.id)")
        // configId 稳定 id 同清，重装不继承旧 config 身份
        defaults.removeObject(forKey: "rexConfigId.\(m.id)")
        // Rex 契约兜底/结果缓存/诊断同清，同 id 重装不继承旧契约
        RexContract.clear(moduleId: m.id)
        JSModuleHost.clearResultCache(moduleId: m.id)
        for k in ["moduleDiag.lastError.\(m.id)",
                  "moduleDiag.requestLog.\(m.id)",
                  "moduleDiag.consoleLog.\(m.id)",
                  "moduleDiag.contract.\(m.id)"] {
            defaults.removeObject(forKey: k)
        }
        HamoFile.purge(moduleId: m.id, version: m.version)
        HistoryStore.shared.removeModule(m.id)
        // 删模块同步清新版提示，角标/横幅不留已删模块（片⑤）
        availableUpdates.removeAll { $0.moduleId == m.id }
        // 删模块同步清暂停状态，同 id 重装不继承旧暂停
        ModulePauseStore.shared.clear(moduleId: m.id)
    }

    // MARK: - 订阅来源绑定（P0-10：订阅 id 绑首次来源，异源同 id 清单拒绝）

    private let subscriptionSourcesKey = "subscriptionSources.v1"
    private func subscriptionSources() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: subscriptionSourcesKey) as? [String: String] ?? [:]
    }
    private func setSubscriptionSource(_ subId: String, _ source: String?) {
        var all = subscriptionSources()
        all[subId] = source
        UserDefaults.standard.set(all, forKey: subscriptionSourcesKey)
    }
    /// 来源归一化：scheme/host 小写、去尾斜杠，避免同源写法差异误判冒认
    private static func normalizeSource(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: trimmed), comps.host != nil else {
            return trimmed.lowercased()
        }
        comps.scheme = comps.scheme?.lowercased()
        comps.host = comps.host?.lowercased()
        if comps.path.hasSuffix("/") { comps.path = String(comps.path.dropLast()) }
        return comps.string ?? trimmed.lowercased()
    }

    private func probeModule(code: String, sourceURL: String?,
                             subscriptionId: String? = nil,
                             subscriptionName: String? = nil,
                             subscriptionURL: String? = nil) async throws -> JSModule {
        let probe = JSModule(id: "probe", name: "probe", version: "0", icon: nil, code: code, sourceURL: sourceURL)
        let meta = try await JSModuleHost(module: probe).meta()
        return JSModule(id: meta.id, name: meta.name, version: meta.version,
                        icon: JSModule.normalizedIcon(meta.icon), code: code, sourceURL: sourceURL, configSchemaJSON: meta.configSchemaJSON,
                        capabilities: meta.capabilities, envPaths: meta.envPaths, readme: meta.readme,
                        subscriptionId: subscriptionId, subscriptionName: subscriptionName,
                        subscriptionURL: subscriptionURL,
                        requiredVersion: meta.requiredVersion, contentType: meta.contentType,
                        paramsJSON: meta.paramsJSON, actionsJSON: meta.actionsJSON,
                        i18nJSON: meta.i18nJSON, baseUrl: meta.baseUrl)
    }

    /// 手动单导入与订阅同口径版本择优：旧版/同版不覆盖现行版，明细报跳过。
    func importCode(_ code: String, sourceURL: String?) async throws -> ModuleImportResult {
        let m = try await probeModule(code: code, sourceURL: sourceURL)
        var result = ModuleImportResult(title: m.name)
        switch upsertVersioned(m) {
        case .installed: result.installed = 1
        case .updated: result.updated = 1
        case .replacedSameVersion:
            result.updated = 1
            result.notes.append("同版热修：\(m.name)（\(m.id)）v\(m.version) 代码哈希不同，已强制替换现行代码")
        case .skipped(let existing):
            result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing)，导入 v\(m.version)，未覆盖保留现行")
        case .blocked(let reason):
            result.failures.append("\(m.name)（\(m.id)）：\(reason)")
        }
        if let dataError {
            result.failures.append("落盘状态：\(dataError)")
        }
        return result
    }

    private func download(_ urlString: String, maxBytes: Int, fresh: Bool = false) async throws -> Data {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil, url.user == nil, url.password == nil else {
            throw JSError.message("链接无效（须为 http/https 直链）")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        // Rex 式刷新：更新检查/导入绕过缓存，否则清单被 CDN/本地缓存钉死查不到新版
        if fresh { req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData }
        // 流式限长（Rex 1.3 靠齐片1）：逐块累计、超限即停，
        // 不再整包入内存后才查大小（超大响应先撑爆内存）
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw JSError.message("下载失败 HTTP \(http.statusCode)")
        }
        var accumulator = CappedDataAccumulator(limit: maxBytes)
        var chunk: [UInt8] = []
        chunk.reserveCapacity(65536)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 65536 {
                guard accumulator.append(Data(chunk)) else {
                    throw JSError.message(
                        "文件过大（超过上限 \(maxBytes) 字节，已取消下载）")
                }
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            guard accumulator.append(Data(chunk)) else {
                throw JSError.message(
                    "文件过大（超过上限 \(maxBytes) 字节，已取消下载）")
            }
        }
        guard !accumulator.data.isEmpty else {
            throw JSError.message("下载内容为空")
        }
        return accumulator.data
    }

    /// 直链导入：按内容识别单模块JS与订阅清单（.rex/.hawk/数组/包裹形态）。
    func importURL(_ urlString: String) async throws -> ModuleImportResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try await download(trimmed, maxBytes: 1_500_000, fresh: true)
        return try await importAny(data: data, sourceURL: trimmed)
    }

    /// 粘贴导入：代码或订阅清单 JSON 均可。
    func importAnyCode(_ text: String) async throws -> ModuleImportResult {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw JSError.message("内容为空")
        }
        guard data.count <= 1_500_000 else {
            throw JSError.message("粘贴内容过大（\(data.count) 字节，上限 1,500,000）")
        }
        return try await importAny(data: data, sourceURL: nil)
    }

    /// 文件/直链/粘贴共用入口：清单JSON按订阅、JS按单模块、网页/纯JSON人话拒。
    func importAny(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("文件过大（\(data.count) 字节，上限 1,500,000）")
        }
        guard !importing else { throw JSError.message("正在导入中，请稍候") }
        importing = true
        defer { importing = false; importProgress = nil }
        if Self.looksLikeSubscription(data) {
            return try await importSubscription(data: data, sourceURL: sourceURL)
        }
        // 形态判定:网页/纯JSON不是单模块,人话报错不落JS解析SyntaxError
        if let formError = Self.nonModuleFormError(data) {
            throw JSError.message(formError)
        }
        guard let code = String(data: Self.strippingBOM(data), encoding: .utf8),
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JSError.message("内容不是 UTF-8 文本")
        }
        return try await importCode(code, sourceURL: sourceURL)
    }

    /// 直链形态判定只认内容不认扩展名:.js直链回清单JSON按订阅,
    /// .rex/.hawk直链回单模块JS按单模块,扩展名与内容不一致不误判。
    private static func strippingBOM(_ data: Data) -> Data {
        data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
    }

    private static func jsonObject(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: strippingBOM(data))
    }

    /// 条目直链字段别名:url/downloadUrl/link/href,各面板写法不一
    private static func entryURLValue(_ entry: [String: Any]) -> String? {
        for key in ["url", "downloadUrl", "link", "href"] {
            if let v = entry[key] as? String,
               !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return v
            }
        }
        return nil
    }

    /// data/result 包裹一层:内层带widgets/modules才解包,不乱剥
    private static func unwrappedManifestObject(_ obj: [String: Any]) -> [String: Any] {
        for key in ["data", "result"] {
            if let inner = obj[key] as? [String: Any],
               inner["widgets"] is [Any] || inner["modules"] is [Any] {
                return inner
            }
        }
        return obj
    }

    private static func looksLikeSubscription(_ data: Data) -> Bool {
        let raw = jsonObject(data)
        // 顶层数组清单:[{id,title,version,url},...]
        if let arr = raw as? [Any] {
            return arr.contains { ($0 as? [String: Any]).flatMap(entryURLValue) != nil }
        }
        guard let obj0 = raw as? [String: Any] else { return false }
        let obj = unwrappedManifestObject(obj0)
        if obj["schemaVersion"] != nil && obj["modules"] != nil { return true }
        // modules清单缺schemaVersion也认订阅,不落JS解析SyntaxError
        if obj["modules"] is [Any] { return true }
        // Rex .rex 合集：{title,description,icon,widgets:[{id,title,version,url}]}
        // 旧版不认此形态，落到单模块 JS 解析报 SyntaxError（真机实锤）
        return obj["widgets"] is [Any]
    }

    /// 非模块形态人话判定:HTML登录/拦截页、纯JSON非清单
    private static func nonModuleFormError(_ data: Data) -> String? {
        if jsonObject(data) != nil {
            return "内容是 JSON，但不是订阅清单（缺 widgets/modules 条目），未导入"
        }
        guard let text = String(data: strippingBOM(data), encoding: .utf8) else { return nil }
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if head.hasPrefix("<!doctype html") || head.hasPrefix("<html") {
            return "直链返回的是网页（可能是登录/拦截页），不是模块或订阅清单，未导入"
        }
        return nil
    }

    private static func manifestString(_ entry: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let v = entry[key] as? String,
               !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return v.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let v = entry[key] as? NSNumber { return v.stringValue }
        }
        return ""
    }

    /// 容错条目归一:缺id按序号、缺名认id、缺version留空(导入认脚本版),
    /// 无直链条目跳过、同id/同直链去重保首条,不整单判格式不对
    private static func tolerantEntries(_ raw: [Any], requireId: Bool, forceSource: Bool = false) -> [SubscriptionManifest.Entry] {
        var entries: [SubscriptionManifest.Entry] = []
        var seen = Set<String>()
        for (index, item) in raw.enumerated() {
            guard let entry = item as? [String: Any],
                  let url = entryURLValue(entry) else { continue }
            var eid = manifestString(entry, ["id"])
            if eid.isEmpty {
                if requireId { continue }
                eid = "rex-entry-\(index + 1)"
            }
            guard seen.insert(eid).inserted, seen.insert("url:" + url).inserted else { continue }
            let name = manifestString(entry, ["title", "name"])
            entries.append(SubscriptionManifest.Entry(
                id: eid, name: name.isEmpty ? eid : name,
                type: forceSource || manifestString(entry, ["type"]).isEmpty ? "source" : manifestString(entry, ["type"]),
                version: manifestString(entry, ["version"]), url: url,
                apiVersion: (entry["apiVersion"] as? NSNumber)?.intValue,
                category: manifestString(entry, ["category"]).isEmpty ? nil : manifestString(entry, ["category"]),
                icon: ["icon", "iconurl", "iconUrl", "iconURL"].lazy.map { manifestString(entry, [$0]) }.first { !$0.isEmpty }))
        }
        return entries
    }

    private struct SubscriptionManifest: Decodable {
        var schemaVersion: Int
        var id: String
        var name: String
        var modules: [Entry]
        struct Entry: Decodable {
            var id: String
            var name: String
            var type: String
            var version: String
            var url: String
            var apiVersion: Int?
            var category: String?
            var icon: String?
        }
    }

    /// Rex .rex 合集清单（widgets 形态），归一成 SubscriptionManifest 走同一导入链。
    private struct RexManifest: Decodable {
        var title: String
        var widgets: [Entry]
        struct Entry: Decodable {
            var id: String
            var title: String
            var version: String
            var url: String
            var icon: String?
            var iconurl: String?
            var iconUrl: String?
            var iconURL: String?
        }
    }

    private static func rexManifest(from data: Data, sourceURL: String?) -> SubscriptionManifest? {
        guard let rex = try? JSONDecoder().decode(RexManifest.self, from: data),
              !rex.widgets.isEmpty else {
            return tolerantRexManifest(from: data, sourceURL: sourceURL)
        }
        let name = rex.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // .rex 无订阅 id：直链用 host+path 稳定标识，粘贴/文件用标题
        let subId: String
        if let sourceURL, let u = URL(string: sourceURL), let host = u.host {
            subId = "rex:" + host + u.path
        } else {
            subId = "rex:" + (name.isEmpty ? "collection" : name)
        }
        return SubscriptionManifest(
            schemaVersion: 1, id: subId, name: name.isEmpty ? "Rex 合集" : name,
            modules: rex.widgets.map {
                SubscriptionManifest.Entry(id: $0.id, name: $0.title, type: "source",
                                           version: $0.version, url: $0.url,
                                           apiVersion: nil, category: nil,
                                           icon: [$0.icon, $0.iconurl, $0.iconUrl, $0.iconURL]
                                               .compactMap(JSModule.normalizedIcon).first)
            })
    }

    /// .rex容错形态:widgets缺title/version、用downloadUrl等别名、
    /// data/result包裹、顶层数组清单,归一走同一导入链(relaxIdMatch)
    private static func tolerantRexManifest(from data: Data, sourceURL: String?) -> SubscriptionManifest? {
        let raw = jsonObject(data)
        let title: String
        let rawWidgets: [Any]
        if let arr = raw as? [Any] {
            title = ""
            rawWidgets = arr
        } else if let obj0 = raw as? [String: Any] {
            let obj = unwrappedManifestObject(obj0)
            guard let widgets = obj["widgets"] as? [Any] else { return nil }
            title = manifestString(obj, ["title", "name"])
            rawWidgets = widgets
        } else {
            return nil
        }
        let entries = tolerantEntries(rawWidgets, requireId: false, forceSource: true)
        guard !entries.isEmpty else { return nil }
        let subId: String
        if let sourceURL, let u = URL(string: sourceURL), let host = u.host {
            subId = "rex:" + host + u.path
        } else {
            subId = "rex:" + (title.isEmpty ? "collection" : title)
        }
        return SubscriptionManifest(
            schemaVersion: 1, id: subId, name: title.isEmpty ? "Rex 合集" : title,
            modules: entries)
    }

    /// .hawk容错形态:schemaVersion字符串/缺省、条目缺name/type/version、
    /// 直链别名字段;id仍必填保严对账,不放宽冒认口径
    private static func tolerantHawkManifest(from data: Data, sourceURL: String?) -> SubscriptionManifest? {
        guard let obj0 = jsonObject(data) as? [String: Any] else { return nil }
        let obj = unwrappedManifestObject(obj0)
        guard let rawModules = obj["modules"] as? [Any] else { return nil }
        let entries = tolerantEntries(rawModules, requireId: true)
        guard !entries.isEmpty else { return nil }
        let schemaRaw = manifestString(obj, ["schemaVersion"])
        let schema = schemaRaw.isEmpty ? 1 : (Int(schemaRaw) ?? -1)
        var subId = manifestString(obj, ["id"])
        if subId.isEmpty, let sourceURL, let u = URL(string: sourceURL), let host = u.host {
            subId = "hawk:" + host + u.path
        }
        let name = manifestString(obj, ["name", "title"])
        return SubscriptionManifest(
            schemaVersion: schema, id: subId,
            name: name.isEmpty ? "订阅合集" : name, modules: entries)
    }

    /// .hawk 订阅：逐项下载+校验脚本 meta.id 与清单一致后才落盘；
    /// 同订阅重导同步新增/更新/删除，失败项保留旧版不误删。
    func importSubscription(data: Data, sourceURL: String?) async throws -> ModuleImportResult {
        guard data.count <= 1_500_000 else {
            throw JSError.message("订阅文件过大（上限 1,500,000 字节）")
        }
        let manifest: SubscriptionManifest
        var relaxIdMatch = false
        if let rex = Self.rexManifest(from: data, sourceURL: sourceURL) {
            manifest = rex
            // .rex 条目 id 可能是面板生成的 UUID，与脚本 meta.id 不一致，
            // 以脚本 meta.id 为准，不整项判失败
            relaxIdMatch = true
        } else {
            do {
                manifest = try JSONDecoder().decode(SubscriptionManifest.self, from: Self.strippingBOM(data))
            } catch {
                guard let hawk = Self.tolerantHawkManifest(from: data, sourceURL: sourceURL) else {
                    throw JSError.message("订阅清单格式不对：\(error.localizedDescription)")
                }
                manifest = hawk
            }
        }
        let subId = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let subName = manifest.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard manifest.schemaVersion == 1 else {
            throw JSError.message("不支持的订阅 schemaVersion \(manifest.schemaVersion)（只认 1）")
        }
        guard !subId.isEmpty, !subName.isEmpty, !manifest.modules.isEmpty else {
            throw JSError.message("订阅清单缺 id/name/modules")
        }
        guard manifest.modules.count <= 500 else {
            throw JSError.message("订阅模块数超限（\(manifest.modules.count) > 500）")
        }
        var seen = Set<String>()
        for e in manifest.modules {
            let eid = e.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !eid.isEmpty, !e.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !e.type.isEmpty, !e.url.isEmpty else {
                throw JSError.message("订阅条目缺必填字段（id/name/type/url）")
            }
            guard seen.insert(eid).inserted else {
                throw JSError.message("订阅条目 id 重复：\(eid)")
            }
        }

        // P0-10 订阅 id 绑首次来源：已绑定且本次直链来源不同、且该订阅仍有模块在装，
        // 判定冒认/换源，整单拒绝零改动；模块删光后允许换源（remove 时解绑）。
        let existingSubCount = modules.filter { $0.subscriptionId == subId }.count
        if let sourceURL, let bound = subscriptionSources()[subId],
           Self.normalizeSource(bound) != Self.normalizeSource(sourceURL),
           existingSubCount > 0 {
            throw JSError.message("订阅「\(subName)」(id \(subId)) 已绑定来源 \(bound)，本次来源 \(sourceURL) 不一致，拒绝导入（防冒认，未做任何更改）。如确要换源，先删除该订阅的全部模块再导入。")
        }

        var result = ModuleImportResult(title: subName, isSubscription: true)
        var fetched: [(module: JSModule, manifestVersion: String)] = []
        for (index, entry) in manifest.modules.enumerated() {
            importProgress = "导入订阅 \(index + 1)/\(manifest.modules.count)：\(entry.name)"
            let eid = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if entry.type != "source" {
                result.failures.append("\(entry.name)：不支持的类型 \(entry.type)，已跳过")
                continue
            }
            if let api = entry.apiVersion, api != 3 {
                result.failures.append("\(entry.name)：apiVersion \(api) 不支持（只认 3），已跳过")
                continue
            }
            // P2-4 音乐/有声书无专门 UI：允许导入但结果明示按影视展示，不假装支持
            if let cat = entry.category, cat == "music" || cat == "audiobook" {
                result.failures.append("\(entry.name)：category \(cat) 暂无专门音频界面，将按影视列表展示")
            }
            if let cat = entry.category, !["video", "music", "audiobook"].contains(cat) {
                result.failures.append("\(entry.name)：category \(cat) 不合法，已跳过")
                continue
            }
            do {
                // 条目相对 URL 按订阅直链解析；粘贴/文件订阅无基准则逐项报错不猜
                let entryURL: String
                if let u = URL(string: entry.url), u.scheme != nil {
                    entryURL = entry.url
                } else if let sourceURL, let base = URL(string: sourceURL),
                          let resolved = URL(string: entry.url, relativeTo: base)?.absoluteURL {
                    entryURL = resolved.absoluteString
                } else {
                    throw JSError.message("条目 URL 是相对地址且订阅无直链基准：\(entry.url)")
                }
                let codeData = try await download(entryURL, maxBytes: 1_500_000, fresh: true)
                guard let code = String(data: codeData, encoding: .utf8), !code.isEmpty else {
                    throw JSError.message("脚本不是 UTF-8 文本")
                }
                var m = try await probeModule(code: code, sourceURL: entryURL,
                                              subscriptionId: subId, subscriptionName: subName,
                                              subscriptionURL: sourceURL)
                guard relaxIdMatch || m.id == eid else {
                    throw JSError.message("脚本 meta.id \(m.id) 与清单 \(eid) 不一致")
                }
                if m.icon == nil { m.icon = entry.icon }
                fetched.append((module: m, manifestVersion: entry.version))
            } catch {
                result.failures.append("\(entry.name)：\(error.localizedDescription)")
            }
        }
        guard !fetched.isEmpty else {
            throw JSError.message(result.summary)
        }

        // P0-10 同步删除阈值：清单外待删超半数且 ≥3 个，疑似残缺清单，
        // 在任何落盘前整单取消并报删除名单（取消无损）；确要删先手动删后重导。
        // 粘贴/文件导入无来源可核，一律不执行同步删除（只装/更新）。
        let manifestIds = relaxIdMatch
            ? Set(fetched.map { $0.module.id })
            : Set(manifest.modules.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) })
        let deletions = modules.filter { $0.subscriptionId == subId && !manifestIds.contains($0.id) }
        let canSyncDelete = sourceURL != nil
        if canSyncDelete && deletions.count >= 3 && deletions.count * 2 > existingSubCount {
            throw JSError.message("订阅「\(subName)」本次清单将同步删除 \(deletions.count)/\(existingSubCount) 个模块，疑似残缺清单，已取消导入（未做任何更改）。将删除：\n"
                + deletions.map { "\($0.name)（\($0.id)）" }.joined(separator: "\n")
                + "\n如确要删除，请先手动删除这些模块后重新导入。")
        }

        // 版本择优：比较口径取清单 version 与脚本 meta.version 较低者，
        // 现行版更高不覆盖（旧订阅重导不降版），同版哈希不同热修替换，逐个报明
        for item in fetched {
            let m = item.module
            // 清单缺version认脚本meta版,不拿空版把更新判成跳过
            let effective = item.manifestVersion.isEmpty ? m.version
                : (Self.compareVersions(item.manifestVersion, m.version) <= 0
                    ? item.manifestVersion : m.version)
            switch upsertVersioned(m, effectiveVersion: effective) {
            case .installed: result.installed += 1
            case .updated: result.updated += 1
            case .replacedSameVersion:
                result.updated += 1
                result.notes.append("同版热修：\(m.name)（\(m.id)）v\(m.version) 代码哈希不同，已强制替换现行代码")
            case .skipped(let existing):
                result.skipped.append("\(m.name)（\(m.id)）：现行 v\(existing)，订阅 v\(effective)（清单 v\(item.manifestVersion) / 脚本 v\(m.version)），未覆盖保留现行")
            case .blocked(let reason):
                result.failures.append("\(m.name)（\(m.id)）：\(reason)")
            }
        }
        // 同步删除：清单里已移除的本订阅模块删掉并清其数据（P0-11）；
        // 清单内失败/跳过项在 manifestIds 内，保留旧版
        if canSyncDelete {
            for d in deletions { purgeModuleData(d) }
            modules.removeAll { $0.subscriptionId == subId && !manifestIds.contains($0.id) }
            result.removed = deletions.count
        } else if !deletions.isEmpty {
            result.notes.append("粘贴/文件导入未核来源，未执行同步删除，清单外 \(deletions.count) 个模块保留："
                + deletions.map { "\($0.name)（\($0.id)）" }.joined(separator: "、"))
        }
        save()
        // 首次直链导入绑定来源；删光后换源导入在此重新绑定（P0-10）
        if let sourceURL {
            setSubscriptionSource(subId, sourceURL)
        }
        if let dataError {
            result.failures.append("落盘状态：\(dataError)")
        }
        return result
    }

    // MARK: - Rex 式模块更新（检查新版 / 一键更新全部 / 单模块更新）

    /// 可更新来源去重：订阅按 subscriptionURL 一组，单模块按 sourceURL；
    /// 文件/粘贴导入无直链的列入 noSource 明说，不假装查过。
    private func updateSources() -> (subscriptions: [String], singles: [JSModule], noSource: [String]) {
        var subs: [String] = []
        var seenSub = Set<String>()
        var singles: [JSModule] = []
        var noSource: [String] = []
        for m in modules {
            if let sub = m.subscriptionURL, !sub.isEmpty {
                if seenSub.insert(sub).inserted { subs.append(sub) }
            } else if let src = m.sourceURL, !src.isEmpty {
                singles.append(m)
            } else {
                noSource.append(m.name)
            }
        }
        return (subs, singles, noSource)
    }

    /// 检查新版（只查不装）：订阅拉清单比版本+新增，单模块拉脚本探 meta
    /// 比版本/同版哈希。结果写 availableUpdates 供角标/横幅，失败逐项报。
    @discardableResult
    func checkForUpdates() async -> ModuleUpdateCheckResult {
        var result = ModuleUpdateCheckResult()
        guard !checkingUpdates, !importing else {
            result.failures.append("正在导入/检查中，请稍候")
            return result
        }
        checkingUpdates = true
        defer { checkingUpdates = false }
        let sources = updateSources()
        result.noSource = sources.noSource
        let installed = modules
        let installedById = Dictionary(installed.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        for subURL in sources.subscriptions {
            result.checkedSources += 1
            do {
                let data = try await download(subURL, maxBytes: 1_500_000, fresh: true)
                let rex = Self.rexManifest(from: data, sourceURL: subURL)
                let manifest: SubscriptionManifest
                if let rex {
                    manifest = rex
                } else if let strict = try? JSONDecoder().decode(
                    SubscriptionManifest.self, from: Self.strippingBOM(data)) {
                    manifest = strict
                } else if let hawk = Self.tolerantHawkManifest(from: data, sourceURL: subURL) {
                    manifest = hawk
                } else {
                    throw JSError.message("订阅清单格式不对")
                }
                // F1：.rex 导入 relaxIdMatch 以脚本 meta.id 落盘，清单
                // entry.id 可能是面板 UUID，拿它查 installedById 恒查不到、
                // 恒报新增角标不清。已装模块的 sourceURL 是导入时解析后
                // 的 entryURL、subscriptionURL 是清单直链，故 .rex 按
                // 本订阅池内 sourceURL==entry.url 匹配（相对地址同导入
                // 口径按 subURL 解析），次全局 sourceURL、再 id 兜底；
                // 全查不到才报新增。.hawk 清单 id 与 meta.id 强制一致，
                // 口径不变，只查 installedById。
                let rexPool = rex == nil ? [] : installed.filter { m in
                    m.subscriptionId == manifest.id
                        || m.subscriptionURL.map { Self.normalizeSource($0) }
                            == Self.normalizeSource(subURL)
                }
                var matchedIds = Set<String>()
                for entry in manifest.modules where entry.type == "source" {
                    let eid = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cur: JSModule?
                    if rex != nil {
                        let rawURL = entry.url.trimmingCharacters(in: .whitespacesAndNewlines)
                        let entryURL: String
                        if let u = URL(string: rawURL), u.scheme != nil {
                            entryURL = rawURL
                        } else if let base = URL(string: subURL),
                                  let resolved = URL(string: rawURL, relativeTo: base)?.absoluteURL {
                            entryURL = resolved.absoluteString
                        } else {
                            entryURL = rawURL
                        }
                        let normEntryURL = Self.normalizeSource(entryURL)
                        cur = rexPool.first {
                                $0.sourceURL.map { Self.normalizeSource($0) } == normEntryURL
                            }
                            ?? installed.first {
                                $0.sourceURL.map { Self.normalizeSource($0) } == normEntryURL
                            }
                            ?? installedById[eid]
                        // 同一已装模块被多条目命中只认首条，不重复报角标
                        if let cur, !matchedIds.insert(cur.id).inserted { continue }
                    } else {
                        cur = installedById[eid]
                    }
                    if let cur {
                        if !entry.version.isEmpty,
                           Self.compareVersions(cur.version, entry.version) < 0 {
                            result.updates.append(ModuleUpdateInfo(
                                moduleId: cur.id, name: cur.name,
                                currentVersion: cur.version,
                                remoteVersion: entry.version,
                                sourceLabel: manifest.name, sourceURL: subURL))
                        }
                    } else {
                        result.updates.append(ModuleUpdateInfo(
                            moduleId: eid, name: entry.name,
                            currentVersion: nil,
                            remoteVersion: entry.version.isEmpty ? "未知" : entry.version,
                            sourceLabel: manifest.name, sourceURL: subURL))
                    }
                }
                result.succeededSources += 1
            } catch {
                result.failedSourceURLs.append(subURL)
                result.failures.append("订阅 \(subURL)：\(error.localizedDescription)")
            }
        }
        for m in sources.singles {
            guard let src = m.sourceURL else { continue }
            result.checkedSources += 1
            do {
                let data = try await download(src, maxBytes: 1_500_000, fresh: true)
                if let formError = Self.nonModuleFormError(data) {
                    throw JSError.message(formError)
                }
                guard let code = String(data: Self.strippingBOM(data), encoding: .utf8), !code.isEmpty else {
                    throw JSError.message("脚本不是 UTF-8 文本")
                }
                let remote = try await probeModule(code: code, sourceURL: src)
                guard remote.id == m.id else {
                    throw JSError.message("直链脚本 id \(remote.id) 与已装 \(m.id) 不一致，未更新")
                }
                let cmp = Self.compareVersions(m.version, remote.version)
                if cmp < 0 {
                    result.updates.append(ModuleUpdateInfo(
                        moduleId: m.id, name: m.name,
                        currentVersion: m.version, remoteVersion: remote.version,
                        sourceLabel: "直链", sourceURL: src))
                } else if cmp == 0, Self.codeHash(m.code) != Self.codeHash(remote.code) {
                    result.updates.append(ModuleUpdateInfo(
                        moduleId: m.id, name: m.name,
                        currentVersion: m.version, remoteVersion: remote.version,
                        sourceLabel: "直链", sourceURL: src, isHotfix: true))
                }
                result.succeededSources += 1
            } catch {
                result.failedSourceURLs.append(src)
                result.failures.append("\(m.name)：\(error.localizedDescription)")
            }
        }
        // 检查失败的来源保留上次新版提示，不被空结果冲掉谎报最新
        let retained = availableUpdates.filter { info in
            result.failedSourceURLs.contains(info.sourceURL)
                && !result.updates.contains(where: { $0.moduleId == info.moduleId })
        }
        availableUpdates = result.updates + retained
        if result.succeededSources > 0 { lastUpdateCheck = Date() }
        return result
    }

    /// 一键更新全部：逐来源走既有 importURL（版本择优/冒认防护/同步删除
    /// 口径不变，旧版不降、同版热修替换），汇总后自动复查刷新角标。
    func updateAllModules() async -> ModuleImportResult {
        let sources = updateSources()
        var total = ModuleImportResult(title: "模块更新")
        if sources.subscriptions.isEmpty && sources.singles.isEmpty {
            total.notes.append("没有可更新的来源（模块均为文件/粘贴导入，无直链）。")
            return total
        }
        for url in sources.subscriptions + sources.singles.compactMap({ $0.sourceURL }) {
            do {
                let r = try await importURL(url)
                total.installed += r.installed
                total.updated += r.updated
                total.removed += r.removed
                total.skipped.append(contentsOf: r.skipped)
                total.failures.append(contentsOf: r.failures)
                total.notes.append(contentsOf: r.notes)
            } catch {
                total.failures.append("\(url)：\(error.localizedDescription)")
            }
        }
        await checkForUpdates()
        return total
    }

    /// 单模块更新：订阅模块更新整个订阅，单模块拉直链；无直链明说。
    func updateModule(_ m: JSModule) async throws -> ModuleImportResult {
        if let sub = m.subscriptionURL, !sub.isEmpty {
            let r = try await importURL(sub)
            await checkForUpdates()
            return r
        }
        if let src = m.sourceURL, !src.isEmpty {
            let r = try await importURL(src)
            await checkForUpdates()
            return r
        }
        throw JSError.message("「\(m.name)」是文件/粘贴导入，没有直链可更新；请重新导入新版文件。")
    }
}
