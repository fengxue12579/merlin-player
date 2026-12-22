import Foundation
import SwiftUI
import UIKit

// MARK: - 弹幕（宿主层一份状态，三内核共用）
//
// 根因记录（2026-12-18 Aether 恒 0 条）：旧链只在模块/猫源自带 danmaku URL 时
// 才加载（App resolved?.danmaku / Direct danmakuURL），绝大多数源不自带 → 恒空；
// 自动匹配（danmu_api 搜索）只存在于 Native 面板手动搜索，默认 Aether 路从不触发，
// Aether 面板也只有开关+条数。且.task(id: danmakuURL) 切集时 nil→nil 不重跑。
// 现按架构定案：DanmakuController 收状态/加载/匹配，宿主 overlay 一份渲染、
// 一份面板，Aether/Native/Remux 只剩「弹」入口回调；切内核不丢、切集 prepare 换源。

struct DanmakuItem: Identifiable {
    let id = UUID()
    let time: Double
    let text: String
    let color: Color
    var colorValue: Int = 16777215 // 缓存键用：同 id 换色不串旧 ResolvedText
    var mode: Int = 1 // 1-3 滚动 / 4 底部固定 / 5 顶部固定 / 6 逆向（按滚动处理）
    var size: Double = 25 // 源字号，渲染按用户档比例映射
}

enum DanmakuLoader {
    /// 加载上限：超大回包/条数封顶防内存与排轨被拖死（正常一集
    /// 弹幕远低于此；超限截断保留靠前条目，不整表丢弃）
    static let maxBytes = 32 * 1024 * 1024
    static let maxItems = 100_000

    static func load(urlString: String,
                     timeout: TimeInterval = 15) async -> [DanmakuItem] {
        // 正文端点同回环优先口径（自带/导入的私网地址多半是
        // 机内服务下发的局域网 IP，发夹连不上先等满超时）：
        // 127.0.0.1 同端口同路径先试（拒绝即刻返回），原址兜底；
        // 公网/域名 commentURLVariants 原样单址不改写。
        let variants = DanmakuSearch.commentURLVariants(urlString)
        for (idx, candidate) in variants.enumerated() {
            guard let url = URL(string: candidate),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https" else { continue }
            // 回环变体封顶 5 秒：本机服务拒绝/回包都快，挂死
            // 不拖满原址预算；原址（末位）用满调用方 timeout。
            let budget = idx == variants.count - 1
                ? timeout : min(timeout, 5)
            var req = URLRequest(url: url, timeoutInterval: budget)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
            let http = resp as? HTTPURLResponse,
            (200...299).contains(http.statusCode),
            data.count <= maxBytes else { continue }
            let items = parse(data)
            if !items.isEmpty || idx == variants.count - 1 {
                return items
            }
        }
        return []
    }

    // 崩溃钳制（监工 F7）：源回 1e30/NaN/负数时 Int() 强转 trap 崩
    // App，旧版 mode/color/time/size 全裸转。统一钳制：time 0..7天、
    // mode 1..6、size 1..200、color 0..0xFFFFFF，非有限回兜底值。
    static func clampedTime(_ v: Double) -> Double {
        v.isFinite ? min(max(v, 0), 604_800) : 0
    }
    static func clampedMode(_ v: Double?) -> Int {
        guard let v, v.isFinite else { return 1 }
        return min(max(Int(min(max(v, -1e9), 1e9)), 1), 6)
    }
    static func clampedSize(_ v: Double) -> Double {
        v.isFinite ? min(max(v, 1), 200) : 25
    }
    static func clampedColor(_ v: Double?) -> Int {
        guard let v, v.isFinite else { return 16777215 }
        return min(max(Int(min(max(v, -1e9), 1e9)), 0), 0xFF_FFFF)
    }

    static func parse(_ data: Data) -> [DanmakuItem] {
        let text = String(data: data, encoding:.utf8) ?? ""
        var items: [DanmakuItem] = []
        // Bilibili/danmu_api XML: <d p="time,mode,size,color,...">text</d>
        let pattern = #"<d p="([\d.]+),(\d+),([\d.]+),(\d+)[^"]*">([^<]*)</d>"#
        if let regex = RegexCache.regex(pattern) {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if items.count >= maxItems { break }
                let t = clampedTime(Double(ns.substring(with: m.range(at: 1))) ?? 0)
                let mode = clampedMode(Double(ns.substring(with: m.range(at: 2))))
                let size = clampedSize(Double(ns.substring(with: m.range(at: 3))) ?? 25)
                let c = clampedColor(Double(ns.substring(with: m.range(at: 4))))
                let txt = decodeEntities(ns.substring(with: m.range(at: 5)))
                guard !txt.isEmpty else { continue}
                items.append(DanmakuItem(time: t, text: txt, color: color(c), colorValue: c, mode: mode, size: size))
            }
        }
        if items.isEmpty, let obj = try? JSONSerialization.jsonObject(with: data) {
            // danmu_api: {"danmuku":[[time,mode,color,uid,text],...]}；也认 comments/data/顶层数组、对象数组
            var rows: [Any] = []
            if let d = obj as? [String: Any] {
                // 空 danmuku 不遮蔽 comments/data 真值（旧版首键
                // 是空数组即 break，整表 0 条）；danmuku 为对象时
                // 再往里找 comments/data/list
                let containers = [d, d["danmuku"] as? [String: Any]].compactMap { $0 }
                outer: for container in containers {
                    for k in ["danmuku", "comments", "data", "list"] {
                        if let a = container[k] as? [Any], !a.isEmpty {
                            rows = a; break outer
                        }
                    }
                }
            } else if let a = obj as? [Any] { rows = a}
            for row in rows.prefix(maxItems) {
                if let a = row as? [Any], a.count >= 4 {
                    // 标准 5 元组 text 在 [4]；个别源 4 元组 [time,mode,color,text]
                    let txt = textValue(a.count >= 5 ? a[4] : nil) ?? textValue(a.last)
                    guard let rawT = number(a[0]), let txt, !txt.isEmpty else { continue}
                    let t = clampedTime(rawT)
                    let mode = clampedMode(number(a[1]))
                    let c = colorValue(a[2])
                    items.append(DanmakuItem(time: t, text: decodeEntities(txt),
                    color: color(c), colorValue: c, mode: mode, size: 25))
                } else if let o = row as? [String: Any] {
                    // Rex 标准形态 {comments:[{p,m}]}：p="time,mode,size,color,..."
                    // 旧版 number(p) 对整串恒 nil，标准形态整表解析 0 条
                    var pTime: Double? = nil
                    var pMode = 1
                    var pSize = 25.0
                    var pColor = 16777215
                    if let p = o["p"] as? String {
                        let parts = p.split(separator: ",").map(String.init)
                        if let first = parts.first { pTime = Double(first) }
                        if parts.count > 1 { pMode = clampedMode(Double(parts[1])) }
                        if parts.count > 2 { pSize = clampedSize(Double(parts[2]) ?? 25) }
                        if parts.count > 3 { pColor = clampedColor(Double(parts[3])) }
                    }
                    // explicit 字段优先于 p 串：{time,text,color,size,mode}
                    // 旧版只认 time/mode，color/size 被丢恒白/25
                    let t = number(o["time"]) ?? number(o["timestamp"]) ?? pTime ?? number(o["p"])
                    let txt = [o["text"], o["m"], o["content"]]
                        .compactMap { textValue($0) }
                        .first { !$0.isEmpty }
                    let c = o["color"] != nil ? colorValue(o["color"]) : pColor
                    let sz = number(o["size"]) ?? number(o["fontSize"]) ?? pSize
                    if let t, let txt, !txt.isEmpty {
                        items.append(DanmakuItem(time: clampedTime(t),
                        text: decodeEntities(txt),
                        color: color(c), colorValue: c,
                        mode: clampedMode(number(o["mode"]) ?? Double(pMode)),
                        size: clampedSize(sz)))
                    }
                }
            }
        }
        return items.sorted { $0.time < $1.time}
    }

    private static func color(_ c: Int) -> Color {
        Color(red: Double((c >> 16) & 255) / 255,
        green: Double((c >> 8) & 255) / 255,
        blue: Double(c & 255) / 255)
    }
    private static func number(_ v: Any?) -> Double? {
        // 非有限值（NaN/inf，含字符串 "nan"/"inf"）视为未报，
        // 不进 Int 强转与排序比较（监工 F7）
        if let n = v as? NSNumber {
            return n.doubleValue.isFinite ? n.doubleValue : nil
        }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
    private static func textValue(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber, n.doubleValue.isFinite {
            return n.stringValue
        }
        return nil
    }
    static func colorValue(_ v: Any?) -> Int {
        if let n = number(v) { return clampedColor(n) }
        if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespaces)
            // 十进制颜色串（"16711680"）按十进制；#RRGGBB/0x/含
            // a-f 字母的按十六进制。旧版全按 hex，"16711680" 变
            // 0x16711680 钳成白色，红弹幕全白。
            if t.hasPrefix("#") || t.lowercased().hasPrefix("0x") {
                let hex = t.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
                    .replacingOccurrences(of: "0x", with: "")
                    .replacingOccurrences(of: "0X", with: "")
                if let n = Int(hex, radix: 16) { return clampedColor(Double(n)) }
            } else if !t.isEmpty, t.allSatisfy({ $0.isNumber }) {
                if let n = Int(t) { return clampedColor(Double(n)) }
            } else if let n = Int(t, radix: 16) {
                return clampedColor(Double(n))
            }
        }
        return 16777215
    }
    private static func decodeEntities(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&apos;", with: "'")
        // 数值实体 &#123; / &#x1F600;
        if out.contains("&#"), let regex = RegexCache.regex(#"&#(x[0-9a-fA-F]+|\d+);"#) {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let body = ns.substring(with: m.range(at: 1))
                let code = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
                if let code, let scalar = Unicode.Scalar(code) { result += String(scalar)}
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }
}

// MARK: - danmu_api 搜索（基址来自猫源弹幕设置 /website/danmu/setting 的 urls）
//
// 实锤（猫源脚本 index.js + 本地起脚本实测）：config 的 video.danmuSearchUrl
// 是弹幕搜索前端页 http://127.0.0.1:9988/website/danmu/fe（HTML），不是 API 基址，
// 旧版拿它拼 /api/v2/search/anime 恒 404，内置弹幕永远调不通。
// 真 API 基址在 GET /website/danmu/setting 回包 data.urls[].address
// （面板「API 列表」：用户填的局域网 danmu_api + 内置弹幕 http://127.0.0.1:9999，
// 内置服务由猫源脚本自带监听）。autoPush 另走 play 的 extra.danmaku=/danmu-proxy。

struct DanmakuAnime: Identifiable {
    let animeId: Int // 只在 base 那个源内有意义，跨源同 id 是不同番
    // 复合 identity（base+animeId）：旧版 Identifiable 只认
    // animeId，多源同 id 候选在 ForEach 里身份相撞、勾选串台
    var id: String { "\(base ?? "")|\(animeId)" }
    let title: String
    var episodeCount: Int? = nil
    var typeDescription: String? = nil
    var base: String? = nil // search 命中源基址，取集只查该源防跨源串台
    // bangumiId 与 animeId 是两个命名空间（监工 F2）：danmu_api
    // /api/v2/bangumi/{id} 恒用 animeId，bangumiId 只另存展示/对照，
    // 绝不顶替 animeId 取集（旧版优先 bangumiId 必串台/404）
    var bangumiId: Int? = nil
    // 模块弹幕源（监工二轮片②-2，与 danmu_api 并列）：moduleId
    // 非空走 ModuleDanmuSource 三段，moduleAnimeId 为模块侧
    // 字符串 id（animeId 仅作面板勾选合成键，base=module:<id>）
    var moduleId: String? = nil
    var moduleAnimeId: String? = nil
    var moduleName: String? = nil
    static func fromModule(_ hit: ModuleDanmuHit) -> DanmakuAnime {
        var hash = 5381
        for b in hit.animeId.utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(b)
        }
        return DanmakuAnime(
            animeId: hash, title: hit.title,
            episodeCount: hit.episodeCount,
            typeDescription: hit.typeDescription,
            base: "module:\(hit.moduleId)",
            moduleId: hit.moduleId, moduleAnimeId: hit.animeId,
            moduleName: hit.moduleName)
    }
}

enum DanmakuSearch {
    /// 最近一次基址来源诊断（面板明说，不静默）。
    private(set) static var lastSourceDescription = "未探测"
    /// 最近一次真拿到有效回包的基址（回环变体成功时记
    /// 127.0.0.1 址，面板明示实际用的基址，不拿下发原址冒充）。
    private(set) static var lastUsedBase: String? = nil

    /// 搜索基址缓存：loadChain 多变体逐个 search、每次都重探
    /// 猫源 setting/config（ensureReady+两路 GET），一轮匹配
    /// 打十几次探测。成功结果缓存 120 秒；失败不缓存（下轮
    /// 重探自愈），手填基址变化即失效（userBases 直读不走缓存）。
    struct BasesCache {
        var bases: [String] = []
        var expiresAt: Date = .distantPast
        // 失败负缓存（真机「匹配中 0 条」长等之一）：基址探测
        // 失败旧版不缓存，loadChain 每个标题变体都重跑
        // ensureReady+setting/config+重试，模块源有回包时
        // 变体循环不早退、探测被放大数倍。失败短缓存 15 秒
        // 只折叠同一轮匹配的重复探测；「重新匹配」/手动搜索
        // 先 resetBasesCache，用户显式重试仍立即重探自愈。
        var negativeUntil: Date = .distantPast
        // 来源描述随缓存走：旧版缓存命中不回写描述，面板
        // 显示的是上一轮/未探测的旧话，与实际基址对不上。
        // 缓存只存下发原址，回环展开在用时现算（见
        // withLoopbackFallbacks），回环成功不进缓存也不会
        // 被负缓存误伤：负缓存只在 setting/config 全空时写。
        var sourceDescription: String = ""
        func valid(now: Date) -> Bool { !bases.isEmpty && now < expiresAt }
        func negativeValid(now: Date) -> Bool { now < negativeUntil }
    }
    static let basesCacheTTL: TimeInterval = 120
    static let basesNegativeTTL: TimeInterval = 15
    private static var basesCache = BasesCache()
    private static let basesLock = NSLock()
    static func resetBasesCache() {
        basesLock.lock(); defer { basesLock.unlock() }
        basesCache = BasesCache()
    }

    /// NSNumber 安全转 Int：超大/非有限值回 nil，不走 intValue 裸转
    static func safeInt(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, n.doubleValue.isFinite,
              n.doubleValue >= -9223372036854775808.0,
              n.doubleValue < 9223372036854775808.0 else { return nil }
        return Int(n.doubleValue)
    }

    private static func getJSON(_ urlString: String, timeout: TimeInterval) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
        (resp as? HTTPURLResponse)?.statusCode == 200,
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private static func normalizeBase(_ raw: String?) -> String? {
        var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        while s?.hasSuffix("/") == true { s?.removeLast() }
        guard let s, s.hasPrefix("http") else { return nil }
        // /website/danmu/fe 是前端页不是 API 基址，认了必 404
        if s.hasSuffix("/website/danmu/fe") || s.hasSuffix("/danmu/fe") { return nil }
        return s
    }

    /// 设置页手填基址（P1-9）：可填多个，逗号/分号/换行分隔。
    /// 填了就只用手填的（不装猫源也能匹配、也不等猫 Node 探测）；
    /// 留空才走猫源弹幕设置。非法项（非 http、/fe 前端页）丢弃。
    static func userBases() -> [String] {
        let raw = UserDefaults.standard.string(forKey: SettingsKey.danmakuBase) ?? ""
        var out: [String] = []
        for part in raw.components(separatedBy: CharacterSet(charactersIn: ",;，；\n")) {
            if let b = normalizeBase(part), !out.contains(b) { out.append(b) }
        }
        return out
    }

    /// 设置页连通测试：真打一次搜索接口，区分连不上/HTTP 错/回包不对。
    /// 私网基址同搜索口径回环优先试，结论明示实际连通的基址
    /// （旧版只测原址：机内服务下发局域网 IP 时设置页报连不上，
    /// 实际回环能通，误导用户改址）。
    static func probe(base raw: String) async -> String {
        guard let base = normalizeBase(raw) else {
            return "地址不合法：须 http(s):// 开头的 danmu_api 基址（不要填 /website/danmu/fe 前端页）"
        }
        var lastNote = "连不上"
        for candidate in withLoopbackFallbacks([base]) {
            var comps = URLComponents(string: "\(candidate)/api/v2/search/anime")
            comps?.queryItems = [URLQueryItem(name: "keyword", value: "test")]
            guard let url = comps?.url else { return "地址不合法：拼不出搜索接口" }
            var req = URLRequest(url: url)
            req.timeoutInterval = candidate == base ? 8 : 5
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                guard code == 200 else {
                    lastNote = "连通但接口返回 HTTP \(code)，基址可能不对"
                    continue
                }
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      obj["animes"] is [Any] else {
                    lastNote = "连通但回包不是 danmu_api 搜索格式，基址可能不对"
                    continue
                }
                lastUsedBase = candidate
                return candidate == base
                    ? "连通正常（\(candidate)）"
                    : "连通正常（实际走回环 \(candidate)，原址 \(base) 未用）"
            } catch {
                lastNote = "连不上：\(error.localizedDescription)"
            }
        }
        return lastNote
    }

    /// 全部弹幕 API 基址（面板顺序：用户 API 在前、内置弹幕在后），去重。
    /// 猫 Node 刚起时 setting 可能还没好，失败隔 1.5 秒重试一次。
    static func bases() async -> [String] {
        let user = userBases()
        if !user.isEmpty {
            lastSourceDescription = "设置页手填基址 " + user.joined(separator: "；")
            return user
        }
        basesLock.lock()
        let cached = basesCache
        basesLock.unlock()
        if cached.valid(now: Date()) {
            if !cached.sourceDescription.isEmpty {
                lastSourceDescription = cached.sourceDescription
            }
            return cached.bases
        }
        if cached.negativeValid(now: Date()) {
            if !cached.sourceDescription.isEmpty {
                lastSourceDescription = cached.sourceDescription
            }
            return []
        }
        // 冷启动竞态：猫 Node 未就绪先等（实际端口可能已自愈改听），
        // 没装猫源时 ensureReady 立即返回不拖慢弹幕搜索
        _ = await CatNode.shared.ensureReady(timeout: 20)
        for attempt in 0...1 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            var found: [String] = []
            var notes: [String] = []
            // 1) 弹幕设置 urls（真源）
            for path in ["/website/danmu/setting", "/danmu/setting"] {
                guard let obj = await getJSON(CatNode.base + path, timeout: 5) else { continue }
                let data = (obj["data"] as? [String: Any]) ?? obj
                let urls = data["urls"] as? [[String: Any]] ?? []
                for u in urls {
                    if let b = normalizeBase(u["address"] as? String), !found.contains(b) {
                        found.append(b)
                        notes.append("\(u["name"] as? String ?? "弹幕API") \(b)")
                    }
                }
                if !found.isEmpty { break }
            }
            // 2) config danmuSearchUrl 兜底（老脚本若给的是真 API 基址才认，/fe 前端页丢弃）
            if found.isEmpty,
            let obj = await getJSON(CatNode.base + "/config", timeout: 5) {
                let video = obj["video"] as? [String: Any]
                if let b = normalizeBase((video?["danmuSearchUrl"] as? String) ?? (obj["danmuSearchUrl"] as? String)) {
                    found.append(b)
                    notes.append("config.danmuSearchUrl \(b)")
                }
            }
            if !found.isEmpty {
                lastSourceDescription = notes.joined(separator: "；")
                basesLock.lock()
                basesCache = BasesCache(
                    bases: found,
                    expiresAt: Date().addingTimeInterval(basesCacheTTL),
                    sourceDescription: lastSourceDescription)
                basesLock.unlock()
                return found
            }
            // setting/config 都拿不到多半 Node 没起好，重试；拿到了但无 urls 也重试一次无妨
            lastSourceDescription = "猫源弹幕设置无可用 API（/website/danmu/setting urls 为空）"
        }
        basesLock.lock()
        basesCache = BasesCache(
            negativeUntil: Date().addingTimeInterval(basesNegativeTTL),
            sourceDescription: lastSourceDescription
                + "（失败负缓存 \(Int(basesNegativeTTL)) 秒，重新匹配/手动搜索立即重探）")
        basesLock.unlock()
        return []
    }

    /// 局域网基址回环变体:猫源setting下发内置弹幕为手机局域网
    /// IP(真机192.168.31.77:9999),服务实际在机内Node监听,
    /// 局域网发夹/本地网络权限下连不上恒0条;同端口127.0.0.1
    /// 变体优先试、原址兜底(旧版变体排原址之后,每轮搜索先
    /// 在发夹原址等满8秒超时才轮到回环,多标题变体逐个放大)。
    /// 本机无服务时回环拒绝即刻返回,不拖慢真局域网服务(NAS等);
    /// 回环回包形态不对/为空仍继续试原址,不劫持。公网/域名不改写。
    static func loopbackVariant(_ base: String) -> String? {
        guard var comps = URLComponents(string: base),
              let host = comps.host else { return nil }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        let isPrivate = parts[0] == 10
            || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 192 && parts[1] == 168)
        guard isPrivate else { return nil }
        comps.host = "127.0.0.1"
        return comps.string
    }
    static func withLoopbackFallbacks(_ bases: [String]) -> [String] {
        // 逐基址「回环变体→原址」成对展开:面板顺序(用户API
        // 在前、内置在后)不变,每址先试本机回环再试原址。
        var out: [String] = []
        for b in bases {
            if let v = loopbackVariant(b), !out.contains(v) {
                out.append(v)
            }
            if !out.contains(b) { out.append(b) }
        }
        return out
    }

    /// 猫源内置弹幕本机基址(setting urls 下发的内置项同址):
    /// setting/config 探测全失败时搜索/取集仍直试回环,不被
    /// 基址负缓存一并堵死(服务可能已起、只是setting端点坏)。
    /// 手填基址时不用:用户填了就只用手填的,不擅自加源。
    static let builtinLoopbackBase = "http://127.0.0.1:9999"
    static func searchTargets(bases: [String],
                              userConfigured: Bool) -> [String] {
        let expanded = withLoopbackFallbacks(bases)
        if expanded.isEmpty, !userConfigured {
            return [builtinLoopbackBase]
        }
        return expanded
    }
    /// 取集目标:带命中源只查该源的回环/原址对(同服务两址,
    /// 不跨源试同 animeId 串台);无源信息走全部基址展开。
    static func episodeTargets(base: String?,
                               bases: [String],
                               userConfigured: Bool) -> [String] {
        if let base {
            return normalizeBase(base).map {
                withLoopbackFallbacks([$0])
            } ?? []
        }
        return searchTargets(bases: bases,
                             userConfigured: userConfigured)
    }
    /// 正文 URL 变体:私网 host 改 127.0.0.1 同端口同路径
    /// 优先、原址兜底;公网/域名/已回环原样单址。
    static func commentURLVariants(_ urlString: String) -> [String] {
        let trimmed = urlString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = loopbackVariant(trimmed), v != trimmed else {
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return [v, trimmed]
    }

    static func baseURL() async -> String? { await bases().first }

    /// 返回 nil = 基址不可用；空数组 = 搜了没结果。两者面板文案不同，不许混。
    /// 多源按面板顺序逐个试（用户 API 死/空再试内置弹幕），首个非空结果为准。
    static func search(keyword: String) async -> [DanmakuAnime]? {
        let all = searchTargets(bases: await bases(),
                                userConfigured: !userBases().isEmpty)
        guard !all.isEmpty else { return nil }
        var anyValidResponse = false
        for base in all {
            var comps = URLComponents(string: "\(base)/api/v2/search/anime")
            // urlQueryAllowed 不编码 &/=，剧名含 & 会截断 keyword，必须走 queryItems
            comps?.queryItems = [URLQueryItem(name: "keyword", value: keyword)]
            guard let url = comps?.url,
            // 局域网/本机 danmu_api 搜索 8 秒足够；旧 15 秒在
            // 首个基址已死时逐变体放大「匹配中」长等
            let obj = await getJSON(url.absoluteString, timeout: 8),
            let arr = obj["animes"] as? [[String: Any]] else { continue }
            anyValidResponse = true
            lastUsedBase = base
            let hits = arr.compactMap { o -> DanmakuAnime? in
                // danmu_api 恒用 animeId 取集；bangumiId 另存不顶替
                // （监工 F2 串命名空间）。无 animeId 的条目取不了集，
                // 直接丢弃不拿 bangumiId 冒充。
                guard let id = safeInt(o["animeId"]),
                let t = o["animeTitle"] as? String else { return nil }
                return DanmakuAnime(animeId: id, title: t,
                episodeCount: safeInt(o["episodeCount"]),
                typeDescription: o["typeDescription"] as? String,
                base: base,
                bangumiId: safeInt(o["bangumiId"]))
            }
            if !hits.isEmpty { return Array(hits.prefix(100)) }
        }
        // 全部基址都连不上/回包形态错 = 搜索源不可用回 nil，
        // 不回 [] 冒充「搜了没结果」（面板文案与重试口径不同）
        return anyValidResponse ? [] : nil
    }

    /// 集列表先按集名里的集号对位（第X集/EPX），对不上再按索引；越界返回 nil，
    /// 不回退第 1 集（旧版越界播第 1 集弹幕，错集静默上屏）。
    /// 只查命中源：animeId 跨源不通用，逐源试同一 id 会取到别源同 id 的番（串台）。
    /// base 为 nil 仅旧版落盘记忆无源信息时兼容逐源试，新路径恒带 base。
    static func episodeCommentURL(animeId: Int, episode: Int, season: Int? = nil, base: String? = nil) async -> (url: String, episodeId: Int, episodeTitle: String, base: String)? {
        // 取集同搜索回环优先:旧版只查命中源原址,搜索靠回环
        // 命中后记住的是回环址还好,旧落盘记忆/手动选番存的
        // 局域网原址取集恒超时,弹幕取不到。带源只查该源的
        // 回环/原址对,不跨源试同 id 串台;回包带实际基址。
        let targets: [String]
        if base != nil {
            targets = episodeTargets(base: base, bases: [],
                                     userConfigured: true)
        } else {
            targets = episodeTargets(
                base: nil, bases: await bases(),
                userConfigured: !userBases().isEmpty)
        }
        for target in targets {
            if let hit = await episodeCommentURL(base: target, animeId: animeId, episode: episode, season: season) {
                lastUsedBase = target
                return hit
            }
        }
        return nil
    }

    private static func episodeCommentURL(base: String, animeId: Int, episode: Int, season: Int?) async -> (url: String, episodeId: Int, episodeTitle: String, base: String)? {
        guard let obj = await getJSON("\(base)/api/v2/bangumi/\(animeId)", timeout: 8),
        let bangumi = obj["bangumi"] as? [String: Any],
        let eps = bangumi["episodes"] as? [[String: Any]], !eps.isEmpty else { return nil }
        let titles = eps.map { ($0["episodeTitle"] as? String) ?? "" }
        let declared = eps.map { safeInt($0["episodeNumber"]) }
        guard let idx = DanmakuEpisodeMapping.pickIndex(
            titles: titles, declared: declared,
            episode: episode, season: season),
              let eid = safeInt(eps[idx]["episodeId"]) else { return nil }
        return ("\(base)/api/v2/comment/\(eid)?format=xml", eid, titles[idx], base)
    }

    /// 分段加载（R-55 getCommentsWithSegmentTime 口径）：长片按
    /// segmentTime 分段拉取，宿主拼分段 URL；服务端不支持分段参数时
    /// 回退整集 URL 由调用方整拉，不静默丢弹幕。
    static func segmentCommentURL(base: String, episodeId: Int,
                                  segmentTime: Double) -> String {
        let t = segmentTime.isFinite
            ? Int(min(max(segmentTime, 0), 604_800)) : 0
        // 分段正文同回环口径:私网基址改本机回环拼址,
        // 公网/域名原样(取正文 load 另有原址兜底变体链)。
        let effective = loopbackVariant(base) ?? base
        return "\(effective)/api/v2/comment/\(episodeId)?format=xml&segmentTime=\(t)"
    }
}

// MARK: - 演员相关作品来源判定（纯逻辑，Person.swift 调用）
//
// 放置说明：Person.swift 不在单测 target 闭包内（project.yml
// MerlinPlayerTests 只编 Models/Danmaku 等），纯逻辑暂置本文件
// 才有单测覆盖；迁 Models.swift 时整段原样搬走即可（同
// PersonNameMatch 先例），调用方与单测不改。
// 口径：点演员必须出该演员相关作品，优先模块 person 入口的
// 本源作品，其次模块站内搜索演员名的本源作品，TMDB 作品
// 只作资料补充并明示来源，永不冒充本源相关作品；只有简介/
// 没查到不算修好。
enum PersonRelatedWorks {
    enum Source: Equatable {
        case modulePerson   // 模块 person/personCredits 本源作品
        case moduleSearch   // 模块站内搜索演员名本源作品
        case tmdbSupplement // TMDB 资料补充（非本源）
        case none
    }
    static func source(personCreditsCount: Int,
                       searchCount: Int,
                       tmdbCount: Int) -> Source {
        if personCreditsCount > 0 { return .modulePerson }
        if searchCount > 0 { return .moduleSearch }
        if tmdbCount > 0 { return .tmdbSupplement }
        return .none
    }
    /// 名字变体（有序去重封顶 5）：原名→去空白→繁转简→简转繁
    /// →第 2/3 字互换（桃木乃香奈→桃乃木香奈：站方把日文名
    /// 字序写反的实况，只作搜索变体试探、不作身份断言，命中
    /// 时 UI 明示用了变体）。2 字名不互换（玫瑰换序无意义且
    /// 易误搜），非 CJK 名不互换。
    static func nameVariants(_ raw: String) -> [String] {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        var out: [String] = []
        func add(_ v: String) {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, !out.contains(t) { out.append(t) }
        }
        add(name)
        add(name.filter { !$0.isWhitespace })
        add(DanmakuTitle.converted(name, traditionalToSimplified: true))
        add(DanmakuTitle.converted(name, traditionalToSimplified: false))
        let chars = Array(name.filter { !$0.isWhitespace })
        if chars.count >= 3, chars[1] != chars[2],
           chars.allSatisfy({ $0.unicodeScalars.allSatisfy {
               $0.value > 0x2E7F } }) {
            var swapped = chars
            swapped.swapAt(1, 2)
            add(String(swapped))
        }
        return Array(out.prefix(5))
    }
    static func isExactName(_ a: String, _ b: String) -> Bool {
        let na = PersonNameMatch.normalize(a)
        return !na.isEmpty && na == PersonNameMatch.normalize(b)
    }
    /// 用了变体才给说明串（UI 明示，不静默换名搜）。
    static func variantNote(original: String, used: String) -> String? {
        isExactName(original, used)
            ? nil
            : "按名字变体「\(used)」搜索（原名「\(original)」）"
    }
    /// 站内搜索结果归一为相关作品：剔人物条目（作品段不混
    /// 人物卡、也防点回同一人物页死循环；人物条目下钻由
    /// 调用方先试 personCredits）、按 id 去重；条目带演职
    /// (peoples) 且有精确命中演员名（含变体）时只留命中集，
    /// 无演职信息时信站内搜索相关性整表保留（作品名通常
    /// 不含演员名，按标题含名过滤会把真作品全滤掉）。
    static func works(from items: [Item],
                      actorName: String,
                      preferCastMatched: Bool = true) -> [Item] {
        var seen = Set<String>()
        let deduped = items.filter { item in
            guard !item.isPersonItem else { return false }
            let key = item.id.isEmpty ? "title:" + item.title : item.id
            return seen.insert(key).inserted
        }
        let variants = nameVariants(actorName)
        let castMatched = deduped.filter { item in
            (item.peoples ?? []).contains { member in
                variants.contains { isExactName(member.name, $0) }
            }
        }
        // personCredits 下钻是权威作品表（preferCastMatched
        // =false）：只去重剔人物，不按演职子集裁剪误丢作品
        return Array((!preferCastMatched || castMatched.isEmpty
                      ? deduped : castMatched).prefix(60))
    }
}

// MARK: - 标题规范化 / 集号解析

enum DanmakuTitle {
    private static let cnDigits: [Character: Int] = [
    "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
    "六": 6, "七": 7, "八": 8, "九": 9, "十": 10,
    ]

    /// 搜索关键词（轻清洗）：去「· 集名」后缀、全角冒号副标题、括号注、
    /// 清晰度/语种词、集数尾巴；保留季标记与剧场版等形态词（强清洗在 normalized）。
    static func searchKeyword(_ raw: String) -> String {
        clean(raw, truncateColon: true)
    }

    /// 噪音/形态词只在词边界或尾部删：全局替换会误删剧名本体
    /// （先行者→者、高清世界→世界、剧场物语→物语，回归实锤）。
    /// 尾部贴字（庆余年国语版）与空格分隔（庆余年 国语版 4K）照删。
    private static func stripBoundaryWord(_ w: String, in s: String) -> String {
        let esc = NSRegularExpression.escapedPattern(for: w)
        let pat = "(^|\\s)\(esc)(?=\\s|$)|\(esc)\\s*$"
        return s.replacingOccurrences(of: pat, with: "$1 ",
                                      options: [.regularExpression, .caseInsensitive])
    }

    private static func clean(_ raw: String, truncateColon: Bool) -> String {
        // truncateColon=false 为全名模式：·/-/冒号都不截（副标题/季标记可能是本体）
        var s = raw
        if truncateColon {
            // 首段为空（「·剧名」「：剧名」）取首个非空段，
            // 旧版 first 为空串整名被截没、关键词变空搜不了
            func firstNonEmptySegment(_ sep: String, in text: String) -> String {
                text.components(separatedBy: sep)
                    .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? text
            }
            s = firstNonEmptySegment("·", in: s)
            s = firstNonEmptySegment(" - ", in: s)
            // 只截全角冒号/冒号带空格的副标题；Re:Zero 这类无空格冒号是剧名本体不截
            s = firstNonEmptySegment("：", in: s)
            s = firstNonEmptySegment(" : ", in: s)
            s = firstNonEmptySegment(": ", in: s)
        }
        for ch in ["《", "》", "「", "」", "『", "』"] {
            s = s.replacingOccurrences(of: ch, with: " ")
        }
        let bracketPairs: [(String, String)] = [("【", "】"), ("[", "]"), ("(", ")"), ("（", "）")]
        for pair in bracketPairs {
            // 只删开括号之后的首个闭括号段：闭括号在开括号之前
            // （错序标题）旧版整段误删或死循环风险，现跳过错序对
            while let a = s.range(of: pair.0),
                  let b = s.range(of: pair.1, range: a.upperBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        // 长词在前整词删，防删半截留残字（国语版→版、杜比视界→视界）
        let noise = ["杜比视界", "导演剪辑版", "未删减版", "无删减版", "国语版", "粤语版",
        "日语版", "韩语版", "英语版", "中字版", "高清版", "蓝光版", "修复版", "重制版",
        "加长版", "配音版", "内地版", "大陆版", "海外版", "国际版", "港版", "台版", "日版",
        "台配", "港配", "日配", "中配", "WEB-DL", "WEBDL", "BluRay", "BDRip", "REMUX",
        "HDTV", "x264", "x265", "HEVC", "10bit", "60帧",
        "4K", "2160P", "1080P", "720P", "480P", "蓝光", "超清", "高清", "原画",
        "国语", "粤语", "日语", "英语", "韩语", "双语", "中字", "字幕", "无删减", "未删减",
        "完整版", "HDR", "杜比", "简繁", "繁体", "简体", "内嵌", "外挂", "抢先", "先行"]
        for w in noise {
            s = stripBoundaryWord(w, in: s)
        }
        s = stripEpisodeTail(s)
        // 集尾手动直剥（run332/334）：CI 两轮报「某剧 第11集」未剥，
        // 而本地正则形态经字节核对无误、annotation 行号/Optional 形态
        // 与本地测试文件对不上。改不依赖任何正则引擎的确定性扫描：
        // 尾为 集/话/回 且其前为「第+数字/中文数字」整段剥掉，
        // 前缀为空（纯集名）不剥，防关键词变空。幂等无副作用。
        s = stripEpisodeTailManual(s)
        if let r = s.range(of: #"\s*(19|20)\d{2}\s*(年|版)?\s*$"#, options: .regularExpression),
           s[..<r.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty == false {
            s.removeSubrange(r)
        }
        let cleaned = s.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if !cleaned.isEmpty { return cleaned }
        // 清洗后为空（整名在括号内【斗破苍穹】/纯噪音词/纯集名）：
        // 回退原名去括号符号，关键词不许变空导致整轮无法匹配
        var fallback = raw
        for ch in ["《", "》", "「", "」", "『", "』", "【", "】",
                   "[", "]", "(", ")", "（", "）"] {
            fallback = fallback.replacingOccurrences(of: ch, with: " ")
        }
        return fallback.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 强清洗：完结/合集/年番/剧场版等形态尾巴。只用于比对与搜索变体，
    /// 不进首选关键词（剧场版与 TV 版可能是不同条目，首搜保留形态）。
    static func strongClean(_ s: String) -> String {
        var out = s
        let suffixes = ["已完结", "完结版", "全集版", "完结篇", "完结", "全集", "合集",
        "年番", "剧场版", "剧场", "特别篇", "番外篇", "番外", "总集篇", "真人版",
        "电影版", "动画版", "连载中", "更新中", "已更新", "独播", "首播", "热播",
        "上部", "下部", "上篇", "下篇", "前半", "后半"]
        for w in suffixes {
            out = stripBoundaryWord(w, in: out)
        }
        // OVA/SP 贴汉字时无词边界，尾锚定一并删；更新至容忍「第N集」
        for pat in [#"(?i)\b(OVA|OAD|SP)\b"#, #"(?i)(OVA|OAD|SP)\s*$"#,
                    #"更新至\s*第?\s*\d+\s*[集话]?"#, #"全\s*\d+\s*[集话]"#,
                    #"共\s*\d+\s*[集话]"#, #"\d+\s*[集话]全"#,
                    #"第[一二三四五六七八九十百千零\d]+部分"#, #"(?i)\bpart\s*\d+\b"#] {
            while let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    }

    /// 繁→简（比对双侧统一）/ 简→繁（搜索变体）。CFStringTransform 系统转换，不自备字表。
    static func converted(_ s: String, traditionalToSimplified: Bool) -> String {
        let m = NSMutableString(string: s)
        let name = traditionalToSimplified ? "Traditional-Simplified" : "Simplified-Traditional"
        CFStringTransform(m as CFMutableString, nil, name as CFString, false)
        return m as String
    }

    /// 搜索多候选（有序去重，封顶 10）：轻清洗 → 年份变体 → 强清洗 →
    /// 全名强清洗 → 去季 → 繁简转换 → 去季繁转简 → 全名。副标题/季标记可能是本体，
    /// 全名变体排前段保位，不再被调用方上限截掉。
    static func searchKeywords(_ raw: String) -> [String] {
        let base = searchKeyword(raw)
        let strong = strongClean(base)
        let full = clean(raw, truncateColon: false)
        let noSeason = stripSeason(strong)
        // 年份变体紧跟首选词：翻拍同名剧（悠长假期2026 港版 vs
        // 1996 日版）年份是唯一消歧信号，clean 剥掉后首搜只回
        // 旧版/双版同名时靠带年份变体把新版搜出来。空格/贴字
        // 两形都给（源标题年份写法不一，keyword 子串匹配各认一形）。
        var yearVariants: [String] = []
        if let year = yearHint(in: raw),
           base.contains(String(year)) == false {
            yearVariants = ["\(base) \(year)", "\(base)\(year)"]
        }
        var out: [String] = []
        for cand in [base] + yearVariants + [strong, strongClean(full), noSeason,
                     converted(strong, traditionalToSimplified: true),
                     converted(strong, traditionalToSimplified: false),
                     converted(noSeason, traditionalToSimplified: true),
                     full] {
            let c = cand.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if c.isEmpty == false, out.contains(c) == false { out.append(c) }
        }
        return Array(out.prefix(10))
    }

    /// 比对目标双轨：截断名 + 全名（冒号副标题/·后季标记可能是本体，
    /// 只认截断名会误命中第一季）。去空去重，精确/包含/相似度任一轨命中。
    static func normalizedTargets(_ raw: String) -> [String] {
        var out: [String] = []
        for t in [normalized(raw), normalizedFull(raw)]
        where t.isEmpty == false && out.contains(t) == false { out.append(t) }
        return out
    }

    private static func normalizedFull(_ raw: String) -> String {
        var s = strongClean(clean(raw, truncateColon: false)).lowercased()
        s = converted(s, traditionalToSimplified: true)
        if let season = seasonNumber(in: s) {
            s = stripSeason(s) + "s\(season)"
        }
        return String(s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E7F
        })
    }

    /// 比对用规范形：强清洗双侧同口径、繁简统一、小写去标点，季标记统一 sN。
    static func normalized(_ raw: String) -> String {
        var s = strongClean(searchKeyword(raw)).lowercased()
        s = converted(s, traditionalToSimplified: true)
        if let season = seasonNumber(in: s) {
            s = stripSeason(s) + "s\(season)"
        }
        return String(s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E7F
        })
    }

    /// 规范形相似度（bigram Dice，0...1）：无精确/包含时的兜底排序与自动选门槛。
    static func similarity(_ a: String, _ b: String) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        if a.contains(b) || b.contains(a) {
            return 0.85 + 0.15 * Double(min(a.count, b.count)) / Double(max(a.count, b.count))
        }
        func bigrams(_ s: String) -> Set<String> {
            let chars = Array(s)
            if chars.count < 2 { return [s] }
            var out = Set<String>()
            for i in 0..<(chars.count - 1) { out.insert(String(chars[i...(i + 1)])) }
            return out
        }
        let ba = bigrams(a), bb = bigrams(b)
        if ba.isEmpty || bb.isEmpty { return 0 }
        return 2.0 * Double(ba.intersection(bb).count) / Double(ba.count + bb.count)
    }

    /// 精确匹配双轨：候选标题也走截断名+全名双轨与目标双轨
    /// 求交。旧版候选只取截断名 normalized，候选带冒号副标题/
    /// ·季标记时与目标全名轨对不上、或截断后误撞第一季。
    static func isExactMatch(candidateTitle: String, targets: [String]) -> Bool {
        !Set(normalizedTargets(candidateTitle)).intersection(targets).isEmpty
    }

    /// 包含模糊匹配：双轨任一对包含，且长度门槛——短边至少
    /// 3 字、短长比至少 1/3。旧版无门槛，1~2 字短名被长标题
    /// 包含即自动选定上错番（如目标含「斗」字候选单命中）。
    static func isContainsMatch(candidateTitle: String, targets: [String]) -> Bool {
        for n in normalizedTargets(candidateTitle) {
            for t in targets where n != t {
                let short = min(n.count, t.count)
                let long = max(n.count, t.count)
                if short >= 3, Double(short) / Double(long) >= 1.0 / 3.0,
                   n.contains(t) || t.contains(n) {
                    return true
                }
            }
        }
        return false
    }

    /// 相似度模糊分：双轨两两取最高；任一轨短边 <3 字不计分
    /// （短名 bigram Dice 虚高，2 字名与无关长名也能过 0.80）。
    static func fuzzyScore(candidateTitle: String, targets: [String]) -> Double {
        var best = 0.0
        for n in normalizedTargets(candidateTitle) {
            for t in targets where min(n.count, t.count) >= 3 {
                best = max(best, similarity(n, t))
            }
        }
        return best
    }

    /// 年份提示：标题里的首个 19xx/20xx（悠长假期2026、悠长假期
    /// (1996) 两形都认）。clean/normalized 把年份剥掉只为搜得
    /// 到，消歧必须另留这一信号，否则翻拍同名剧精确判定双版
    /// 同名、自动选定只能列候选或误选旧版（真机识别不到）。
    static func yearHint(in s: String) -> Int? {
        guard let m = firstMatch(#"((?:19|20)\d{2})"#, in: s) else {
            return nil
        }
        return Int(m)
    }

    /// 候选年份与目标年份是否相容：任一侧无年份不否决（源标题
    /// 常不带年份），两侧都有且不等才判异版。
    static func yearCompatible(candidateTitle: String,
                               hint: Int?) -> Bool {
        guard let hint, let year = yearHint(in: candidateTitle) else {
            return true
        }
        return year == hint
    }

    static func seasonNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十百千零\d]+)季"#, in: s) {
            return cnNumber(m)
        }
        if let m = firstMatch(#"(?i)\bseason\s*0*(\d{1,2})\b"#, in: s) { return Int(m) }
        if let m = firstMatch(#"\b[Ss]0*(\d{1,2})(?![0-9])"#, in: s) { return Int(m) }
        return nil
    }

    /// 集名集号：第X集/EPX/E X/纯数字。标题末数字组猜集已废弃（年份/体积误取）。
    static func episodeNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十百千零\d]+)[集话回]"#, in: s) {
            return cnNumber(m)
        }
        if let m = firstMatch(#"(?i)\bS\d{1,2}E0*(\d{1,4})\b"#, in: s) { return Int(m) }
        if let m = firstMatch(#"(?i)\bEP?\s*0*(\d{1,4})\b"#, in: s) { return Int(m)}
        let t = s.trimmingCharacters(in:.whitespaces)
        if !t.isEmpty, t.allSatisfy({ $0.isNumber}) { return Int(t)}
        return nil
    }

    private static func stripEpisodeTail(_ s: String) -> String {
        var out = s
        // 更新至第N集须整段先删，防只删集尾留「更新至」；EP 前禁英文字母，
        // 防误吃英文词尾 e+年份（Subtitle 2024→Subtitl）
        for pat in [#"\s*更新至\s*第?\s*\d+\s*[集话]?\s*$"#,
        #"\s*第?\s*\d+\s*[-~至]\s*\d+\s*[集话]\s*$"#,
        #"\s*\d+\s*[集话]全\s*$"#,
        #"\s*第[一二三四五六七八九十百千零\d]+[集话回]\s*$"#,
        #"(?i)(?<![A-Za-z])\s*EP?\s*\d{1,4}\s*$"#] {
            if let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    /// 确定性集尾剥离（无正则）：「某剧 第11集」「某剧第11集」
    /// 「某剧 第十二集」→「某剧」；纯「第11集」前缀为空不剥。
    private static func stripEpisodeTailManual(_ s: String) -> String {
        var chars = Array(s)
        while let last = chars.last, last.isWhitespace { chars.removeLast() }
        guard let tail = chars.last, "集话回".contains(tail) else { return s }
        var i = chars.count - 2
        let digits: Set<Character> = Set("0123456789一二三四五六七八九十百千零")
        var sawDigit = false
        while i >= 0, digits.contains(chars[i]) { sawDigit = true; i -= 1 }
        guard sawDigit, i >= 0, chars[i] == "第" else { return s }
        let prefix = String(chars[..<i])
            .trimmingCharacters(in: .whitespaces)
        return prefix.isEmpty ? s : prefix
    }

    private static func stripSeason(_ s: String) -> String {
        var out = s
        for pat in [#"第[一二三四五六七八九十百千零\d]+季"#,
        #"(?i)\bseason\s*\d{1,2}\b"#,
        #"(?i)\bs\d{1,2}\b"#] {
            while let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    private static func firstMatch(_ pattern: String, in s: String) -> String? {
        guard let regex = RegexCache.regex(pattern) else { return nil}
        let ns = s as NSString
        guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
        m.numberOfRanges > 1 else { return nil}
        return ns.substring(with: m.range(at: 1))
    }

    private static func cnNumber(_ s: String) -> Int? {
        if let n = Int(s) { return n}
        // 十一/二十三/一百零五 的简化解析（季/集号够用）
        var total = 0, current = 0
        for ch in s {
            if let d = cnDigits[ch], d < 10 { current = d}
            else if ch == "十" { total += (current == 0 ? 1 : current) * 10; current = 0}
            else if ch == "百" { total += (current == 0 ? 1 : current) * 100; current = 0}
            else if ch == "千" { total += (current == 0 ? 1 : current) * 1000; current = 0}
            else if ch == "零" { current = 0}
            else { return nil}
        }
        let v = total + current
        return v > 0 ? v : nil
    }
}

/// 集数映射单源（danmu_api 与模块源共用）：声明集号/标题集号
/// 重复命中时按季消歧，不 first 盲取；索引兜底先剔第0集/特别篇/
/// 总集篇/番外等非正片，防集表首位特别篇把正片整体错位一集。
/// EP0 只对 EP0/特别篇，无对应回 nil，不钳第1集串正片弹幕。
enum DanmakuEpisodeMapping {
    static func isSpecial(title: String, declared: Int?) -> Bool {
        if declared == 0 { return true }
        if DanmakuTitle.episodeNumber(in: title) == 0 { return true }
        let t = title.lowercased()
        return ["特别篇", "特别集", "总集篇", "番外", "ova", "oad",
                "special", "sp集", "第0集", "第0话", "ep0"]
            .contains { t.contains($0) }
    }
    static func pickIndex(titles: [String], declared: [Int?],
                          episode: Int, season: Int?) -> Int? {
        guard !titles.isEmpty, episode >= 0 else { return nil }
        func declaredAt(_ i: Int) -> Int? {
            declared.indices.contains(i) ? declared[i] : nil
        }
        if episode == 0 {
            return titles.indices.first {
                isSpecial(title: titles[$0], declared: declaredAt($0))
            }
        }
        let matches = titles.indices.filter {
            !isSpecial(title: titles[$0], declared: declaredAt($0))
                && (declaredAt($0) == episode
                    || DanmakuTitle.episodeNumber(in: titles[$0]) == episode)
        }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            if let season {
                let seasoned = matches.filter {
                    DanmakuTitle.seasonNumber(in: titles[$0]) == season
                }
                if seasoned.count == 1 { return seasoned[0] }
                if !seasoned.isEmpty { return seasoned[0] }
            }
            // 无季信息且同集号重复（多季合并表）：按正片序位取
            // 第 episode 个正片位置附近的同号命中，避免恒取首季。
            let regular = titles.indices.filter {
                !isSpecial(title: titles[$0], declared: declaredAt($0))
            }
            if regular.indices.contains(episode - 1),
               matches.contains(regular[episode - 1]) {
                return regular[episode - 1]
            }
            return matches[0]
        }
        let regular = titles.indices.filter {
            !isSpecial(title: titles[$0], declared: declaredAt($0))
        }
        guard regular.indices.contains(episode - 1) else { return nil }
        return regular[episode - 1]
    }
}

// MARK: - 宿主控制器（状态/加载/匹配一份）

@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var items: [DanmakuItem] = [] {
        didSet { itemsVersion += 1 }
    }
    /// items 代次：overlay epoch 签名认它。旧签名只看
    /// count+首尾 id，同数同首尾换中间条目不触发 epoch、
    /// 屏上还是旧弹幕（overlay 签名碰撞）。
    private(set) var itemsVersion: Int = 0
    @Published private(set) var statusText = "未加载"
    @Published private(set) var sourceText = "无"
    @Published private(set) var isLoading = false
    @Published private(set) var candidates: [DanmakuAnime] = []
    @Published private(set) var matchedAnimeId: Int? = nil
    // 与 matchedAnimeId 成对：animeId 跨源不通用，面板勾选只认 id
    // 会把别源同 id 候选一并勾上（串台显示），勾选须 id+base 双对。
    @Published private(set) var matchedBase: String? = nil
    @Published var panelMessage: String? = nil
    @Published private(set) var searching = false
    @Published private(set) var searchResults: [DanmakuAnime] = []
    @Published private(set) var searchDone = false
    @Published private(set) var pickingAnimeId: String? = nil

    // 设置与旧 key 同源落盘，两页同状态；改一处两页生效
    @Published var isOn: Bool { didSet { UserDefaults.standard.set(isOn, forKey: "danmakuOn")}}
    @Published var fontSize: Double { didSet { UserDefaults.standard.set(fontSize, forKey: "danmakuSize")}}
    @Published var opacity: Double { didSet { UserDefaults.standard.set(opacity, forKey: "danmakuOpacity")}}
    @Published var filter: String { didSet { UserDefaults.standard.set(filter, forKey: "danmakuFilter")}}
    @Published var density: Int { didSet { UserDefaults.standard.set(density, forKey: "danmakuDensity")}} // 0低/1中/2高/3不限，上限见 densityCap（低10/中24/高48/不限80）
    @Published var speed: Double { didSet { UserDefaults.standard.set(speed, forKey: "danmakuSpeed")}}
    @Published var area: Int { didSet { UserDefaults.standard.set(area, forKey: "danmakuArea")}} // 0全屏/1上半/2上1/3
    @Published var fixedOn: Bool { didSet { UserDefaults.standard.set(fixedOn, forKey: "danmakuFixed")}}
    @Published var fixedToScroll: Bool { didSet { UserDefaults.standard.set(fixedToScroll, forKey: "danmakuFixedToScroll")}}
    @Published var delaySeconds: Double { didSet { UserDefaults.standard.set(delaySeconds, forKey: "danmakuDelay")}}
    @Published var laneMode: Int { didSet { UserDefaults.standard.set(laneMode, forKey: "danmakuLaneMode")}} // 0自动/1手动
    @Published var laneCountManual: Int { didSet { UserDefaults.standard.set(laneCountManual, forKey: "danmakuLaneCount")}}
    @Published var laneSpacing: Double { didSet { UserDefaults.standard.set(laneSpacing, forKey: "danmakuLaneSpacing")}}
    @Published var fontName: String { didSet { UserDefaults.standard.set(fontName, forKey: "danmakuFontName")}}
    @Published var bold: Bool { didSet { UserDefaults.standard.set(bold, forKey: "danmakuBold")}}
    @Published var preset: Int { didSet { UserDefaults.standard.set(preset, forKey: "danmakuPreset")}} // 0默认/1描边/2阴影
    @Published var strokeSize: Double { didSet { UserDefaults.standard.set(strokeSize, forKey: "danmakuStrokeSize")}}
    @Published var strokeColor: Int { didSet { UserDefaults.standard.set(strokeColor, forKey: "danmakuStrokeColor")}}
    @Published var shadowOffset: Double { didSet { UserDefaults.standard.set(shadowOffset, forKey: "danmakuShadowOffset")}}
    @Published var shadowSize: Double { didSet { UserDefaults.standard.set(shadowSize, forKey: "danmakuShadowSize")}}
    @Published var shadowColor: Int { didSet { UserDefaults.standard.set(shadowColor, forKey: "danmakuShadowColor")}}

    static let fontChoices: [(String, String)] = [
        ("", "系统"), ("PingFangSC-Regular", "苹方"), ("Heiti SC", "黑体"),
        ("Songti SC", "宋体"), ("Kaiti SC", "楷体"), ("Yuanti SC", "圆体"),
        ("Menlo", "Menlo"),
    ]
    static let colorChoices: [(String, Color)] = [
        ("黑", .black), ("白", .white), ("红", .red),
        ("蓝", .blue), ("绿", .green), ("黄", .yellow),
    ]
    func font(size: Double) -> Font {
        if fontName.isEmpty {
            return .system(size: size, weight: bold ? .bold : .medium)
        }
        return .custom(fontName, size: size).weight(bold ? .bold : .medium)
    }
    // Rex 观感默认（2026-12-21 用户定版）：只占顶部两行，
    // 右往左匀速慢流、不断档，低不透明不挡画面。固定弹幕
    // 默认转滚动，避免顶部/底部固定条铺到画面中下部。
    static let defaultOpacity = 0.35
    static let defaultFontSize = 15.5
    static let defaultSpeed = 0.75
    static let defaultLaneCount = 2
    static let defaultLaneSpacing = 4.0
    func resetDisplaySettings() {
        fontSize = Self.defaultFontSize; opacity = Self.defaultOpacity
        density = 1; speed = Self.defaultSpeed; area = 2
        fixedOn = true; fixedToScroll = true; delaySeconds = 0
        laneMode = 1; laneCountManual = Self.defaultLaneCount; laneSpacing = Self.defaultLaneSpacing
        fontName = ""; bold = true; preset = 0
        strokeSize = 1; strokeColor = 0
        shadowOffset = 1; shadowSize = 2; shadowColor = 0
    }

    private(set) var queryTitle = ""
    private var episodeIndex = 0
    private var seasonNumber: Int? = nil
    private var isLive = false
    private var providedURL: String? = nil
    private var lastKey = ""
    private var generation = 0
    private var searchGeneration = 0 // 手动搜索独立代次：连搜/切集/导入/选番后旧结果不得回写
    private var manualAnimeId: Int? = nil // 本会话手动选番，切集沿用换集
    private var manualBase: String? = nil // 手动选番命中源，与 manualAnimeId 成对，防跨源串台
    private var manualModuleAnime: DanmakuAnime? = nil // 模块源手动选番，切集沿用

    /// 旧默认→Rex 默认一次性迁移（版本键 danmakuDefaultsVersion）：
    /// v1~v4 只迁「无 key」或「存值恰为旧默认」者，用户改过的
    /// 存值保留；恰为旧默认者与「手动设回旧默认」不可区分，
    /// 按未改过处理（已知边界）。**v5 例外**：Rex 两行慢流
    /// 定版整组强制覆盖（字号/不透明/速度/密度/区域/固定转
    /// 滚动/行数/行距），不看存值是否改过——旧五行高不透明
    /// 观感已被真机否掉，保留改过的值等于没迁。版本键先行
    /// 落盘防重复迁移：迁完用户再改回旧值也不会被二次覆盖。
    /// v6 只补 v5 漏项 fixedOn（见下），不重刷 v5 整组，
    /// v5 后用户已调的值保留。
    private static func migrateDefaultsOnce(_ d: UserDefaults) {
        let version = d.object(forKey: "danmakuDefaultsVersion") as? Int ?? 0
        guard version < 6 else { return }
        d.set(6, forKey: "danmakuDefaultsVersion")
        func migrateDouble(_ key: String, old: Double, new: Double) {
            guard let v = d.object(forKey: key) as? Double else {
                d.set(new, forKey: key); return
            }
            if abs(v - old) < 0.001 { d.set(new, forKey: key) }
        }
        if version < 1 {
            migrateDouble("danmakuSize", old: 14, new: defaultFontSize)
            migrateDouble("danmakuOpacity", old: 0.85, new: defaultOpacity)
            migrateDouble("danmakuSpeed", old: 0.8, new: defaultSpeed)
            if (d.object(forKey: "danmakuBold") as? Bool ?? false) == false {
                d.set(true, forKey: "danmakuBold")
            }
            // 行数成对迁：已手动选行数（laneMode=1）或改过行数者整对保留
            let oldMode = d.object(forKey: "danmakuLaneMode") as? Int ?? 0
            let oldCount = d.object(forKey: "danmakuLaneCount") as? Int ?? 12
            if oldMode == 0, oldCount == 12 {
                d.set(1, forKey: "danmakuLaneMode")
                d.set(defaultLaneCount, forKey: "danmakuLaneCount")
            }
        }
        // v2：行距 4→5 靠齐 Rex；已改过行距（非 4）者保留
        if version < 2 { migrateDouble("danmakuLaneSpacing", old: 4, new: 5) }
        // v3 预览观感调校:恰为旧默认(字号18/行距5)者迁新默认,改过者保留
        if version < 3 {
            migrateDouble("danmakuSize", old: 18, new: defaultFontSize)
            migrateDouble("danmakuLaneSpacing", old: 5, new: 8)
        }
        // v4 紧凑档:B档行距8太稀,恰为8者迁5.5,改过者保留
        if version < 4 { migrateDouble("danmakuLaneSpacing", old: 8, new: 5.5) }
        // v5 Rex 两行慢流定版：旧五行满屏/高不透明正是用户
        // 真机否掉的观感，一次性整组切到顶部两行、低不透明、
        // 慢速、上1/3、固定转滚动。此后用户再改不被覆盖。
        if version < 5 {
            d.set(defaultFontSize, forKey: "danmakuSize")
            d.set(defaultOpacity, forKey: "danmakuOpacity")
            d.set(defaultSpeed, forKey: "danmakuSpeed")
            d.set(1, forKey: "danmakuDensity")
            d.set(2, forKey: "danmakuArea")
            d.set(true, forKey: "danmakuFixedToScroll")
            d.set(1, forKey: "danmakuLaneMode")
            d.set(defaultLaneCount, forKey: "danmakuLaneCount")
            d.set(defaultLaneSpacing, forKey: "danmakuLaneSpacing")
        }
        // v6：v5 整组漏了 fixedOn。fixedOn=false 时 mode4/5
        // 固定条在 epoch/增量两路整类丢弃（isFixedMode 守卫），
        // fixedToScroll=true 也救不回——固定占比高的源只剩
        // 滚动条稀疏入场。resetDisplaySettings 本就 fixedOn=
        // true+转滚动成对，迁移补齐成对口径；此后用户再关
        // 不被覆盖（版本键已落 6）。
        if version < 6 {
            d.set(true, forKey: "danmakuFixed")
        }
    }

    /// init 钳制（防 trap）：落盘/备份导入的脏值（inf/nan/超大）
    /// 直接进 @Published 会在面板 Int(fontSize) 等处 trap，或
    /// speed=inf 让 velocity=inf 整屏弹幕消失。全部钳到面板
    /// 滑杆合法域，非有限回默认值。
    /// nonisolated：纯计算不碰实例状态。类为 @MainActor，
    /// 不标则 Tests 非隔离同步调用在 Swift 6 下编译错误
    /// （call to main actor-isolated static method）。
    nonisolated static func clampedSetting(_ v: Double?, range: ClosedRange<Double>,
                               fallback: Double) -> Double {
        guard let v, v.isFinite else { return fallback }
        return min(max(v, range.lowerBound), range.upperBound)
    }
    nonisolated static func clampedSetting(_ v: Int?, range: ClosedRange<Int>,
                               fallback: Int) -> Int {
        guard let v else { return fallback }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    init() {
        let d = UserDefaults.standard
        Self.migrateDefaultsOnce(d)
        func dbl(_ key: String) -> Double? { d.object(forKey: key) as? Double }
        func int(_ key: String) -> Int? {
            // NSNumber 超 Int 范围时 as? Int 回 nil 走默认，不裸转
            guard let n = d.object(forKey: key) as? NSNumber,
                  n.doubleValue.isFinite,
                  n.doubleValue >= -9223372036854775808.0,
                  n.doubleValue < 9223372036854775808.0 else { return nil }
            return Int(n.doubleValue)
        }
        isOn = d.object(forKey: "danmakuOn") as? Bool ?? true
        fontSize = Self.clampedSetting(dbl("danmakuSize"), range: 10...24,
                                       fallback: Self.defaultFontSize)
        opacity = Self.clampedSetting(dbl("danmakuOpacity"), range: 0.15...1,
                                      fallback: Self.defaultOpacity)
        filter = d.string(forKey: "danmakuFilter") ?? ""
        density = Self.clampedSetting(int("danmakuDensity"), range: 0...3, fallback: 1)
        speed = Self.clampedSetting(dbl("danmakuSpeed"), range: 0.5...2,
                                    fallback: Self.defaultSpeed)
        area = Self.clampedSetting(int("danmakuArea"), range: 0...2, fallback: 2)
        fixedOn = d.object(forKey: "danmakuFixed") as? Bool ?? true
        fixedToScroll = d.object(forKey: "danmakuFixedToScroll") as? Bool ?? true
        delaySeconds = Self.clampedSetting(dbl("danmakuDelay"), range: -10...10,
                                           fallback: 0)
        laneMode = Self.clampedSetting(int("danmakuLaneMode"), range: 0...1, fallback: 1)
        laneCountManual = Self.clampedSetting(int("danmakuLaneCount"), range: 1...20,
                                              fallback: Self.defaultLaneCount)
        laneSpacing = Self.clampedSetting(dbl("danmakuLaneSpacing"), range: 0...20,
                                          fallback: Self.defaultLaneSpacing)
        fontName = d.string(forKey: "danmakuFontName") ?? ""
        bold = d.object(forKey: "danmakuBold") as? Bool ?? true // 默认粗体开（Rex 口径）
        preset = Self.clampedSetting(int("danmakuPreset"), range: 0...2, fallback: 0)
        strokeSize = Self.clampedSetting(dbl("danmakuStrokeSize"), range: 0...4,
                                         fallback: 1)
        strokeColor = Self.clampedSetting(int("danmakuStrokeColor"), range: 0...5,
                                          fallback: 0)
        shadowOffset = Self.clampedSetting(dbl("danmakuShadowOffset"), range: 0...6,
                                           fallback: 1)
        shadowSize = Self.clampedSetting(dbl("danmakuShadowSize"), range: 0...8,
                                         fallback: 2)
        shadowColor = Self.clampedSetting(int("danmakuShadowColor"), range: 0...5,
                                          fallback: 0)
    }

    var episodeNumber: Int { episodeIndex + 1}
    var densityCap: Int { [10, 24, 48, 80][min(max(density, 0), 3)]} // 1.1.22 中=24 铺满上半屏（旧14只占顶部约4行）；不限硬上限80防卡顿。只改档位标定，不动用户已存档位/字号
    var areaFraction: Double { [1.0, 0.5, 0.34][min(max(area, 0), 2)]}

    /// 进页/切集调用。切内核不调（同 key 直接返回，不重下不丢手动导入）。
    func prepare(title: String, episodeIndex: Int, isLive: Bool, providedURL: String?,
                 identity: String = "", season: Int? = nil) {
        // identity 带模块/剧/线路/集唯一键：同名同集号的不同剧不得共用 lastKey 串弹幕
        let key = "\(identity)|\(title)|\(episodeIndex)|\(season ?? -1)|\(isLive)|\(providedURL ?? "")"
        guard key != lastKey else { return}
        lastKey = key
        // P1-播5 手动选番只属于选番时那部剧：换剧（规范化剧名变）清掉，
        // 否则 B 剧 loadChain 优先拿 A 剧 manualAnimeId 串弹幕。
        // 不用 identity 判换剧：两宿主 identity 都含集号（App progressKey 含
        // episode、Views2 拼 curEp），切集必变，拿它清会误杀切集沿用。
        // 同名异版靠年份分（悠长假期2026/1996），与 memoryKey 同口径。
        if manualAnimeId != nil || manualModuleAnime != nil,
           DanmakuTitle.normalized(title) != DanmakuTitle.normalized(queryTitle)
            || DanmakuTitle.yearHint(in: title)
                != DanmakuTitle.yearHint(in: queryTitle) {
            manualAnimeId = nil
            manualBase = nil
            manualModuleAnime = nil
        }
        queryTitle = title
        // EP0 宿主传 -1：保留第0集口径只对特别篇，
        // 不钳第1集串正片弹幕（映射层无对应明示无弹幕）。
        self.episodeIndex = max(episodeIndex, -1)
        self.seasonNumber = season ?? DanmakuTitle.seasonNumber(in: title)
        self.isLive = isLive
        self.providedURL = providedURL
        startLoad(skipProvided: false)
    }

    /// 面板「重新匹配」：清记忆与手动选番，跳过自带源重走搜索。
    func rematch() {
        DanmakuSearch.resetBasesCache() // 显式重试不吃负缓存，立即重探基址
        UserDefaults.standard.removeObject(forKey: memoryKey)
        UserDefaults.standard.removeObject(forKey: memoryKey + ".base")
        UserDefaults.standard.removeObject(forKey: moduleMemoryKey)
        manualAnimeId = nil
        manualBase = nil
        manualModuleAnime = nil
        matchedAnimeId = nil
        matchedBase = nil
        startLoad(skipProvided: true)
    }

    func importURL(_ s: String) {
        let u = s.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !u.isEmpty else { return}
        generation += 1
        invalidateSearch(clearResults: false) // 导入后旧搜索不得覆盖导入状态
        let gen = generation
        isLoading = true
        panelMessage = nil
        Task {
            let loaded = await DanmakuLoader.load(urlString: u)
            guard gen == generation else { return}
            isLoading = false
            if loaded.isEmpty {
                panelMessage = "导入失败：地址拉不到或格式不对（须 XML/JSON 弹幕）"
            } else {
                items = loaded
                isOn = true
                sourceText = "手动导入"
                statusText = "已导入 \(loaded.count) 条"
                candidates = []
                // 在屏已是导入弹幕，旧匹配勾选须清，不冒充当前来源
                matchedAnimeId = nil
                matchedBase = nil
            }
        }
    }

    /// 作废进行中的手动搜索（切集/重新匹配/导入/选番时调用）：
    /// 旧 Task 回来时 gen 对不上直接丢弃，这里同步清 searching 防面板卡「搜索中」。
    private func invalidateSearch(clearResults: Bool) {
        searchGeneration += 1
        searching = false
        if clearResults {
            searchResults = []
            searchDone = false
        }
    }

    /// 取消手动搜索：作废代次立即解除 searching，慢源迟到回包丢弃。
    func cancelSearch() {
        guard searching else { return }
        invalidateSearch(clearResults: false)
        searchDone = true
        panelMessage = "已取消搜索"
    }

    func search(keyword: String) {
        let kw = keyword.trimmingCharacters(in:.whitespaces)
        guard !kw.isEmpty else {
            panelMessage = "先填剧名再搜索"
            return
        }
        DanmakuSearch.resetBasesCache() // 手动搜索同 rematch 口径，不吃负缓存
        searchGeneration += 1
        let gen = searchGeneration
        searching = true
        searchDone = false
        searchResults = []
        panelMessage = nil
        Task {
            let deadline = Date().addingTimeInterval(15)
            var variants = [kw]
            for v in DanmakuTitle.searchKeywords(kw) where variants.contains(v) == false {
                variants.append(v)
            }
            var results: [DanmakuAnime]? = nil
            var seen = Set<String>()
            // 早停+增量回写：任一变体有结果立即上屏并停，
            // 不等全变体跑完（旧版搜到也串行跑满9变体，
            // 模块源慢时按钮恒 disabled 观感点不动）。
            // 总封顶15秒，单变体两源并行各等较大者。
            for v in variants {
                if Date() >= deadline { break }
                async let apiTask = DanmakuSearch.search(keyword: v)
                async let moduleTask = ModuleDanmuSource.search(
                    keyword: v, seriesName: kw)
                let apiHits = await apiTask
                let moduleHits = await moduleTask?
                    .map { DanmakuAnime.fromModule($0) }
                guard gen == searchGeneration else { return }
                if apiHits == nil, moduleHits == nil { break }
                if results == nil { results = [] }
                for hit in (apiHits ?? []) + (moduleHits ?? [])
                where seen.insert(hit.id).inserted {
                    results?.append(hit)
                }
                if let results, !results.isEmpty {
                    searchResults = results
                    break
                }
            }
            guard gen == searchGeneration else { return }
            searching = false
            searchDone = true
            if let results {
                searchResults = results
                if results.isEmpty {
                    panelMessage = Date() >= deadline
                        ? "搜索超时，换个剧名或重试" : "没搜到，换个剧名试试"
                }
            } else {
                searchResults = []
                panelMessage = "弹幕搜索源不可用（\(DanmakuSearch.lastSourceDescription)），可用导入地址"
            }
        }
    }

    /// 手动选番：记住（本会话切集沿用 + 按剧名落盘），立即取当前集。
    func pick(_ anime: DanmakuAnime) {
        // 跨源互斥（监工片②三轮 F1）：会话手动选择只留一路，
        // 选模块源清 API 手动 id/base、选 API 源清模块手动番，
        // 否则旧路在 loadChain 仍优先/兜底串台
        if anime.moduleId != nil {
            manualAnimeId = nil
            manualBase = nil
            manualModuleAnime = anime
        } else {
            manualAnimeId = anime.animeId
            manualBase = anime.base
            manualModuleAnime = nil
        }
        remember(anime)
        generation += 1
        invalidateSearch(clearResults: false) // 选番后旧搜索不得覆盖取集状态，列表保留
        let gen = generation
        isLoading = true
        pickingAnimeId = anime.id
        panelMessage = "正在取《\(anime.title)》第 \(episodeNumber) 集弹幕…"
        Task {
            let ok = await loadFromAnime(anime, gen: gen, manual: true)
            if gen == generation {
                isLoading = false
                pickingAnimeId = nil
                if ok { panelMessage = nil }
                else { panelMessage = "《\(anime.title)》第 \(episodeNumber) 集弹幕取不到（集数越界或为空）"}
            }
        }
    }

    // 记忆键带年份：normalized 剥年份，双版同名剧（悠长假期
    // 2026/1996）不带年份会共用记忆、旧版选番串到新版直取
    private var memoryKey: String {
        "danmakuMatch." + DanmakuTitle.normalized(queryTitle)
            + (DanmakuTitle.yearHint(in: queryTitle)
               .map { "|\($0)" } ?? "")
    }
    private var moduleMemoryKey: String {
        "danmakuMatchModule." + DanmakuTitle.normalized(queryTitle)
            + (DanmakuTitle.yearHint(in: queryTitle)
               .map { "|\($0)" } ?? "")
    }
    private func rememberedModuleAnime() -> DanmakuAnime? {
        guard let raw = UserDefaults.standard
            .string(forKey: moduleMemoryKey) else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 2)
            .map(String.init)
        guard parts.count == 3 else { return nil }
        return DanmakuAnime(
            animeId: 0, title: parts[2],
            base: "module:\(parts[0])",
            moduleId: parts[0], moduleAnimeId: parts[1])
    }

    /// animeId 与命中源成对落盘：只存 id 切集/重进会拿别源同 id 串台。
    /// 两路记忆互斥（监工片②三轮 F1，同 rematch 清三键口径）：
    /// 记模块源清 API 记忆键+base、记 API 源清模块记忆键，
    /// 改选后旧源记忆不得在 loadChain 优先复活。
    private func remember(_ anime: DanmakuAnime) {
        if let moduleId = anime.moduleId,
           let moduleAnimeId = anime.moduleAnimeId {
            UserDefaults.standard.removeObject(forKey: memoryKey)
            UserDefaults.standard.removeObject(
                forKey: memoryKey + ".base")
            UserDefaults.standard.set(
                "\(moduleId)|\(moduleAnimeId)|\(anime.title)",
                forKey: moduleMemoryKey)
            return
        }
        UserDefaults.standard.removeObject(forKey: moduleMemoryKey)
        UserDefaults.standard.set(anime.animeId, forKey: memoryKey)
        if let base = anime.base {
            UserDefaults.standard.set(base, forKey: memoryKey + ".base")
        } else {
            UserDefaults.standard.removeObject(forKey: memoryKey + ".base")
        }
    }

    private func startLoad(skipProvided: Bool) {
        generation += 1
        invalidateSearch(clearResults: true) // 切集/重新匹配：旧手动搜索结果作废
        let gen = generation
        items = []
        candidates = []
        matchedAnimeId = nil
        matchedBase = nil
        panelMessage = nil
        if isLive {
            isLoading = false
            sourceText = "无"
            statusText = "直播无弹幕"
            return
        }
        isLoading = true
        statusText = "弹幕匹配中…"
        sourceText = "匹配中"
        Task { await loadChain(gen: gen, skipProvided: skipProvided)}
    }

    private func loadChain(gen: Int, skipProvided: Bool) async {
        defer { if gen == generation { isLoading = false}}
        // 1) 源自带最高优先；自带为空不死等，落自动匹配（旧版恒 0 条主因之一）
        if !skipProvided, let u = providedURL, !u.isEmpty {
            // 自带源只给 8 秒：挂死的自带 URL 旧版堵满 15 秒
            // 才落自动匹配，面板整段「匹配中 0 条」
            let loaded = await DanmakuLoader.load(urlString: u, timeout: 8)
            guard gen == generation else { return}
            if !loaded.isEmpty {
                items = loaded
                sourceText = "模块自带"
                statusText = "自带弹幕 \(loaded.count) 条"
                return
            }
            statusText = "自带弹幕为空，自动匹配中…"
        }
        // 2) 记住的番（手动纠正过）直取集：模块源记忆优先
        // （手动选过模块番，切集沿用三段取集）。互斥守卫
        // （F1）：本会话已手动选 API 源时不读旧模块记忆、
        // 已选模块源时不读旧 API 记忆（旧版双键并存残留
        // 也不串台，remember 落盘时已清另一路）
        if let moduleAnime = manualModuleAnime
            ?? (manualAnimeId == nil
                ? rememberedModuleAnime() : nil) {
            if await loadFromAnime(moduleAnime, gen: gen,
                                   manual: manualModuleAnime != nil) {
                return
            }
            guard gen == generation else { return }
        }
        let remembered = manualModuleAnime != nil ? nil
            : (manualAnimeId
               ?? (UserDefaults.standard
                   .object(forKey: memoryKey) as? Int))
        if let animeId = remembered {
            let rememberedBase = manualAnimeId != nil ? manualBase
            : UserDefaults.standard.string(forKey: memoryKey + ".base")
            let stub = DanmakuAnime(animeId: animeId, title: DanmakuTitle.searchKeyword(queryTitle),
            base: rememberedBase)
            if await loadFromAnime(stub, gen: gen, manual: manualAnimeId != nil) { return}
            guard gen == generation else { return}
            // 记住的取不到（集越界等）落搜索，不静默
        }
        // 3) 搜索多候选：轻清洗→强清洗→全名强清洗→去季→繁简→全名逐个回退，
        // 合并去重后判精确；无精确走包含/相似度兜底，模糊多候选列面板不上错番
        let variants = DanmakuTitle.searchKeywords(queryTitle)
        guard let keyword = variants.first else {
            statusText = "剧名为空，无法匹配"
            sourceText = "无"
            return
        }
        let targets = DanmakuTitle.normalizedTargets(queryTitle)
        // 年份消歧（悠长假期2026）：normalized 剥年份后双版同名，
        // 早停/自动选定都须认年份，只搜到异版不早停、继续年份变体
        let yearHint = DanmakuTitle.yearHint(in: queryTitle)
        var results: [DanmakuAnime] = []
        var seenKeys = Set<String>()
        var searchedAny = false
        for variant in variants.prefix(10) {
            // danmu_api 与模块弹幕源并列合并候选（片②-2）：
            // 一源不可用不堵另一源，两源皆无才报无搜索源。
            // 两源并行同手动搜索口径（串行逐变体是匹配长等
            // 放大器）；基址探测失败另有负缓存折叠重复探测。
            async let apiTask = DanmakuSearch.search(keyword: variant)
            async let moduleTask = ModuleDanmuSource.search(
                keyword: variant, seriesName: queryTitle)
            let apiHits = await apiTask
            let moduleHits = await moduleTask?
                .map { DanmakuAnime.fromModule($0) }
            guard apiHits != nil || moduleHits != nil else {
                if searchedAny == false {
                    guard gen == generation else { return }
                    statusText = "无弹幕搜索源（\(DanmakuSearch.lastSourceDescription)；无已装弹幕模块）"
                    sourceText = "无"
                    return
                }
                break
            }
            searchedAny = true
            for hit in (apiHits ?? []) + (moduleHits ?? []) {
                let key = hit.id
                if seenKeys.contains(key) == false {
                    seenKeys.insert(key)
                    results.append(hit)
                }
            }
            guard gen == generation else { return }
            if results.contains(where: {
                DanmakuTitle.isExactMatch(candidateTitle: $0.title, targets: targets)
                    && DanmakuTitle.yearCompatible(
                        candidateTitle: $0.title, hint: yearHint)
            }) { break }
            // 30 条只在已有包含命中时早停，防噪音结果挡住后续干净变体
            if results.count >= 30, results.contains(where: {
                DanmakuTitle.isContainsMatch(candidateTitle: $0.title, targets: targets)
            }) { break }
        }
        guard gen == generation else { return }
        if results.isEmpty {
            statusText = "未匹配到《\(keyword)》"
            sourceText = "无"
            return
        }
        // 自动选定取集失败（集越界/为空）不死等：候选列面板点选。
        // 旧版三路都直接 return、candidates 为空，点「重新匹配」
        // 只会重复同一失败，用户无路可选别番。
        func offerCandidates(_ list: [DanmakuAnime]) {
            guard gen == self.generation else { return }
            self.candidates = Array(list.prefix(10))
            self.statusText = "自动匹配集弹幕取不到，点选候选"
            self.sourceText = "待选番"
        }
        let allExact = results.filter {
            DanmakuTitle.isExactMatch(candidateTitle: $0.title, targets: targets)
        }
        // 年份命中优先于无年份候选；只剩异版同名不自动选旧版
        // 弹幕上屏，列候选点选（源里确无新版时用户可手动选）
        let yearExact = allExact.filter {
            DanmakuTitle.yearHint(in: $0.title) == yearHint
        }
        let exact = yearHint != nil && yearExact.isEmpty == false
            ? yearExact
            : allExact.filter {
                DanmakuTitle.yearCompatible(
                    candidateTitle: $0.title, hint: yearHint)
            }
        if exact.isEmpty, allExact.isEmpty == false {
            candidates = allExact
            statusText = "同名候选年份不符，点选匹配"
            sourceText = "待选番"
            return
        }
        if exact.count == 1 {
            if await loadFromAnime(exact[0], gen: gen, manual: false) {
                remember(exact[0])
            } else {
                offerCandidates([exact[0]] + results.filter {
                    $0.id != exact[0].id
                })
            }
            return
        }
        if exact.count > 1 {
            candidates = exact
            statusText = "多个同名候选，点选匹配"
            sourceText = "待选番"
            return
        }
        let contains = results.filter {
            DanmakuTitle.isContainsMatch(candidateTitle: $0.title, targets: targets)
                && DanmakuTitle.yearCompatible(
                    candidateTitle: $0.title, hint: yearHint)
        }
        if contains.count == 1,
        (contains[0].episodeCount ?? Int.max) >= episodeNumber {
            // 模糊匹配不落盘：包含命中可能是错番，remember 后
            // 每集直取错番且不再搜索纠正；只精确/手动才落盘
            if await loadFromAnime(contains[0], gen: gen, manual: false) {
            } else {
                offerCandidates([contains[0]] + results.filter {
                    $0.id != contains[0].id
                })
            }
            return
        }
        // 相似度兜底：最佳 >= 0.80 且明显领先第二名、集数够才自动选
        let scored = results
            .map { anime in
                (anime: anime,
                 score: DanmakuTitle.fuzzyScore(candidateTitle: anime.title,
                                                targets: targets))
            }
            .sorted { $0.score > $1.score }
        if let best = scored.first, best.score >= 0.80,
           DanmakuTitle.yearCompatible(
               candidateTitle: best.anime.title, hint: yearHint),
           scored.count == 1 || scored[1].score < best.score - 0.08,
           (best.anime.episodeCount ?? Int.max) >= episodeNumber {
            // 相似度模糊同样不落盘（同包含路口径）
            if await loadFromAnime(best.anime, gen: gen, manual: false) {
            } else {
                offerCandidates(scored.map { $0.anime })
            }
            return
        }
        candidates = Array(scored.prefix(10).map { $0.anime })
        statusText = "未精确匹配，点选候选"
        sourceText = "待选番"
    }

    private func loadFromAnime(_ anime: DanmakuAnime, gen: Int, manual: Bool) async -> Bool {
        // 模块源：searchDanmu 已选番，getDetail 选集→
        // getComments/分段转 DanmakuItem（片②-2）
        if let moduleId = anime.moduleId,
           let moduleAnimeId = anime.moduleAnimeId {
            let loadedResult = await ModuleDanmuSource.loadItems(
                moduleId: moduleId, animeId: moduleAnimeId,
                episode: episodeNumber, season: seasonNumber,
                seriesName: queryTitle)
            let loaded = loadedResult.items
            guard gen == generation else { return false }
            guard !loaded.isEmpty else {
                statusText = "《\(anime.title)》第 \(episodeNumber) 集模块弹幕为空"
                sourceText = "无"
                return false
            }
            items = loaded
            matchedAnimeId = anime.animeId
            matchedBase = anime.base
            candidates = []
            sourceText = "模块弹幕\(anime.moduleName.map { " \($0)" } ?? "")"
            statusText = "已匹配《\(anime.title)》第 \(episodeNumber) 集（源集名：\(loadedResult.episodeTitle)）· \(loaded.count) 条"
            return true
        }
        guard let hit = await DanmakuSearch.episodeCommentURL(animeId: anime.animeId,
        episode: episodeNumber, season: seasonNumber, base: anime.base) else {
            if gen == generation {
                statusText = "《\(anime.title)》无第 \(episodeNumber) 集弹幕"
                sourceText = "无"
            }
            return false
        }
        let loaded = await DanmakuLoader.load(urlString: hit.url)
        guard gen == generation else { return false}
        guard !loaded.isEmpty else {
            statusText = "《\(anime.title)》第 \(episodeNumber) 集弹幕为空"
            sourceText = "无"
            return false
        }
        items = loaded
        matchedAnimeId = anime.animeId
        matchedBase = anime.base
        candidates = []
        // 面板明示实际用的基址(回环成功显127.0.0.1址,
        // 不拿下发局域网原址冒充,便于真机核回环是否生效)
        sourceText = (manual ? "手动匹配" : "自动匹配")
            + " · \(hit.base)"
        statusText = "已匹配《\(anime.title)》第 \(episodeNumber) 集（源集名：\(hit.episodeTitle)）· \(loaded.count) 条"
        return true
    }
}

// MARK: - 渲染（宿主 overlay 一份）

struct DanmakuOverlay: View {
    @ObservedObject var controller: DanmakuController
    let currentTime: Double
    var isPlaying: Bool = true
    // 宿主真实倍速直传（0=未传）：effectiveRate 直传优先，宿主增量
    // 估算（rateEstimate）只作未传时的兜底，不再是主路径。
    var playbackRate: Double = 0
    @Environment(\.scenePhase) private var scenePhase
    // 宿主时钟整秒回调只是校时样本，渲染走连续时钟（见 interpolatedTime）；
    // seek 由宿主增量判别硬重置，缓冲大误差慢吸收不回跳。
    @State private var anchorTime: Double = 0
    // 连续时钟（抽搐真修）：宿主整秒回调只是校时样本，渲染位置必须是
    // 墙钟的连续函数——旧版校时把锚点瞬间跳 30% 误差（每秒一次位置阶跃，
    // 右侧进屏处最显眼）、插值恒按 1 倍速（倍速播放每秒硬重置/阶跃）、
    // 1.6 秒硬封顶冻结后跳。现：误差以
    // pendingErr 二阶连续修正吸收（位置/速度跨tick连续），软封顶渐慢不冻跳。
    // 倍速取 effectiveRate（宿主直传优先、估算兜底），非恒 1 倍速。
    @State private var rateEstimate: Double = 1
    @State private var pendingErr: Double = 0
    // 校时修正的起始速度（渲染位置/墙钟秒）：重锚时取 tick 前总速度
    // 偏差作新修正的初速，速度跨 tick 真连续（见 interpolatedTime）。
    @State private var correctionVel0: Double = 0
    // ResolvedText 缓存：每帧新建 Text+排版是卡顿大头，同一条只解析一次
    private struct TextKey: Hashable {
        // id 哈希代替全文字符串哈希：每帧每条查 2-3 次，长文本哈希是帧耗时大头
        let id: UUID; let fontSize: Double; let fontName: String
        let bold: Bool; let variant: Int; let colorValue: Int
    }
    private final class TextCache { var map: [TextKey: GraphicsContext.ResolvedText] = [:] }
    @State private var textCache = TextCache()
    @State private var anchorDate = Date()
    @State private var lastHostTime: Double? = nil
    @State private var lastHostDate = Date()
    @State private var laneBox = LaneBox()
    // 发热/低电量状态必须进 @State 并订阅系统通知：旧版 body 里直读
    // ProcessInfo，SwiftUI 不观察它——凉时进页后烧到 serious 仍不限帧、
    // 热时进页凉下来仍钉 30fps，降帧只在进页瞬间成立（退修实锤）。
    @State private var thermalState = ProcessInfo.processInfo.thermalState
    // 画面矩形信号（三内核广播尺寸+填充态）：适应档左右/上下黑边
    // 内不进弹幕，填充档全屏。未收到尺寸前按全屏（旧行为）。
    @State private var videoAspect: CGFloat = 0
    @State private var videoFill = false
    @State private var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var frameInterval: Double? {
        if thermalState == .critical { return 1.0 / 20.0 }
        if isLowPower || thermalState == .serious { return 1.0 / 30.0 }
        return nil
    }
    private var effectiveRate: Double {
        playbackRate > 0 ? playbackRate : rateEstimate
    }
    private func topLaneOffset(width: CGFloat, height: CGFloat) -> CGFloat {
        // 首轨贴画面顶部入场（2026-12-21 真机：旧横60/竖112
        // 把首轨压到顶栏下，右上角+中上永远空、像从下面开始）。
        // 层序真接线：弹幕层由宿主注入各内核 ZStack 的画面层
        // 之上、RexOverlay（控制+等待）之下，控制显时顶栏压
        // 弹幕、隐藏后首轨贴顶贴右缘全露，不再做避让裁剪。
        width > height ? 8 : 12
    }
    // 轨道几何单源：行距/字号/轨数/topOffset 只在此算一遍，
    // layout 排轨、body 黑边裁剪、单条字号上限共用同一份，
    // 不再各处重算 widthScale/effFs/laneH 漂移。
    // 轨道数不扣避让（映匣机制，自研实现）：轨数按区域高
    // areaH/laneH 算，topOffset 只是首轨贴顶小偏移，
    // 不从区域高里再扣一遍（旧版 areaH-topOffset 双重扣减，
    // 横屏上半只剩约 3~4 轨、挤右上角）。手动行数同理按
    // areaH 适配、不扣 topOffset；仅物理屏高兜底：末轨不得
    // 整体落到屏外（全屏自动时防算出屏外轨浪费/固定条不可见），
    // 放不下时先收行间距、再收字号上限 effFs，首轨不动。
    // 字号下限 12 对应 laneH 下限 12*1.15*1.25=17.25，极端
    // 组合保行数与可读下限、末轨可越出 areaFraction 区域
    // （已知边界，不静默封顶行数）。
    private struct LaneGeometry {
        let topOffset: CGFloat
        let laneH: Double
        let laneCount: Int
        let effFs: Double
        let widthScale: Double
    }
    private func laneGeometry(width: CGFloat, height: CGFloat) -> LaneGeometry {
        let areaH = Double(height) * controller.areaFraction
        let widthScale = min(max(Double(width) / 620, 0.9), 1.0) // 横屏不再放大字号(预览:1.08显大)
        let naturalEffFs = min(max(controller.fontSize * widthScale, 12), 30)
        // 行间距滑杆 0...20 全程生效；laneH 按单条字号上限
        // effFs*1.15 算行高，大字号条不压相邻轨（单源）
        let naturalLaneH = max(naturalEffFs * 1.15 * 1.25, 16)
            + max(controller.laneSpacing, 0)
        let topOffset = topLaneOffset(width: width, height: height)
        // 物理可用高（只防末轨落屏外，不作区域扣减）
        let physicalH = max(Double(height - topOffset), naturalLaneH)
        let autoLanes = max(1, Int(areaH / naturalLaneH))
        let physicalLanes = max(1, Int(physicalH / naturalLaneH))
        guard controller.laneMode == 1 else {
            return LaneGeometry(topOffset: topOffset, laneH: naturalLaneH,
                                laneCount: min(autoLanes, physicalLanes),
                                effFs: naturalEffFs, widthScale: widthScale)
        }
        // 手动行数物理封顶（监工退修）：20 行在横屏按最小行高
        // 17.25*20+topOffset 超屏高，末轨落屏外；按物理高/
        // 最小行高封顶，字号下限 12 不再被行数压破
        let maxPhysicalLanes = max(1, Int(physicalH / (12 * 1.15 * 1.25)))
        let manual = min(max(controller.laneCountManual, 1), maxPhysicalLanes)
        // 手动适配基准（监工退修③）：fitBase 不得超过物理
        // 可用高（topOffset+fitBase≤屏高，末轨不落屏外），
        // 也不得超过区域高+首轨偏移；旧 max(areaH,…) 在
        // 全屏区域 areaH>physicalH 时把 fitBase 抬回 areaH，
        // 收缩后的行高仍使末轨越屏。几何断言见仿真脚本
        // geometry grid 与 negative-gate G14
        let fitBase = min(physicalH, max(areaH - Double(topOffset), 17.25 * Double(manual)))
        let fitLaneH = fitBase / Double(manual)
        guard fitLaneH < naturalLaneH else {
            return LaneGeometry(topOffset: topOffset, laneH: naturalLaneH,
                                laneCount: manual, effFs: naturalEffFs,
                                widthScale: widthScale)
        }
        let laneH = max(fitLaneH, 12 * 1.15 * 1.25)
        let fontLaneH = max(naturalEffFs * 1.15 * 1.25, 16)
        let effFs = laneH >= fontLaneH ? naturalEffFs
            : max(laneH / (1.15 * 1.25), 12)
        return LaneGeometry(topOffset: topOffset, laneH: laneH,
                            laneCount: manual, effFs: effFs,
                            widthScale: widthScale)
    }
    private func interpolatedTime(at date: Date, rateOverride: Double? = nil) -> Double {
        // 后台冻结：不拿后台墙钟插值，回前台 onChange 重锚等校时
        if scenePhase != .active { return anchorTime }
        let rate = rateOverride ?? effectiveRate
        let elapsed = max(date.timeIntervalSince(anchorDate), 0)
        // 软封顶：宿主回调间隔约 1/倍速 秒，封顶随倍速缩放（0.5 倍速时
        // 回调间隔 2 秒，固定 1.6 秒封顶会每周期冻结 0.4 秒）；超封顶后
        // 速度指数衰减趋零（缓冲期不跑太远），不出现冻结边缘的硬停硬跳。
        // 封顶须大于宿主整秒回调的最大间隔（FS 宿主门控可达约 1.5 秒，
        // 主线程 hitch 还会再拖）：旧封顶 1.3 秒会在正常顺播里周期性
        // 触发减速、校时 tick 到达再加速，即「平滑滑突然抽搐」。
        // 超封顶衰减：位置量纲渐近 0.9 秒（见下 advance 式），缓冲期渐慢不停死。
        // 封顶/衰减全在位置秒量纲（自审P1）：旧版超封顶项是墙钟秒再乘
        // 倍速，渐近前移 (cap+1)*倍速，3倍速跑到视频前5.7秒剧透+过期。
        // 现封顶位置1.9秒+渐近0.9秒，tau随倍速缩放保封顶处速度连续，
        // 任意倍速长缓冲最多领先2.8位置秒。
        let cap = 1.9 / max(rate, 0.1)
        let advance = elapsed <= cap ? elapsed * rate
            : 1.9 + 0.9 * (1 - exp(-(elapsed - cap) * rate / 0.9))
        return anchorTime + advance + correction(at: elapsed)
    }
    // 校时修正（二阶连续）：c(t)=E(1-e^(-t/tau)) + b*t*e^(-t/tau)，
    // b=correctionVel0-E/tau。c(0)=0（位置零阶跃）、c'(0)=correctionVel0
    // （重锚时置为 tick 前总速度偏差，速度跨 tick 连续）、c(inf)=E。
    // 旧 smoothstep T=1.4 大于整秒 tick 间隔：tick 到达时导数未归零
    // （u≈0.71 处导数峰值附近），重锚后导数瞬间归零＝每秒一次速度
    // 阶跃（监工 FAIL）。tau=0.55（仿真扫参：对齐速度与速度波纹折中），E 钳 0.65*倍速、初速钳 0.85*倍速，
    // 总速度恒在 [0.15, 1.85]*倍速量级不回跳不停死（仿真脚本验证）。
    private func correction(at elapsed: Double) -> Double {
        let tau = 0.55
        let b = correctionVel0 - pendingErr / tau
        return pendingErr * (1 - exp(-elapsed / tau))
            + b * elapsed * exp(-elapsed / tau)
    }
    // 当前渲染总速度（位置秒/墙钟秒）：重锚前取样作新修正初速，
    // 含软封顶衰减段的速度亏空，缓冲恢复 tick 也不阶跃加速。
    private func renderVelocity(at date: Date, rateOverride: Double? = nil) -> Double {
        let rate = rateOverride ?? effectiveRate
        let elapsed = max(date.timeIntervalSince(anchorDate), 0)
        let cap = 1.9 / max(rate, 0.1)
        let effDeriv = elapsed <= cap ? rate
            : rate * exp(-(elapsed - cap) * rate / 0.9)
        let tau = 0.55
        let b = correctionVel0 - pendingErr / tau
        let corrDeriv = exp(-elapsed / tau)
            * (pendingErr / tau + b * (1 - elapsed / tau))
        return effDeriv + corrDeriv
    }

    var body: some View {
        // 功耗：低电量/serious 降 30fps、critical 降 20fps+密度减半；
        // 常态不设上限、跟随屏幕刷新率（ProMotion 120Hz 上 60 上限本身一顿一顿）。
        // frameInterval 读 @State，系统通知改状态即重建 TimelineView 生效。
        TimelineView(.animation(
            minimumInterval: frameInterval,
            paused: !controller.isOn || !isPlaying || scenePhase != .active)) { timeline in
            GeometryReader { geo in
                // 单调钳制：小幅回退（<0.75 秒，校时/时钟抖动）钳住不回跳；
                // 大幅回退不在此钳（真 seek/回前台重锚后须能落到新位置，
                // seek 判别与排轨重建在 handleHostTime 的 seekGen）。
                let rawT = isPlaying ? interpolatedTime(at: timeline.date) : anchorTime
                let t: Double = {
                    if isPlaying, let last = laneBox.clockLast,
                       rawT < last, last - rawT < 0.75 { return last }
                    laneBox.clockLast = rawT
                    return rawT
                }()
                let vRect: CGRect = {
                    guard videoAspect > 0, !videoFill else {
                        return CGRect(origin: .zero, size: geo.size)
                    }
                    let screenAspect = geo.size.width / max(geo.size.height, 1)
                    if videoAspect > screenAspect {
                        let h = geo.size.width / videoAspect
                        return CGRect(x: 0, y: (geo.size.height - h) / 2,
                                      width: geo.size.width, height: h)
                    }
                    let w = geo.size.height * videoAspect
                    return CGRect(x: (geo.size.width - w) / 2, y: 0,
                                  width: w, height: geo.size.height)
                }()
                let placed = layout(width: vRect.width, height: vRect.height, at: t)
                // Canvas 闭包非 MainActor 隔离：先快照 controller 设置，闭包内不直读 @MainActor 属性
                let cfgFontName = controller.fontName
                let cfgBold = controller.bold
                let cfgOpacity = controller.opacity
                let cfgPreset = controller.preset
                let cfgStrokeSize = controller.strokeSize
                let cfgStrokeColor = controller.strokeColor
                let cfgShadowColor = controller.shadowColor
                let cfgShadowSize = controller.shadowSize
                let cfgShadowOffset = controller.shadowOffset
                let cfgStrokeUIColor = DanmakuController.colorChoices[
                    min(max(cfgStrokeColor, 0), DanmakuController.colorChoices.count - 1)].1
                let cfgShadowUIColor = DanmakuController.colorChoices[
                    min(max(cfgShadowColor, 0), DanmakuController.colorChoices.count - 1)].1
                // 无右上避让裁剪（2026-12-21 真机：旧 L 形避让
                // 全宽标题带+右簇约203宽延一轨，首轨右段被裁、
                // 条头滑到偏左才出现，右上角永远无弹幕；现首轨
                // 贴右缘入场，只裁黑边 vRect）
                Canvas { context, _ in
                    var clipped = context
                    clipped.clip(to: Path(vRect)) // 只裁黑边，不裁右上
                    // 增量淘汰：整清会在一帧内重解析全部在屏文本造成卡帧，
                    // 只淘汰一半旧条目（字典序任意，热条目下帧重解析一条）
                    if textCache.map.count > 1200 {
                        for k in Array(textCache.map.keys.prefix(600)) {
                            textCache.map.removeValue(forKey: k)
                        }
                    }
                    for p in placed {
                        let font: Font = cfgFontName.isEmpty ? .system(size: p.fontSize, weight: cfgBold ? .bold : .medium) : .custom(cfgFontName, size: p.fontSize).weight(cfgBold ? .bold : .medium)
                        func resolved(_ variant: Int, _ colorValue: Int, _ make: () -> Text) -> GraphicsContext.ResolvedText {
                            let key = TextKey(id: p.item.id, fontSize: p.fontSize,
                                              fontName: cfgFontName, bold: cfgBold,
                                              variant: variant, colorValue: colorValue)
                            if let hit = textCache.map[key] { return hit }
                            let r = clipped.resolve(make())
                            textCache.map[key] = r
                            return r
                        }
                        let mainText = resolved(0, p.item.colorValue) {
                            Text(p.item.text).font(font).foregroundStyle(p.item.color)
                        }
                        // 黑边层只有默认预设画：描边/阴影预设不白解析一份
                        let darkText = cfgPreset != 0 ? mainText : resolved(1, 0) {
                            Text(p.item.text).font(font).foregroundStyle(Color.black)
                        }
                        // 贴右缘入场无淡入段（旧首轨淡入已删）
                        // 描边/阴影/黑边不透明度为正文的 0.7 倍（封顶 0.85）：
                        // 轮廓弱于正文一档，不抢字（现行实现口径）。
                        var outline = clipped
                        outline.opacity = min(0.85, cfgOpacity * 0.7)
                        var main = clipped
                        main.opacity = cfgOpacity
                        if cfgPreset == 1, cfgStrokeSize > 0 {
                            // 描边预设：八方向偏移画描边色
                            let sc = cfgStrokeUIColor
                            let r = cfgStrokeSize
                            let strokeText = resolved(2, cfgStrokeColor) {
                                Text(p.item.text).font(font).foregroundStyle(sc)
                            }
                            for (dx, dy) in [(-r, 0.0), (r, 0.0), (0.0, -r), (0.0, r),
                                             (-r, -r), (r, -r), (-r, r), (r, r)] {
                                outline.draw(strokeText,
                                          at: CGPoint(x: p.x + vRect.minX + dx, y: p.y + vRect.minY + dy),
                                          anchor: .topLeading)
                            }
                        } else if cfgPreset == 2 {
                            // 阴影预设：位置/大小/颜色按设置
                            outline.addFilter(.shadow(color: cfgShadowUIColor,
                                                   radius: cfgShadowSize,
                                                   x: cfgShadowOffset,
                                                   y: cfgShadowOffset))
                        } else {
                            // 默认预设：单层偏移黑边，省离屏渲染
                            outline.draw(darkText,
                                      at: CGPoint(x: p.x + vRect.minX + 1, y: p.y + vRect.minY + 1),
                                      anchor: .topLeading)
                        }
                        if cfgPreset == 2 {
                            outline.opacity = cfgOpacity
                            outline.draw(mainText,
                                         at: CGPoint(x: p.x + vRect.minX, y: p.y + vRect.minY), anchor: .topLeading)
                        } else {
                            main.draw(mainText,
                                      at: CGPoint(x: p.x + vRect.minX, y: p.y + vRect.minY), anchor: .topLeading)
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("MerlinPlayerVideoRect"))) { note in
            if let w = note.userInfo?["w"] as? Double,
               let h = note.userInfo?["h"] as? Double, w > 0, h > 0 {
                videoAspect = CGFloat(w / h)
            }
            if let f = note.userInfo?["fill"] as? Bool { videoFill = f }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermalState = ProcessInfo.processInfo.thermalState
            NSLog("[Danmaku] thermal=%ld lowPower=%@ frameInterval=%@",
                  thermalState.rawValue, isLowPower ? "yes" : "no",
                  frameInterval.map { String(format: "%.3f", $0) } ?? "none")
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name.NSProcessInfoPowerStateDidChange)) { _ in
            isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            NSLog("[Danmaku] thermal=%ld lowPower=%@ frameInterval=%@",
                  thermalState.rawValue, isLowPower ? "yes" : "no",
                  frameInterval.map { String(format: "%.3f", $0) } ?? "none")
        }
        .onChange(of: playbackRate) { oldRate, newRate in
            // 切倍速重锚（自审P0）：onChange时playbackRate已是新值，
            // 旧版拿新倍速回算锚点以来整段elapsed，1->2倍速瞬间前跳
            // 约0.9秒、2->1后跳冻结。须用旧倍速算预测点再重锚；
            // 暂停中改倍速不插值；剩余误差与速度偏差承接不清零。
            // oldRate=0（宿主此前未直传）时旧有效倍速是 rateEstimate，
            // 必须显式传：传 nil 会走 effectiveRate，而 playbackRate
            // 已是新值，0->2 倍速仍拿新速回算整段 elapsed 前跳。
            let now = Date()
            if isPlaying {
                let elapsed = max(now.timeIntervalSince(anchorDate), 0)
                let oldEff = oldRate > 0 ? oldRate : rateEstimate
                let velBefore = renderVelocity(at: now, rateOverride: oldEff)
                anchorTime = interpolatedTime(at: now, rateOverride: oldEff)
                pendingErr -= correction(at: elapsed)
                let newEff = newRate > 0 ? newRate : rateEstimate
                let velCap = 0.85 * newEff
                correctionVel0 = min(max(velBefore - newEff, -velCap), velCap)
            }
            anchorDate = now
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: scenePhase) { _, phase in
            let now = Date()
            if phase == .active {
                // 回前台：锚到宿主最新时刻等整秒校时，不追赶后台时长
                anchorTime = currentTime
                laneBox.clockLast = nil
                laneBox.seekGen += 1
            } else {
                anchorTime = interpolatedTime(at: now)
                laneBox.clockLast = anchorTime
            }
            anchorDate = now
            pendingErr = 0
            correctionVel0 = 0
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: currentTime) { _, v in handleHostTime(v) }
        .onChange(of: isPlaying) { _, playing in
            let now = Date()
            if playing == false {
                anchorTime = interpolatedTime(at: now)
                laneBox.clockLast = anchorTime
            }
            pendingErr = 0
            correctionVel0 = 0
            anchorDate = now
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: controller.queryTitle + "|" + String(controller.episodeNumber)) { _, _ in
            // 切集/换剧：锚点与排轨全重置，不沿用上一集相位
            anchorTime = currentTime
            anchorDate = Date()
            lastHostTime = currentTime
            lastHostDate = Date()
            laneBox.resetEpoch()
            laneBox.filtered = []
            laneBox.epochSignature = ""
            laneBox.epochStyle = ""
            laneBox.lastTime = nil
            laneBox.clockLast = nil
            laneBox.seekGen += 1
            pendingErr = 0
            correctionVel0 = 0
        }
        .onAppear {
            anchorTime = currentTime
            anchorDate = Date()
            lastHostTime = currentTime
            lastHostDate = Date()
        }
    }

    // 宿主整秒校时（抽出 body 控 type-check 跨度，逻辑见内注释）
    private func handleHostTime(_ newValue: Double) {
            // 非有限宿主时刻不进校时：NaN 误差经钳制会变成
            // -0.65*倍速的假修正，整批弹幕无依据回退吸收。
            guard newValue.isFinite else { return }
            let now = Date()
            let predicted = interpolatedTime(at: now)
            let err = newValue - predicted
            let wallDelta = now.timeIntervalSince(lastHostDate)
            let isFirstTick = lastHostTime == nil
            let hostDelta = lastHostTime.map { newValue - $0 } ?? wallDelta
            lastHostTime = newValue
            lastHostDate = now
            // 倍速估计：宿主增量/墙钟增量吸附常用档位，只更新估计，
            // 不参与 seek 判别（判别见下方 seekLike）。
            var ratio: Double? = nil
            var snappedRate: Double? = nil
            if wallDelta > 0.25, wallDelta < 3, hostDelta > 0.05 {
                let r = hostDelta / wallDelta
                if r > 0.3, r < 3.4 {
                    ratio = r
                    let known = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
                    if let snap = known.min(by: { abs($0 - r) < abs($1 - r) }),
                       abs(snap - r) < 0.07 {
                        snappedRate = snap
                    }
                }
            }
            // 切倍速不靠猜：两宿主都直传 playbackRate，onChange 同帧
            // 重锚并更新 lastHostTime，正常切倍速到这里 err≈0。旧版
            // isRateChange 豁免按增量比吸附档位判，+1~2 秒小前跳 seek
            // 的增量比恰吸附到高倍速档被误判切倍速、慢吸收拖影
            // （监工 FAIL）。豁免删除：snappedRate 只更新倍速估计，
            // 不挡 seek 硬重置；真切倍速若 onRateChange 迟到一 tick，
            // 硬重置落点即宿主位置，下 tick 增量比自洽不再跳。
            // seek 与缓冲/回调延迟的判别看宿主增量而非误差本身：
            // 缓冲恢复时宿主增量远小于墙钟*倍速（位置没走那么多），
            // 按 |err| 硬重置会把弹幕整批回跳（中间断开/重播）——
            // |err|>3 也不例外：2.5/3 倍速长缓冲恢复 err 必超 3，
            // 旧版无条件硬重置整批回跳（监工 FAIL）。大误差无
            // seekLike 一律慢吸收，永不回跳；切集由 queryTitle
            // 变化重置、初始锚点=currentTime，不靠大误差兜底。
            // 前跳 seek：宿主增量比墙钟多走 >0.65。后跳 seek 只认
            // 宿主位置真倒退（阈值 -0.05）：顺播/缓冲宿主位置永不倒退，
            // 真倒退必是 seek（或循环/切集，另有重置路），故下方硬重置
            // 不再叠 |err|>0.65 门——预测本就落后（缓冲软封顶）时小后跳
            // err 可 ≤0.65，旧门会漏判：不落点、不递增 seekGen，
            // dropped 条目不复活、排轨按旧相位续排（漏判带一）。
            // 漏判带二（不可判、维持慢吸收）：后跳量 s≤wallDelta*倍速+0.05
            // 时 hostDelta 仍 ≥-0.05，与缓冲恢复观测量同构，无宿主 seek
            // 事件不可区分；1 倍速整秒 tick 下 s∈(0.65,约1.05] 不硬重置，
            // pendingErr 钳 0.65*倍速/tick 约两 tick 吸收，代价拖影数 tick、
            // 已上屏条按 start 右移回位、dropped 条不复活。放宽判据必把
            // 缓冲恢复误判回跳整批重建（删第三条判据同因），不放宽。
            let expectedDelta = wallDelta * effectiveRate
            // 自审P0：删第三条「推进35%却落后」判据——宿主整秒门控下
            // 中度缓冲恢复hostDelta恰为+1，与小后跳seek观测量同构，
            // 第三条把缓冲恢复误判后跳整批回跳重建。无宿主seek事件
            // 时只认真倒退/真前跳，大误差慢吸收永不回跳；小后跳
            // (hostDelta仍正)慢吸收对齐，代价数tick拖影，优于回跳。
            let seekLike = !isFirstTick && (hostDelta > expectedDelta + 0.65
                || hostDelta < -0.05)
            if isPlaying == false {
                // 暂停中 seek：直接落点，不拿插值预测吸收
                anchorTime = newValue
                anchorDate = now
                pendingErr = 0
                correctionVel0 = 0
                laneBox.clockLast = newValue
                laneBox.seekGen += 1
            } else if hostDelta < -0.05 || (abs(err) > 0.65 && seekLike) {
                // 真 seek：硬重置（真倒退无条件；前跳须 |err|>0.65，
                // 防整秒抖动/倍速估计误差把小误差误判 seek 整批重建）。
                // 倍速估计保留（seek 不改变倍速），单调钳制解除，
                // 排轨按 seek 代次历史重建。
                anchorTime = newValue
                anchorDate = now
                pendingErr = 0
                correctionVel0 = 0
                // seek增量比不是倍速证据，不写rateEstimate（自审P2）
                laneBox.clockLast = nil
                laneBox.seekGen += 1
            } else {
                // 顺播校时：锚点钉在当前预测点（位置零阶跃），误差交给
                // pendingErr 衰减吸收——旧版插值恒 1 倍速且以
                // hostDelta-wallDelta 判跳变，1.5 倍速每秒都被判 seek
                // 硬重置，是抽搐主因。锚点赋值在下方取样后执行。
                // 死区+增益：宿主样本带整秒门控/取整的系统性抖动
                // （Native 整数秒、Aether 整秒跨越+轮询相位），小误差
                // 全量追赶只会把抖动放大成速度波纹；<0.08 不追，
                // 其余只吸收七成，剩余下个 tick 再判。
                // 初速承接 tick 前总速度偏差（须在改锚点/pendingErr
                // 前取样）：速度跨 tick 连续，钳 0.85*倍速保总速度恒正。
                let velBefore = renderVelocity(at: now)
                anchorTime = predicted
                anchorDate = now
                let errCap = 0.65 * effectiveRate
                pendingErr = abs(err) < 0.08 ? 0
                    : min(max(err * 0.7, -errCap), errCap)
                let velCap = 0.85 * effectiveRate
                // 死区清误差须同步衰减初速（自审P2）：否则c(t)无依据
                // 先冲出约0.17*倍速秒再回落触发单调钳制冻结
                let velScale = abs(err) < 0.08 ? abs(err) / 0.08 : 1.0
                correctionVel0 = min(max(velBefore - effectiveRate, -velCap), velCap) * velScale
                // seek/大误差 tick 增量比不是倍速证据，不污染估计
                if !seekLike && abs(err) <= 0.65 {
                    if let snappedRate {
                        rateEstimate = snappedRate
                    } else if let ratio {
                        rateEstimate = rateEstimate * 0.5 + ratio * 0.5
                    }
                }
            }
    }

    private struct Placed: Identifiable {
        let item: DanmakuItem
        let x: CGFloat
        let y: CGFloat
        let fontSize: Double
        let isFixed: Bool
        var id: UUID { item.id }
    }

    /// 已定轨条目：到时分轨、终身不换轨；x 由恒速推进算，
    /// expiry 入轨时定死（长条在屏更久，不加速追尾）。
    private struct Assigned {
        let item: DanmakuItem
        var lane: Int
        let fs: Double
        let textW: CGFloat
        let isFixed: Bool
        var start: Double // 实际入轨时刻，x/过期按此算；旋转重标
        var expiry: Double
    }

    // 增量放置（映匣机制、自研实现，GPL 不抄代码）：游标只扫
    // 到时条目进 FIFO 队列，帧内只过期 active、释放队首，
    // 不再每帧全窗口重排/重测/重建占用。仅 seek/切集/换源/
    // 样式/大几何变化走历史重建 epoch（按 item.time 还原在屏
    // 位置，之后回到增量）。盒子引用型，layout 内改不触发重绘。
    private final class LaneBox {
        var clockLast: Double? = nil
        // seek 代次：真 seek/暂停 seek/切集/回前台递增，
        // layout 只认代次变化做历史重建；主线程 hitch 帧间
        // 时刻差再大也只续排不重建（防整批跳位/消失）。
        var seekGen: Int = 0
        var active: [Assigned] = []
        var queue: [DanmakuItem] = [] // 待释放滚动条 FIFO
        var filtered: [DanmakuItem] = [] // 加载时密度/去重过滤后
        var cursor: Int = 0 // filtered 中首个未到时条目
        var epochSignature: String = ""
        var epochStyle: String = ""
        var epochSeekGen: Int = -1
        var lastTime: Double? = nil
        var lastGeometryWidth: CGFloat = 0
        var lastGeometryHeight: CGFloat = 0
        var lastGeometryTopOffset: CGFloat = 0
        var nextReleaseAt: Double = 0 // 顺播匀速释放节拍
        var lastVelocity: Double = 0 // 样式变化保位置换算用
        var lastDelaySeconds: Double = 0 // 改延迟 preserved 位置换算用
        var recentAdmitted: [(text: String, start: Double)] = []
        var admissionStarts: [Double] = [] // 近 1 秒起播时刻
        var widthCache: [WidthKey: CGFloat] = [:]
        struct WidthKey: Hashable {
            let id: UUID; let fsTenths: Int; let fontName: String; let bold: Bool
        }
        func resetEpoch() {
            active = []; queue = []; cursor = 0
            nextReleaseAt = 0; recentAdmitted = []; admissionStarts = []
        }
    }

    private func layout(width: CGFloat, height: CGFloat, at rawTime: Double) -> [Placed] {
        let items = controller.items
        guard controller.isOn, items.isEmpty == false, width > 0, height > 0 else { return [] }
        let currentTime = rawTime - controller.delaySeconds
        guard currentTime.isFinite else { return [] }
        let scrollDur = 9.0 / max(controller.speed, 0.1) // Rex慢流:默认0.75x时条头12秒横穿,恒速不追尾
        let fixedDur = 4.0
        // 速度推进（恒速）：所有滚动条同一 pt/秒，长短同速、
        // 不追尾；scrollDur 是条头横穿屏宽的秒数，长条尾巴
        // 晚离屏、在屏时长=(屏宽+文宽)/速度。旧版按
        // (屏宽+文宽)/scrollDur 算速，长条数倍快、成段追赶
        // 前车又被防追尾拦成一簇（一段一段不连贯之一）。
        let velocity = Double(width) / scrollDur
        let geometry = laneGeometry(width: width, height: height)
        let topOffset = geometry.topOffset
        let laneH = geometry.laneH
        let laneCount = geometry.laneCount
        let words: [Substring] = controller.filter.isEmpty ? []
            : controller.filter.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces)[...] }
                .filter { $0.isEmpty == false }
        // 两行慢流密度（真机「只右侧出几条」主断点）：旧上限
        // 每轨4条/两轨8条物理上铺不满屏宽——横屏852pt、尾距
        // 24pt，文宽100pt时4条/轨只占496pt（58%宽）、文宽
        // 50pt只占296pt（35%宽），簇发在右段入满8条即被上限
        // 堵住，整簇左移时右段空、左段始终没铺到，看着只有
        // 右侧几条一段一段。铺满所需条数由尾距物理决定
        // （文宽100约6.9条/轨、50约11.5条/轨、165约4.5条/
        // 轨），上限只防短条糊墙：每轨12条（50pt短条12条
        // 恰铺满852），中档密度上限24与之对齐；长条尾距
        // 先绑、上限不绑。低不透明0.35下满铺不挡画面。
        let laneDensityCap = min(controller.densityCap, max(laneCount, 1) * 12)
        let densityCap = thermalState == .critical
            ? max(laneDensityCap / 2, 1) : laneDensityCap
        // 每秒起播上限随密度档（两行慢流低2/中3/高4/不限6），
        // 发热 critical 减半；加载过滤与顺播释放共用此口径。
        // 中档3条/秒入队、两轨按尾距匀速释放，簇发不瞬间糊屏。
        let baseStartCap = [2, 3, 4, 6][min(max(controller.density, 0), 3)]
        let startCap = thermalState == .critical
            ? max(baseStartCap / 2, 1) : baseStartCap

        func normalized(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        func isFixedMode(_ it: DanmakuItem) -> Bool { it.mode == 4 || it.mode == 5 }
        func isFixedItem(_ it: DanmakuItem) -> Bool {
            // fixedOn=总开关:关=固定条整类不显(监工FAIL:旧版转滚动时
            // isFixedItem恒false,fixedOn开关点了毫无变化=假开关);
            // 开+转滚动=滚动入场;开+不转=固定居中
            isFixedMode(it) && controller.fixedOn && controller.fixedToScroll == false
        }
        func fontSize(of it: DanmakuItem) -> Double {
            // 字号单源：widthScale/effFs 只认 laneGeometry，
            // 量化 0.5pt 防缓存键漂移；上限 effFs*1.15 与
            // laneH 同源，大字号条不压相邻轨
            let cap = max(geometry.effFs * 1.15, 12)
            let raw = min(max(it.size * controller.fontSize / 25
                              * geometry.widthScale, 12), cap)
            return (raw * 2).rounded() / 2
        }
        func textWidth(of it: DanmakuItem, fs: Double) -> CGFloat {
            let key = LaneBox.WidthKey(id: it.id, fsTenths: Int((fs * 10).rounded()),
                                       fontName: controller.fontName,
                                       bold: controller.bold)
            if let hit = laneBox.widthCache[key] { return hit }
            let uiFont: UIFont
            if controller.fontName.isEmpty {
                uiFont = .systemFont(ofSize: fs, weight: controller.bold ? .bold : .medium)
            } else {
                uiFont = UIFont(name: controller.fontName, size: fs)
                    ?? .systemFont(ofSize: fs, weight: controller.bold ? .bold : .medium)
            }
            let w = ceil((it.text as NSString)
                .size(withAttributes: [.font: uiFont]).width) + 4
            if laneBox.widthCache.count > 2400 {
                for k in Array(laneBox.widthCache.keys.prefix(1200)) {
                    laneBox.widthCache.removeValue(forKey: k)
                }
            }
            laneBox.widthCache[key] = w
            return w
        }
        func expiryOf(start: Double, textW: CGFloat, fixed: Bool) -> Double {
            fixed ? start + fixedDur
                : start + Double(width + textW) / velocity
        }
        func isDuplicate(_ it: DanmakuItem, start: Double) -> Bool {
            // 同词去重 3 秒窗（归一化后比，加载过滤已先筛一遍，
            // 此处挡排队释放与历史还原的同词相邻入轨）
            let key = normalized(it.text)
            return laneBox.recentAdmitted.contains {
                $0.text == key && start - $0.start < 3 && $0.start <= start
            }
        }
        func admit(_ it: DanmakuItem, lane: Int, fs: Double,
                   textW: CGFloat, start: Double) {
            let fixed = isFixedItem(it)
            laneBox.active.append(Assigned(
                item: it, lane: lane, fs: fs, textW: textW,
                isFixed: fixed, start: start,
                expiry: expiryOf(start: start, textW: textW, fixed: fixed)))
            laneBox.recentAdmitted.append((normalized(it.text), start))
            if start > currentTime - 1 {
                laneBox.admissionStarts.append(start)
            }
        }
        // 滚动分轨：恒速下只需尾距判据（前车尾巴进屏留 gap），
        // 无追尾判据（同速永不追上）；再绕同轨固定条真实跨度
        func scrollLane(for it: DanmakuItem, textW: CGFloat,
                        start: Double) -> Int? {
            var hash: UInt64 = 14695981039346656037
            for byte in it.id.uuidString.utf8 {
                hash = (hash ^ UInt64(byte)) &* 1099511628211
            }
            let startLane = Int(hash % UInt64(max(laneCount, 1)))
            for k in 0..<laneCount {
                let cand = (startLane + k) % laneCount
                var ok = true
                for occ in laneBox.active where occ.lane == cand {
                    if occ.isFixed {
                        let fx1 = Double(max((width - occ.textW) / 2, 0))
                        let fx2 = fx1 + Double(occ.textW)
                        let overlapStart = start + (Double(width) - fx2) / velocity
                        let overlapEnd = start
                            + (Double(width + textW) - fx1) / velocity
                        if overlapStart < occ.expiry, occ.start < overlapEnd {
                            ok = false; break
                        }
                    } else if start - occ.start
                        < Double(occ.textW) / velocity + 24 / velocity { // 两行慢流尾距恰24pt(监工FAIL:max(laneH,24)实际约26-30与规格/仿真不符)
                        // 同轨任一在屏前车尾距不足即换轨（恒速下
                        // 只需查最近一辆，查全部等价且 active 有界）
                        ok = false; break
                    }
                }
                if ok { return cand }
            }
            return nil
        }
        // 固定分轨：避同轨固定存活期、避滚动跨度重叠期，
        // 无空轨丢弃不叠字；顶固定自上而下、底固定自下而上
        func fixedLane(for it: DanmakuItem, textW: CGFloat,
                       start: Double) -> Int? {
            let order = it.mode == 5 ? Array(0..<laneCount)
                : Array((0..<laneCount).reversed())
            for cand in order {
                var ok = true
                for occ in laneBox.active where occ.lane == cand {
                    if occ.isFixed {
                        if start < occ.expiry, occ.start < start + fixedDur {
                            ok = false; break
                        }
                    } else {
                        let fx1 = Double(max((width - textW) / 2, 0))
                        let fx2 = fx1 + Double(textW)
                        let oStart = occ.start + (Double(width) - fx2) / velocity
                        let oEnd = occ.start
                            + (Double(width + occ.textW) - fx1) / velocity
                        if oStart < start + fixedDur, start < oEnd {
                            ok = false; break
                        }
                    }
                }
                if ok { return cand }
            }
            return nil
        }
        func place(_ a: Assigned) -> Placed {
            // 旋转后轨数变少:旧轨号钳到末轨,不落区域外挤压
            let y = topOffset + CGFloat(min(a.lane, max(laneCount - 1, 0))) * CGFloat(laneH)
            if a.isFixed {
                return Placed(item: a.item, x: max((width - a.textW) / 2, 0),
                              y: y, fontSize: a.fs, isFixed: true)
            }
            // 恒速推进：start 时条头恰在右缘，随后匀速左移；
            // 吸附物理像素网格防慢速字形栅格逐帧漂移
            let rawX = width - CGFloat((currentTime - a.start) * velocity)
            let scale = UIScreen.main.scale
            return Placed(item: a.item, x: (rawX * scale).rounded() / scale,
                          y: y, fontSize: a.fs, isFixed: false)
        }
        func stridePick<T>(_ arr: [T], _ n: Int) -> [T] {
            guard n > 0, arr.count > n else { return n > 0 ? arr : [] }
            if n == 1 { return [arr[arr.count - 1]] }
            var out: [T] = []
            out.reserveCapacity(n)
            var lastIdx = -1
            for i in 0..<n {
                let idx = Int((Double(i) * Double(arr.count - 1)
                               / Double(n - 1)).rounded())
                if idx != lastIdx { out.append(arr[idx]); lastIdx = idx }
            }
            return out
        }
        // 加载时密度过滤（epoch 构建一次，顺播不再逐帧判）：
        // 关键词过滤 + 同词 3 秒去重 + 每秒起播上限滑动窗，
        // 超限条在加载层丢弃、不进队列堵队首；密度/过滤词
        // 变化走样式 epoch 从原始 items 重建，不丢原始数据
        func loadFilter() -> [DanmakuItem] {
            var kept: [DanmakuItem] = []
            kept.reserveCapacity(items.count)
            var lastKeptByText: [String: Double] = [:]
            var keptTimes: [Double] = []
            var head = 0
            for it in items {
                guard it.time.isFinite, it.text.isEmpty == false else { continue }
                if words.isEmpty == false,
                   words.contains(where: { it.text.contains($0) }) { continue }
                let key = normalized(it.text)
                if let last = lastKeptByText[key], it.time - last < 3 { continue }
                while head < keptTimes.count, keptTimes[head] <= it.time - 1 {
                    head += 1
                }
                if keptTimes.count - head >= startCap { continue }
                lastKeptByText[key] = it.time
                keptTimes.append(it.time)
                kept.append(it)
            }
            return kept
        }
        func lowerBound(_ t: Double) -> Int {
            var lo = 0, hi = laneBox.filtered.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if laneBox.filtered[mid].time < t { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        let signature = "\(controller.itemsVersion)|\(items.count)"
        let styleSig = "\(controller.fontSize)|\(controller.speed)|\(controller.density)"
            + "|\(controller.area)|\(controller.fixedOn)|\(controller.fixedToScroll)"
            + "|\(controller.laneMode)|\(controller.laneCountManual)"
            + "|\(controller.laneSpacing)|\(controller.filter)|\(controller.fontName)"
            + "|\(controller.bold)|\(controller.delaySeconds)"
            + "|thermal\(thermalState.rawValue)"
        let geometryChanged = laneBox.lastGeometryWidth > 0
            && (abs(width - laneBox.lastGeometryWidth) > 80
                || abs(height - laneBox.lastGeometryHeight) > 80
                || abs(topOffset - laneBox.lastGeometryTopOffset) > 24)
        let sourceChanged = laneBox.epochSignature != signature
        let styleChanged = laneBox.epochStyle.isEmpty == false
            && laneBox.epochStyle != styleSig
        // 纯几何变化(旋转)不走epoch全量历史重建:恒速x=width-
        // (t-start)*width/scrollDur,相对位置随宽自动缩放;旧版
        // 旋转动画中间尺寸反复触发epoch,弹幕竖挤右侧/整簇pop-in
        // (f7)。只更新几何记录,active/queue原样保留
        if geometryChanged && !sourceChanged && !styleChanged {
            // expiry 旋转重标（监工FAIL）：velocity=宽/scrollDur
            // 随宽变，旧 expiry 按旧宽定死——横转竖速度减半、
            // expiry 先到条在屏中消失；竖转横速度翻倍、条早已
            // 出屏仍占轨挡新条。按进度比例换算 start/expiry，
            // 相对位置不变、剩余时长按新宽重算；轨号钳新轨数
            for i in laneBox.active.indices where !laneBox.active[i].isFixed {
                let a = laneBox.active[i]
                let oldDur = max(a.expiry - a.start, 0.001)
                let progress = min(max((currentTime - a.start) / oldDur, 0), 1)
                let newDur = Double(width + a.textW) / velocity
                laneBox.active[i].start = currentTime - progress * newDur
                laneBox.active[i].expiry = laneBox.active[i].start + newDur
                laneBox.active[i].lane = min(a.lane, max(laneCount - 1, 0))
            }
            laneBox.lastGeometryWidth = width
            laneBox.lastGeometryHeight = height
            laneBox.lastGeometryTopOffset = topOffset
        }
        let epochNeeded = laneBox.lastTime == nil
            || laneBox.epochSeekGen != laneBox.seekGen
            || sourceChanged || styleChanged

        if epochNeeded {
            // 样式变化保位置：已上屏条按已走距离换算新恒速下
            // 等效 start，位置连续不跳；seek/换源/旋转按
            // item.time 还原（落点位置才是对的）
            var preservedStarts: [UUID: Double] = [:]
            var preservedMode = false
            if styleChanged, sourceChanged == false,
               laneBox.epochSeekGen == laneBox.seekGen,
               geometryChanged == false, laneBox.lastVelocity > 0 {
                preservedMode = true
                // 改延迟：currentTime 整体平移，preserved 的 start
                // 同步平移保相对位置不变（只影响未来条入场时刻）；
                // 不平移则延迟+10 时在屏条被推到右缘外占轨、
                // 延迟-10 时 expiry 已过整批消失
                let delayShift = controller.delaySeconds - laneBox.lastDelaySeconds
                for a in laneBox.active {
                    preservedStarts[a.item.id] = a.isFixed
                        ? a.start - delayShift
                        : currentTime - (currentTime - (a.start - delayShift))
                            * laneBox.lastVelocity / velocity
                }
            }
            if sourceChanged || styleChanged || laneBox.filtered.isEmpty {
                laneBox.filtered = loadFilter()
            }
            laneBox.resetEpoch()
            laneBox.epochSignature = signature
            laneBox.epochStyle = styleSig
            laneBox.epochSeekGen = laneBox.seekGen
            laneBox.lastGeometryWidth = width
            laneBox.lastGeometryHeight = height
            laneBox.lastGeometryTopOffset = topOffset
            // 历史还原：窗口内仍在屏条按位置入轨，等距抽样
            // 防截最新成簇、左半屏被截空；过期条不复活
            let windowStart = currentTime - scrollDur * 2.5 - fixedDur
            let from = lowerBound(windowStart)
            let until = lowerBound(currentTime + 0.0001)
            laneBox.cursor = until
            // preserved 不被窗口切：改延迟后在屏条的 item.time
            // 可能落在新窗口外（延迟+10 时 time>currentTime 被
            // until 切掉、延迟-10 时 time<windowStart 被切掉），
            // preserved 候选取全表过滤，不走窗口切片
            var candidates = preservedMode
                ? laneBox.filtered.filter { preservedStarts[$0.id] != nil }
                : Array(laneBox.filtered[from..<until])
            // 先过滤 preserved 再抽样（监工退修③）：样式 epoch
            // 只还原已上屏条，若先等距抽样再在循环里跳过非
            // preserved，抽样名额被历史条占掉、已上屏条被
            // 抽掉大半，改样式瞬间屏面骤空。过滤后抽样名额
            // 只在已上屏条之间分配
            if preservedMode {
                candidates = candidates.filter {
                    preservedStarts[$0.id] != nil
                }
            }
            if candidates.count > densityCap * 2 {
                // 先剔已过期再抽样（真机载入后屏面稀疏之一）：
                // 历史窗 scrollDur*2.5+fixedDur 约34秒，在屏
                // 时长仅约13秒，旧版先等距抽样再在循环里丢
                // 过期条，抽样名额约六成被窗前段过期条占掉，
                // 载入/seek 后只剩约四成名额的条铺屏。文宽走
                // 缓存、过滤后循环内重取不重复量宽。
                candidates = candidates.filter { it in
                    if isFixedMode(it), controller.fixedOn == false {
                        return false
                    }
                    let start = preservedStarts[it.id] ?? it.time
                    return expiryOf(
                        start: start,
                        textW: textWidth(of: it, fs: fontSize(of: it)),
                        fixed: isFixedItem(it)) > currentTime
                }
            }
            if candidates.count > densityCap * 2 {
                candidates = stridePick(candidates, densityCap * 2)
            }
            for it in candidates {
                // 样式 epoch 只还原已上屏条（监工退修）：历史条
                // 此前未上屏（密度/过滤变化新放行）按 item.time
                // 入轨会在屏中 pop-in；跳过等未来条顺播入场
                if preservedMode, preservedStarts[it.id] == nil { continue }
                let start = preservedStarts[it.id] ?? it.time
                if isFixedMode(it), controller.fixedOn == false { continue }
                if isDuplicate(it, start: start) { continue }
                let fs = fontSize(of: it)
                let textW = textWidth(of: it, fs: fs)
                if expiryOf(start: start, textW: textW,
                            fixed: isFixedItem(it)) <= currentTime { continue }
                let lane = isFixedItem(it)
                    ? fixedLane(for: it, textW: textW, start: start)
                    : scrollLane(for: it, textW: textW, start: start)
                guard let lane else { continue }
                admit(it, lane: lane, fs: fs, textW: textW, start: start)
            }
            if laneBox.active.count > densityCap {
                // 固定条也受密度上限（监工退修）：旧版 fixed 全保留
                // 可超 densityCap；固定超限等距抽样、滚动补余位
                let fixedSorted = laneBox.active.filter { $0.isFixed }
                    .sorted { $0.start < $1.start }
                let scrollSorted = laneBox.active.filter { $0.isFixed == false }
                    .sorted { $0.start < $1.start }
                // 固定占轨余量（监工FAIL二轮）：固定条旧版可占满
                // densityCap、滚动余量为 0，密集固定段滚动整段
                // 消失。滚动有候选时至少留 2/3 名额给滚动，固定
                // 只用剩余；无滚动候选时固定可用满不浪费
                let scrollReserve = min(scrollSorted.count,
                                        max(densityCap * 2 / 3, 1))
                let fixedKept = stridePick(
                    fixedSorted,
                    min(fixedSorted.count,
                        max(densityCap - scrollReserve, 0)))
                laneBox.active = fixedKept + stridePick(
                    scrollSorted, max(densityCap - fixedKept.count, 0))
                laneBox.recentAdmitted = laneBox.active.map {
                    (normalized($0.item.text), $0.start)
                }
                laneBox.admissionStarts = laneBox.active
                    .map { $0.start }.filter { $0 > currentTime - 1 }
            }
        } else {
            // 增量帧：过期丢弃（active 到 expiry 下屏、队列
            // 等待超 12 秒丢弃不迟到 pop-in、固定迟到 0.6 秒丢）
            laneBox.active.removeAll { currentTime >= $0.expiry }
            laneBox.queue.removeAll { currentTime - $0.time > 12 }
            laneBox.recentAdmitted.removeAll { $0.start <= currentTime - 3 }
            laneBox.admissionStarts.removeAll { $0 <= currentTime - 1 }
            var dueFixed: [DanmakuItem] = []
            while laneBox.cursor < laneBox.filtered.count,
                  laneBox.filtered[laneBox.cursor].time <= currentTime {
                let it = laneBox.filtered[laneBox.cursor]
                laneBox.cursor += 1
                // 改延迟后 cursor 回退，已 preserved 在屏的条会
                // 再次到时：同 id 已在 active/queue 不重复入轨
                if laneBox.active.contains(where: { $0.item.id == it.id })
                    || laneBox.queue.contains(where: { $0.id == it.id }) {
                    continue
                }
                if isFixedMode(it), controller.fixedOn == false {
                    continue
                } else if isFixedItem(it) {
                    if currentTime - it.time <= 0.6 {
                        dueFixed.append(it)
                    }
                } else if currentTime - it.time <= 12 {
                    laneBox.queue.append(it)
                }
            }
            // 固定条到时即入、无轨/超限丢弃不排队居中 pop-in。
            // 余量守卫同 epoch：滚动队列有货时固定不得吃满
            // densityCap/startCap，至少留 1/3 给随后滚动释放，
            // 防固定簇发把滚动队首堵到过期丢弃
            // fixedActiveCap 认固定条自身计数（与 epoch 固定
            // 1/3 份额同口径）：旧版认 active 总数，滚动已占
            // >2/3 时固定条计数为 0 也被整段饿死；总密度
            // 上限另行守卫不超 densityCap
            let fixedActiveCap = laneBox.queue.isEmpty
                ? densityCap : max(densityCap / 3, 1)
            let fixedStartCap = laneBox.queue.isEmpty
                ? startCap : max(startCap * 2 / 3, 1)
            for it in dueFixed {
                if laneBox.active.count >= densityCap { break }
                if laneBox.active.filter({ $0.isFixed }).count
                    >= fixedActiveCap { break }
                if laneBox.admissionStarts.count >= fixedStartCap { break }
                if isDuplicate(it, start: currentTime) { continue }
                let fs = fontSize(of: it)
                let textW = textWidth(of: it, fs: fs)
                guard let lane = fixedLane(for: it, textW: textW,
                                           start: currentTime) else { continue }
                admit(it, lane: lane, fs: fs, textW: textW, start: currentTime)
            }
            // 滚动 FIFO 释放：每帧预算 4 条防爆发卡帧；密度/
            // 起播上限/节拍/无轨时队首等待（不越队抢轨），
            // 释放 start=释放时刻恒从右缘进。在屏过半后节拍
            // =平均在屏时长/密度上限，稳态释放率≈过期率、
            // 屏面均匀铺满；稀疏源不节拍、到时即进
            var budget = 4
            while budget > 0, let head = laneBox.queue.first {
                if currentTime - head.time > 12 {
                    laneBox.queue.removeFirst(); continue
                }
                if isDuplicate(head, start: currentTime) {
                    laneBox.queue.removeFirst(); continue
                }
                if laneBox.active.count >= densityCap { break }
                if laneBox.admissionStarts.count >= startCap { break }
                if laneBox.active.count > densityCap / 2,
                   currentTime < laneBox.nextReleaseAt { break }
                let fs = fontSize(of: head)
                let textW = textWidth(of: head, fs: fs)
                guard let lane = scrollLane(for: head, textW: textW,
                                            start: currentTime) else { break }
                laneBox.queue.removeFirst()
                admit(head, lane: lane, fs: fs, textW: textW,
                      start: currentTime)
                budget -= 1
                if laneBox.active.count > densityCap / 2 {
                    laneBox.nextReleaseAt = max(laneBox.nextReleaseAt,
                                                currentTime)
                        + scrollDur * 0.75 / Double(max(densityCap, 1)) // 节拍随上限:中档24时约0.38秒/条,尾距/起播上限先绑时不额外拖慢入场
                }
            }
        }
        laneBox.lastTime = currentTime
        laneBox.lastVelocity = velocity
        laneBox.lastDelaySeconds = controller.delaySeconds
        // 固定条最后画（压在滚动之上）
        let ordered = laneBox.active.filter { $0.isFixed == false }
            + laneBox.active.filter { $0.isFixed }
        return ordered.map(place)
    }
}
// MARK: - 面板（宿主一份，两页同规格同顺序）

struct DanmakuPanel: View {
    @ObservedObject var controller: DanmakuController
    var onClose: () -> Void
    @State private var keyword = ""
    @State private var importText = ""

    var body: some View {
        ZStack(alignment:.trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
            .onTapGesture { onClose()}
            VStack(alignment:.leading, spacing: 14) {
                HStack {
                    Text("弹幕").font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { onClose()} label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                ScrollView {
                    VStack(alignment:.leading, spacing: 12) {
                        Toggle("弹幕开关", isOn: $controller.isOn).foregroundStyle(.white)
                        Text("当前 \(controller.items.count) 条 · \(controller.sourceText)")
                        .font(.caption).foregroundStyle(.white.opacity(0.7))
                        Text(controller.isLoading ? "匹配中…" : controller.statusText)
                        .font(.caption).foregroundStyle(.white.opacity(0.7))
                        if let msg = controller.panelMessage {
                            Text(msg).font(.caption).foregroundStyle(.orange)
                        }
                        HStack {
                            Text("字号").foregroundStyle(.white)
                            Slider(value: $controller.fontSize, in: 11...24, step: 1)
                            Text("\(Int(controller.fontSize))").foregroundStyle(.white)
                            .font(.caption.monospacedDigit())
                        }
                        HStack {
                            Text("不透明度").foregroundStyle(.white)
                            Slider(value: $controller.opacity, in: 0.15...1, step: 0.05)
                            Text("\(Int((controller.opacity * 100).rounded()))%").foregroundStyle(.white)
                            .font(.caption.monospacedDigit())
                        }
                        pickerRow("密度", selection: $controller.density,
                        labels: ["低", "中", "高", "不限"])
                        pickerRow("速度", selection: speedBinding,
                        labels: ["0.5×", "0.75×", "1×", "1.25×", "1.5×"])
                        pickerRow("区域", selection: $controller.area,
                        labels: ["全屏", "上半", "上1/3"])
                        Toggle("顶部/底部固定弹幕", isOn: $controller.fixedOn)
                        .foregroundStyle(.white)
                        Toggle("固定弹幕转滚动", isOn: $controller.fixedToScroll)
                        .foregroundStyle(.white)
                        sliderRow("延迟显示", value: $controller.delaySeconds,
                                  range: -10...10, step: 0.5,
                                  text: String(format: "%.1f秒", controller.delaySeconds))
                        pickerRow("行数", selection: $controller.laneMode,
                        labels: ["自动", "手动"])
                        if controller.laneMode == 1 {
                            sliderRow("弹幕行数",
                                      value: Binding(
                                        get: { Double(controller.laneCountManual) },
                                        set: { controller.laneCountManual = Int($0) }),
                                      range: 1...20, step: 1,
                                      text: "\(controller.laneCountManual)")
                        }
                        sliderRow("行间距", value: $controller.laneSpacing,
                                  range: 0...20, step: 1,
                                  text: "\(Int(controller.laneSpacing))")
                        sliderRow("基础速度", value: $controller.speed,
                                  range: 0.5...2, step: 0.05,
                                  text: String(format: "%.2f×", controller.speed))
                        HStack(spacing: 8) {
                            Text("字体").foregroundStyle(.white)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(FontLibraryStore.shared.allChoices,
                                            id: \.0) { choice in
                                        Button(choice.1) {
                                            controller.fontName = choice.0
                                        }
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(controller.fontName == choice.0
                                        ? Theme.accent : Color.white.opacity(0.12),
                                        in: Capsule())
                                    }
                                }
                                .horizontalScrollSnapLayout()
                            }
                            .horizontalScrollSnap()
                        }
                        Toggle("粗体", isOn: $controller.bold)
                        .foregroundStyle(.white)
                        pickerRow("预设", selection: $controller.preset,
                        labels: ["默认", "描边", "阴影"])
                        if controller.preset == 1 {
                            sliderRow("描边大小", value: $controller.strokeSize,
                                      range: 0...4, step: 0.5,
                                      text: String(format: "%.1f", controller.strokeSize))
                            colorRow("描边颜色", selection: $controller.strokeColor)
                        }
                        if controller.preset == 2 {
                            sliderRow("阴影位置", value: $controller.shadowOffset,
                                      range: 0...6, step: 0.5,
                                      text: String(format: "%.1f", controller.shadowOffset))
                            sliderRow("阴影大小", value: $controller.shadowSize,
                                      range: 0...8, step: 0.5,
                                      text: String(format: "%.1f", controller.shadowSize))
                            colorRow("阴影颜色", selection: $controller.shadowColor)
                        }
                        Button("重置弹幕设置") { controller.resetDisplaySettings() }
                        .foregroundStyle(.orange)
                        TextField("过滤关键词（逗号分隔）", text: $controller.filter)
                        .textFieldStyle(.roundedBorder)
                        Divider().overlay(Color.white.opacity(0.2))
                        HStack {
                            TextField("搜索弹幕（剧名）", text: $keyword)
                            .textFieldStyle(.roundedBorder)
                            Button(controller.searching ? "取消" : "搜索") {
                                if controller.searching {
                                    controller.cancelSearch()
                                } else {
                                    controller.search(keyword: keyword)
                                }
                            }
                            .foregroundStyle(.white)
                        }
                        if controller.searching { ProgressView().tint(.white)}
                        if controller.searchResults.isEmpty {
                            ForEach(controller.candidates) { anime in
                                animeRow(anime)
                            }
                        }
                        ForEach(controller.searchResults) { anime in
                            animeRow(anime)
                        }
                        if controller.searchDone, controller.searchResults.isEmpty,
                        controller.candidates.isEmpty {
                            Text("无结果时检查猫源弹幕源配置；也可用下方导入地址。")
                            .font(.caption).foregroundStyle(.white.opacity(0.6))
                        }
                        Button("重新匹配") { controller.rematch()}
                        .foregroundStyle(.white)
                        Divider().overlay(Color.white.opacity(0.2))
                        TextField("导入弹幕地址（XML/JSON）", text: $importText)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("导入弹幕") { controller.importURL(importText)}
                        .foregroundStyle(.white)
                    }
                    .frame(maxWidth:.infinity, alignment:.leading)
                }
            }
            .padding(18)
            .frame(width: UIScreen.main.bounds.width > UIScreen.main.bounds.height ? 280 : min(320, UIScreen.main.bounds.width - 48), alignment:.leading)
            .clipped()
            .frame(maxHeight:.infinity)
            // 恒深色：regularMaterial 在浅色模式是白罩子、白字压白底
            // （2026-12-21 录屏弹幕面板整片发白实锤），与播放面板同深色
            .background(.regularMaterial)
            .environment(\.colorScheme, .dark)
        }
        .transition(.move(edge:.trailing).combined(with:.opacity))
        .onAppear {
            if keyword.isEmpty { keyword = DanmakuTitle.searchKeyword(controller.queryTitle)}
        }
    }

    private var speedBinding: Binding<Int> {
        let steps = [0.5, 0.75, 1.0, 1.25, 1.5]
        return Binding(
        get: { steps.indices.min(by: { abs(steps[$0] - controller.speed) < abs(steps[$1] - controller.speed) }) ?? 2},
        set: { controller.speed = steps[min(max($0, 0), steps.count - 1)]})
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, step: Double,
                           text: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.white)
            Slider(value: value, in: range, step: step)
            Text(text).foregroundStyle(.white)
            .font(.caption.monospacedDigit())
        }
    }

    private func colorRow(_ title: String, selection: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.white)
            ForEach(Array(DanmakuController.colorChoices.enumerated()),
                    id: \.offset) { idx, choice in
                Button(choice.0) { selection.wrappedValue = idx }
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selection.wrappedValue == idx
                ? Theme.accent : Color.white.opacity(0.12),
                in: Capsule())
            }
        }
    }

    private func pickerRow(_ title: String, selection: Binding<Int>, labels: [String]) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.white)
            ForEach(Array(labels.enumerated()), id: \.offset) { idx, label in
                Button(label) { selection.wrappedValue = idx}
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selection.wrappedValue == idx
                ? Theme.accent : Color.white.opacity(0.12),
                in: Capsule())
            }
        }
    }

    private func animeRow(_ anime: DanmakuAnime) -> some View {
        Button {
            controller.pick(anime)
        } label: {
            HStack {
                VStack(alignment:.leading, spacing: 2) {
                    Text(anime.title).foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    let sub = [anime.typeDescription,
                    anime.episodeCount.map { "\($0) 集"}]
                    .compactMap { $0}.joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
                Spacer()
                if controller.pickingAnimeId == anime.id {
                    ProgressView().tint(.white)
                } else if controller.matchedAnimeId == anime.animeId,
                   controller.matchedBase == anime.base {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(controller.matchedAnimeId == anime.animeId
                        && controller.matchedBase == anime.base
            ? Theme.accent : Color.white.opacity(0.12),
            in: RoundedRectangle(cornerRadius: Theme.Radius.m))
        }
    }
}
