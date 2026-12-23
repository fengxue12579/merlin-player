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
