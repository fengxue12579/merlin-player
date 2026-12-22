import Foundation
import Network

// 卡顿档位记忆（映匣 1.7.7(95) Smooth Motion 同思路，用户令并进 1.1.20）：
// 某条线路在本机某内核上卡死/自动降档过，记住坏内核，下次进同一线路
// 直接跳过该内核走替代路，不再重复试卡顿档位。手动在内核菜单切回
// 该内核即清除记忆（可选回），再卡再记。30 天过期，上限 200 条防膨胀。
enum StallMemory {
    private static let lock = NSRecursiveLock()
    private static let key = "stallMemory.v1"
    private static let timeKey = "stallMemory.v1.time"
    private static let maxAge: TimeInterval = 30 * 24 * 3600
    private static let cap = 200

    // 线路身份：调用方拼 模块/站源/线路 + 画质桶（尺寸维度），同线路同档才命中，
    // 换线路/换档位不误伤。集名不进 key，下一集同线路同样跳过。
    static func lineKey(_ parts: String...) -> String {
        parts.joined(separator: "|")
    }

    // 单槽改多槽：同线路多个坏内核并存（逗号拼接，旧单值兼容读），
    // 旧版 dict[line]=kernel 覆盖会 Aether 坏→FS 坏→下次又回 Aether 乒乓。
    static func badKernels(line: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults.standard
        guard let raw = (d.dictionary(forKey: key) as? [String: String])?[line] else { return [] }
        let t = (d.dictionary(forKey: timeKey) as? [String: Double])?[line] ?? 0
        if Date().timeIntervalSince1970 - t > maxAge {
            clear(line: line)
            return []
        }
        return Set(raw.split(separator: ",").map(String.init))
    }

    static func badKernel(line: String) -> String? { badKernels(line: line).first }

    // 记住坏内核后下次的起始内核：只跳过坏内核，不改选定本身——
    // 原本选定（用户默认/模块钉/粘性等上层已定结果）不在坏集合时
    // 回 nil 不换（只坏 AV/remux 不得把默认 Aether 顶成 FS）；选定
    // 本身坏过才按成对回退（Aether/重封装->FS、FS/AV->Aether），
    // 首选也坏则按 FS>Aether>重封装>AV 序挑下一个没坏过的；
    // 全坏回 nil 走原选定（手动菜单仍可切回清记忆）。
    // selected="auto" 的实际起始是 Aether，按 aether 判。
    static func preferredKernel(line: String, selected: String) -> String? {
        preferredKernel(line: line, selected: selected, avoiding: [])
    }

    // 身份禁区版：avoiding 为内容身份禁止的内核（杜比禁 fsplayer/remux、
    // HDR10 转 SDR 禁非 FS）。卡顿记忆只跳坏内核，不得把杜比顶进 FS
    // 或把 HDR10 顶离 FS；禁区内无候选回 nil，由身份路由定案。
    static func preferredKernel(line: String, selected: String,
                                avoiding: Set<String>) -> String? {
        let bad = badKernels(line: line)
        let sel = selected.lowercased() == "auto" ? "aether" : selected.lowercased()
        guard bad.contains(sel) else { return nil }
        let primary = (sel == "aether" || sel == "remux") ? "fsplayer" : "aether"
        // AV/重封装只作本会话降档终点/显性手动，不作卡顿记忆
        // 起始替代（2026-12-22 真机：AE/FS 坏账把起始顶成重封装，
        // 自动识别被绕过、每集直落重封装无进度）；AE/FS 全坏回 nil
        // 按选定 AE 起始，会话内降档链 AE→FS→重封装仍可落重封装
        for k in [primary, "fsplayer", "aether"]
        where k != sel && !bad.contains(k) && !avoiding.contains(k) {
            return k
        }
        return nil
    }

    static func record(line: String, badKernel kernel: String) {
        lock.lock(); defer { lock.unlock() }
        guard ["aether", "remux", "avplayer", "fsplayer"].contains(kernel), !line.isEmpty else { return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        var bad = Set((dict[line] ?? "").split(separator: ",").map(String.init))
        bad.insert(kernel)
        dict[line] = bad.sorted().joined(separator: ",")
        times[line] = Date().timeIntervalSince1970
        if dict.count > cap {
            // 按时间淘汰最旧，防无限膨胀
            let sorted = dict.keys.sorted { (times[$0] ?? 0) < (times[$1] ?? 0) }
            for old in sorted.prefix(dict.count - cap) {
                dict.removeValue(forKey: old)
                times.removeValue(forKey: old)
            }
        }
        d.set(dict, forKey: key)
        d.set(times, forKey: timeKey)
    }

    // 手动切回某内核：只清该内核的坏记忆，其余坏内核保留（多槽）
    static func clear(line: String, ifBadKernel kernel: String) {
        lock.lock(); defer { lock.unlock() }
        var bad = badKernels(line: line)
        guard bad.remove(kernel) != nil else { return }
        if bad.isEmpty { clear(line: line); return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        dict[line] = bad.sorted().joined(separator: ",")
        d.set(dict, forKey: key)
    }

    static func clear(line: String) {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        dict.removeValue(forKey: line)
        times.removeValue(forKey: line)
        d.set(dict, forKey: key)
        d.set(times, forKey: timeKey)
    }
}

// 同剧同线路内核粘性（2026-12-19 用户真机：模块/猫源切下一集 AE 跳 FS）：
// 本集成功起播的内核记为本剧偏好，下一集默认同内核，预探/模块钉不得覆盖；
// 手动选的跨集、退出重进保持。失败降档时 recordBad 清掉同内核粘性。
enum KernelStickiness {
    private static let lock = NSRecursiveLock()
    private static let key = "kernelStickiness.v1"
    private static let timeKey = "kernelStickiness.v1.time"
    private static let manualKey = "kernelStickiness.v1.manual"
    private static let maxAge: TimeInterval = 90 * 24 * 3600
    private static let cap = 300
    private static let valid = ["aether", "fsplayer", "avplayer", "remux"]

    static func preferred(line: String) -> (kernel: String, manual: Bool)? {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults.standard
        guard let k = (d.dictionary(forKey: key) as? [String: String])?[line],
              valid.contains(k) else { return nil }
        let t = (d.dictionary(forKey: timeKey) as? [String: Double])?[line] ?? 0
        if Date().timeIntervalSince1970 - t > maxAge { clear(line: line); return nil }
        let manual = (d.dictionary(forKey: manualKey) as? [String: Bool])?[line] ?? false
        return (k, manual)
    }

    static func recordGood(line: String, kernel: String, manual: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard valid.contains(kernel), !line.isEmpty else { return }
        // 已有手动偏好时，自动成功不覆盖手动选择（除非本次也是手动）
        if let cur = preferred(line: line), cur.manual, !manual { return }
        let d = UserDefaults.standard
        var dict = d.dictionary(forKey: key) as? [String: String] ?? [:]
        var times = d.dictionary(forKey: timeKey) as? [String: Double] ?? [:]
        var manuals = d.dictionary(forKey: manualKey) as? [String: Bool] ?? [:]
        let wasManualSame = (manuals[line] ?? false) && dict[line] == kernel
        dict[line] = kernel
        times[line] = Date().timeIntervalSince1970
        manuals[line] = manual || wasManualSame
        if dict.count > cap {
            let sorted = dict.keys.sorted { (times[$0] ?? 0) < (times[$1] ?? 0) }
            for old in sorted.prefix(dict.count - cap) {
                dict.removeValue(forKey: old); times.removeValue(forKey: old); manuals.removeValue(forKey: old)
            }
        }
        d.set(dict, forKey: key); d.set(times, forKey: timeKey); d.set(manuals, forKey: manualKey)
    }

    // 失败降档只清自动粘性，不清手动偏好（手动最高，本次降档只作用
    // 本会话；旧版一次失败清手动，与「手动跨集保持」口径冲突）
    static func recordBad(line: String, kernel: String) {
        lock.lock(); defer { lock.unlock() }
        if let pref = preferred(line: line), pref.kernel == kernel, !pref.manual {
            clear(line: line)
        }
    }

    static func clear(line: String) {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults.standard
        for k in [key, timeKey, manualKey] {
            var dict = d.dictionary(forKey: k) ?? [:]
            dict.removeValue(forKey: line)
            d.set(dict, forKey: k)
        }
    }
}

// 直播 FLV/RTMP 内核路由单源（半糖录屏片3 2026-12-22，连接中黑屏）：
// AVPlayer 根本不认 FLV/RTMP、重封装本地清单贴直播边缘起不来
// （liveRemuxBlocked 已挡），自动链只许 FSPlayer<->Aether 两路；
// 默认 FS 起始（FFmpeg 认 FLV，AetherKit 注释真机已验含直播 FLV），
// Aether 首帧看门狗 30 秒才降是录屏「连接中」等很久的直接来源，
// 不再拿它当直播 FLV 第一路。双路都失败回 nil 走错误页明示重试，
// 绝不落 AV：旧链 Aether 失败落 avplayer 又被 liveRemuxBlocked
// 挡回 Aether 分支、同 kernel 值不重挂、内层 fellBack 已置，
// 看门狗停摆连接中无限（代码层实锤，真机入口未证实）。
// 本集显性手动与杜比身份不经此路由（手动选啥播啥、杜比回 Aether）。
enum LiveFLVRoute {
    // 宿主首帧看门狗：直播 FLV 任一内核 12 秒无首帧即换另一路，
    // 不等内层 30 秒看门狗；双路各 12 秒封顶后错误页，不无限连接中。
    static let firstFrameTimeout: TimeInterval = 12

    static func isLiveFLV(isLive: Bool, url: String) -> Bool {
        isLive && LiveClassifier.isLiveStreamContainer(url)
    }

    // 起始内核：FS 未失败过直达 FS，FS 已失败本 URL 才 Aether；
    // 非直播 FLV/显性手动/杜比回 nil 由上层原路由定案。
    static func startKernel(isLive: Bool, url: String, fsFailed: Bool,
                            explicitManual: Bool, dolby: Bool) -> String? {
        guard isLiveFLV(isLive: isLive, url: url),
              !explicitManual, !dolby else { return nil }
        return fsFailed ? "aether" : "fsplayer"
    }

    // 自动失败去向：只在 FS/Aether 间换，另一路也失败过回 nil
    // （错误页）；from 为 avplayer/remux（手动误选后失败）同样
    // 只回 FS/Aether 未失败路，永不自动落 AV/重封装。
    static func afterFailure(from: String, isLive: Bool, url: String,
                             fsFailed: Bool, aetherFailed: Bool) -> String? {
        guard isLiveFLV(isLive: isLive, url: url) else { return nil }
        switch from {
        case "fsplayer":
            return aetherFailed ? nil : "aether"
        case "aether":
            return fsFailed ? nil : "fsplayer"
        default:
            if !fsFailed { return "fsplayer" }
            return aetherFailed ? nil : "aether"
        }
    }
}

// 预加载网络门：蜂窝（isExpensive）/受限（isConstrained，低数据模式）
// 不预加载、不探时长，省流量；Wi-Fi/有线放行。共享一个 NWPathMonitor
// 常驻监听，路径未知（刚启动未回调）不误拦正片相关预载。
enum PreloadNetworkGate {
    private static let lock = NSLock()
    private static var monitor: NWPathMonitor?
    private static var expensive = false
    private static var constrained = false
    static var blocksPreload: Bool {
        lock.lock(); defer { lock.unlock() }
        if monitor == nil {
            let m = NWPathMonitor()
            m.pathUpdateHandler = { path in
                lock.lock()
                expensive = path.isExpensive
                constrained = path.isConstrained
                lock.unlock()
            }
            m.start(queue: DispatchQueue(label: "merlin.preload.netgate"))
            monitor = m
        }
        return expensive || constrained
    }
}

// RemuxStallLogic 自 RemuxRoute.swift 整段迁入（2026-12-22 r5 收口：
// 本文件已入测试 target，纯逻辑单测闭包；RemuxRoute 引用不变）。
// MARK: - 重封装卡住判定/进度口径（纯逻辑单源，可单测）
//
// 2026-12-22 真机「重封装卡住就续播不了」+「进度条一小段一小段
// 加」+「拖进度多了怕播不了」：旧看门狗只判产出停滞（且只在贴
// 边缘时），播放头冻住但产出还在涨（EVENT 清单新片已到、
// AVPlayer 不续播）只能等内层 15s 冻结看门狗；总时长探不到时
// 分母=已产出随产出涨；拖越已产出/续播追赶期无任何提示，
// 看着像拖了没反应。判定与口径抽纯函数，watchPump 只采样喂数。
enum RemuxStallLogic {
    static let maxRebuildAttempts = 3
    static let producedStallLimit = 10
    static func headStallLimit(isLive: Bool) -> Int { isLive ? 8 : 12 }

    static func canRebuild(attempts: Int) -> Bool {
        attempts < maxRebuildAttempts
    }

    enum Verdict: Equatable {
        case ok
        case waitEdge            // 贴边缘/产出追赶中：显提示等产出
        case rebuildProducedStall
        case rebuildHeadStall
    }

    // 双判：产出停滞（泵/供字节挂住）与播放头停滞（有数据不播）
    // 任一实锤即重建。产出追赶期（produced 远低于续播位 head、
    // 产出在涨）播放头不动是预期，只等不重建——旧版 onTime 冲位
    // 修后 head 停在续播位，误判会把追赶中的会话反复打掉。
    static func verdict(headStallSeconds: Int, producedStallSeconds: Int,
                        produced: Double, head: Double,
                        finished: Bool, paused: Bool, suppressed: Bool,
                        isLive: Bool) -> Verdict {
        if finished || paused || suppressed { return .ok }
        if producedStallSeconds >= producedStallLimit, produced - head < 2 {
            return .rebuildProducedStall
        }
        if headStallSeconds >= headStallLimit(isLive: isLive),
           produced > 0, produced >= head - 1 {
            return .rebuildHeadStall
        }
        if produced - head < 2, headStallSeconds >= 2 {
            return .waitEdge
        }
        return .ok
    }

    // 进度分母：探到真总长（demuxer/EXTINF/宿主）就固定，不随
    // 产出一段段涨；产出明显越过总长（探值严重偏小）才认现实
    // 抬升。探不到如实回已产出（G101 兜底，不编造总长）。
    static func displayTotal(knownTotal: Double, produced: Double,
                             finished: Bool) -> Double {
        if knownTotal > 0, produced <= knownTotal + 2 { return knownTotal }
        return max(knownTotal, produced)
    }

    // 贴边缘/追赶等待提示：拖越已产出与续播追赶都落在这里，
    // 明示已产出到哪、离目标/总长多远；超时出口由双判重建与
    // 重建耗尽后的降档/错误页（可切内核）承担，不无限死等。
    static func edgeWaitHint(produced: Double, head: Double,
                             knownTotal: Double) -> String {
        func fmt(_ t: Double) -> String {
            let v = max(0, Int(t))
            return String(format: "%d:%02d", v / 60, v % 60)
        }
        if produced < head - 1 {
            return "重封装产出追赶中：已产出 \(fmt(produced)) / 续播位 \(fmt(head))"
        }
        if knownTotal > produced + 2 {
            return "等待重封装产出：已产出 \(fmt(produced)) / 总 \(fmt(knownTotal))"
        }
        return "等待重封装产出：已产出 \(fmt(produced))"
    }
}


// MARK: - Rex 1.3 靠齐片2 播放链纯逻辑（2026-12-22）
//
// 要点2-3：预加载一直缓冲不起播、MKV 不稳定网络提前结束/重连后
// 冻结、倍速切换不暂停、重复拖动/缓存段续播不回退。判定抽纯
// 函数单源于此（已入测试 target）；NativePlayer 同 target 直用，
// AetherKit/FSKit 独立 target 不能引主模块（project.yml 未同编
// 本文件，本片不改 project.yml），两 kit 按同常量/同口径复刻
// 判定并在接线处注明，改口径须三处同改。
// 既有看门狗不重做：AE 首播 30s/stalled 8s/冻结 15s（直播 8s）、
// FS 首帧 30s/冻结 15s（直播 8s）、AV 宿主起播 30s/冻结 15s
// （直播 8s）、直播 FLV 宿主首帧 12s，均已有界换路/明示；
// 本片只补看门狗抓不到的形态：提前 ended（phase 已停、playing
// 转 false，冻结看门狗以 playing 为门永不触发）、切速把引擎
// 停成 paused（同理堵死冻结看门狗）、seek 落点前轮询旧位置
// 覆盖乐观目标（进度回退闪/连拖累加基线被旧位拽回）。
enum PlaybackRecoveryLogic {
    // 提前结束判定余量：距真片尾 >10s 才算提前（片尾标记 seek
    // 到 dur、续播钳 dur-10 重播末段、时长探值小误差都不误判）；
    // 总长 <=20s 的短片不判（探值/片尾误差占比太高，宁可走
    // 正常播完/下一集，不拿重连赌短片）。
    static let prematureEndMargin: Double = 10
    static let prematureEndMinDuration: Double = 20
    // 同位置重连续位封顶：2 次仍提前结束/冻结即换路或错误页
    // 明示，不无限重连转圈；重连后真推进 >30s 视为已自愈，
    // 计数清零（长片多次断网各给满额，不一辈子只给 2 次）。
    static let maxReconnectAttempts = 2
    static let reconnectResetAdvance: Double = 30
    // seek 落点宽限：落点前轮询旧位置不得覆盖乐观目标；
    // 4s 仍未落点（缓存段外/慢网 accurate seek）放行轮询真值，
    // 不把显示冻在目标位冒充已播到。
    static let seekLandingGrace: TimeInterval = 4
    static let seekLandingTolerance: Double = 1.5

    enum ReconnectVerdict: Equatable {
        case reconnect   // 原地重连续位（同 URL 同头，位置续当前位）
        case giveUp      // 封顶耗尽：换路/错误页明示，不再转
    }

    // 提前结束：点播、用户意图在播、未被 PiP/后台/中断抑制、
    // 总长可信且当前位置距片尾超余量。直播 ended 不走此判
    // （直播无总长，结束即断流，由各内核走换路/错误页明示）。
    static func isPrematureEnd(position: Double, duration: Double,
                               isLive: Bool, wantsPlayback: Bool,
                               suppressed: Bool) -> Bool {
        guard !isLive, wantsPlayback, !suppressed else { return false }
        guard duration.isFinite, duration > prematureEndMinDuration,
              position.isFinite, position >= 0 else { return false }
        return position < duration - prematureEndMargin
    }

    static func reconnectVerdict(attempts: Int) -> ReconnectVerdict {
        attempts < maxReconnectAttempts ? .reconnect : .giveUp
    }

    // 重连后推进足够远才清零计数；原地反复提前结束不清零，
    // 保证封顶真封顶（防每次 ended 都重置计数无限重连）。
    static func shouldResetReconnectAttempts(position: Double,
                                             lastReconnectPosition: Double?) -> Bool {
        guard let last = lastReconnectPosition else { return false }
        return position > last + reconnectResetAdvance
    }

    // 倍速切换不暂停：切速前意图在播、未被中断/PiP 暂停抑制时，
    // 切速后须重申 play（部分引擎 setRate/playbackRate 会顺手
    // 停成 paused，Rex 1.3 非杜比音轨修的就是这形态）；用户已
    // 暂停/来电拔耳机/小窗暂停时绝不借切速抢播。
    static func rateChangeShouldResume(wantsPlayback: Bool,
                                       suppressed: Bool) -> Bool {
        wantsPlayback && !suppressed
    }

    enum SeekPollVerdict: Equatable {
        case landed          // 已落点：清 pending，认轮询真值
        case holdOptimistic  // 未落点：保乐观目标，不被旧位覆盖回退
        case acceptPolled    // 宽限耗尽：认轮询真值，不冻显示
    }

    // seek 落点判定：前跳认轮询 >= 目标-容差（落点后继续推进
    // 越过目标同样算落点，不冻在目标位）；后跳认轮询 <= 目标
    // +容差。方向由目标与 seek 前位置定；小步 seek（目标≈原
    // 位）轮询本就在容差内直接 landed，不hold。
    static func seekPollVerdict(polled: Double, target: Double,
                                seekFrom: Double,
                                elapsed: TimeInterval) -> SeekPollVerdict {
        if elapsed > seekLandingGrace { return .acceptPolled }
        if target >= seekFrom {
            return polled >= target - seekLandingTolerance
                ? .landed : .holdOptimistic
        }
        return polled <= target + seekLandingTolerance
            ? .landed : .holdOptimistic
    }
}
