
import Foundation
import SwiftUI
import AetherKit

struct CatSite: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var type: Int?
    var api: String?
    var id: String { key }
    // Python 源站：key="py:<文件名>"（PySpiderSite 映射），
    // CatClient 五动作按此分流到 PythonCatClient，不打猫源 HTTP。
    var pyFileName: String? { PySpiderSite.fileName(fromKey: key) }
    // 继续观看/历史记录的 moduleId：cat|<base>|<key>|<api>|<name>
    // 旧版只存 cat|<base>|<key>|<name>，丢了 api，点进 detail 只能按
    // /spider/<key>/3 猜地址，站方 api 与此不一致/已变更即 404「站源不存在」。
    func historyModuleId(base: String) -> String {
        "cat|\(base)|\(key)|\(api ?? "")|\(name)"
    }
    // 解析历史 moduleId（新旧两格式都认）；currentBase 非空时优先用现行猫源地址，
    // 记录里的旧 base（换过猫源/节点地址）不再把请求打到已不存在的服务。
    static func fromHistory(moduleId: String, currentBase: String) -> (base: String, site: CatSite)? {
        let parts = moduleId.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "cat", parts.count >= 4 else { return nil }
        let base = currentBase.isEmpty ? parts[1] : currentBase
        // 新格式第 4 段是 api（空、/ 开头或 py:// Python 源）；
        // 旧记录站名含 | 时第 4 段是站名前半截，不误认
        if parts.count == 5, parts[3].isEmpty || parts[3].hasPrefix("/")
            || parts[3].hasPrefix("py://") {
            return (base, CatSite(key: parts[2], name: parts[4], type: 3,
                                  api: parts[3].isEmpty ? nil : parts[3]))
        }
        let name = parts[3...].joined(separator: "|")
        return (base, CatSite(key: parts[2], name: name, type: 3, api: nil))
    }
}
struct CatConfig: Codable {
    var video: Video?
    struct Video: Codable { var sites: [CatSite]? }
    var sites: [CatSite]?
}
struct CatList: Codable {
    var class_: [CatClass]?
    var list: [CatItem]?
    var page: Int?
    var pagecount: Int?
    // CatVod home 回 filters: {tid: [{key,name,value:[{n,v}]}]}（FEAT-05 二级筛选）
    var filters: [String: [CatFilter]]?
    enum CodingKeys: String, CodingKey { case class_ = "class", list, page, pagecount, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 主体字段形态异常仍抛错可见；filters 是可选增强，站方回 []/字符串等
        // 异常形态只丢筛选，不拖死整个 home/category 解码变空列表（FEAT-05）
        class_ = try c.decodeIfPresent([CatClass].self, forKey: .class_)
        list = try c.decodeIfPresent([CatItem].self, forKey: .list)
        page = try c.decodeIfPresent(Int.self, forKey: .page)
        pagecount = try c.decodeIfPresent(Int.self, forKey: .pagecount)
        filters = (try? c.decodeIfPresent([String: [CatFilter]].self, forKey: .filters)) ?? nil
        if filters?.isEmpty == true { filters = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(class_, forKey: .class_)
        try c.encodeIfPresent(list, forKey: .list)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encodeIfPresent(pagecount, forKey: .pagecount)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}
struct CatFilter: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var options: [Option]
    var id: String { key }
    struct Option: Codable, Identifiable, Hashable {
        var n: String
        var v: String
        var id: String { v + "|" + n }
        enum CodingKeys: String, CodingKey { case n, v, name, value }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            n = (try? c.decode(String.self, forKey: .n)) ?? (try? c.decode(String.self, forKey: .name)) ?? ""
            v = (try? c.decode(String.self, forKey: .v))
                ?? (try? c.decode(Int.self, forKey: .v)).map(String.init)
                ?? (try? c.decode(String.self, forKey: .value))
                ?? (try? c.decode(Int.self, forKey: .value)).map(String.init) ?? ""
            if n.isEmpty { n = v }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(n, forKey: .n); try c.encode(v, forKey: .v)
        }
    }
    enum CodingKeys: String, CodingKey { case key, name, value, options }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = (try? c.decode(String.self, forKey: .key)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? key
        options = (try? c.decode([Option].self, forKey: .value))
            ?? (try? c.decode([Option].self, forKey: .options)) ?? []
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
        try c.encode(options, forKey: .value)
    }
}
struct CatClass: Codable, Identifiable, Hashable {
    var type_id: String
    var type_name: String
    var type_pid: String?
    var children: [CatClass]?
    var id: String { type_id }
    enum CodingKeys: String, CodingKey { case type_id, type_name, type_pid, children }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type_id = (try? c.decode(String.self, forKey: .type_id))
            ?? (try? c.decode(Int.self, forKey: .type_id)).map(String.init) ?? ""
        type_name = (try? c.decode(String.self, forKey: .type_name)) ?? ""
        type_pid = (try? c.decode(String.self, forKey: .type_pid))
            ?? (try? c.decode(Int.self, forKey: .type_pid)).map(String.init)
        children = try? c.decodeIfPresent([CatClass].self, forKey: .children) ?? nil
        if children?.isEmpty == true { children = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type_id, forKey: .type_id)
        try c.encode(type_name, forKey: .type_name)
        try c.encodeIfPresent(type_pid, forKey: .type_pid)
        try c.encodeIfPresent(children, forKey: .children)
    }
}
struct CatItem: Codable, Identifiable, Hashable {
    var vod_id: String
    var vod_name: String
    var vod_pic: String?
    var vod_remarks: String?
    var vod_year: String?
    var vod_content: String?
    var vod_play_from: String?
    var vod_play_url: String?
    // 苹果 CMS 站方评分/豆瓣分（可选字段，站方不给则评分行明说暂无）
    var vod_score: String?
    var vod_douban_score: String?
    // 苹果 CMS 详情常见字段（演职员/类型/地区/语言/导演）：站方
    // detail 给了才解码展示，列表多不给；无则详情整段隐藏不编造
    // （1.2.0 片C 补，旧版详情演员段恒缺、元信息只有年份备注）
    var vod_actor: String?
    var vod_director: String?
    var vod_class: String?
    var vod_area: String?
    var vod_lang: String?
    var id: String { vod_id }
    // 列表 cell 身份：归属+id+封面+标题（见列表 ForEach 处）
    func catCellIdentity(owner: String) -> String {
        owner + "|" + vod_id + "|" + (vod_pic ?? "") + "|" + vod_name
    }
    enum CodingKeys: String, CodingKey {
        case vod_id, vod_name, vod_pic, vod_remarks, vod_year, vod_content, vod_play_from, vod_play_url
        case vod_score, vod_douban_score
        case vod_actor, vod_director, vod_class, vod_area, vod_lang
    }
    init(vod_id: String, vod_name: String, vod_pic: String?, vod_remarks: String?,
         vod_year: String?, vod_content: String?, vod_play_from: String?, vod_play_url: String?,
         vod_score: String? = nil, vod_douban_score: String? = nil,
         vod_actor: String? = nil, vod_director: String? = nil,
         vod_class: String? = nil, vod_area: String? = nil,
         vod_lang: String? = nil) {
        self.vod_id = vod_id; self.vod_name = vod_name; self.vod_pic = vod_pic
        self.vod_remarks = vod_remarks; self.vod_year = vod_year; self.vod_content = vod_content
        self.vod_play_from = vod_play_from; self.vod_play_url = vod_play_url
        self.vod_score = vod_score; self.vod_douban_score = vod_douban_score
        self.vod_actor = vod_actor; self.vod_director = vod_director
        self.vod_class = vod_class; self.vod_area = vod_area
        self.vod_lang = vod_lang
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vod_id = (try? c.decode(String.self, forKey: .vod_id))
            ?? (try? c.decode(Int.self, forKey: .vod_id)).map(String.init) ?? ""
        vod_name = (try? c.decode(String.self, forKey: .vod_name)) ?? ""
        vod_pic = try? c.decode(String.self, forKey: .vod_pic)
        vod_remarks = try? c.decode(String.self, forKey: .vod_remarks)
        vod_year = (try? c.decode(String.self, forKey: .vod_year))
            ?? (try? c.decode(Int.self, forKey: .vod_year)).map(String.init)
        vod_content = try? c.decode(String.self, forKey: .vod_content)
        vod_play_from = try? c.decode(String.self, forKey: .vod_play_from)
        vod_play_url = try? c.decode(String.self, forKey: .vod_play_url)
        vod_score = (try? c.decode(String.self, forKey: .vod_score))
            ?? (try? c.decode(Double.self, forKey: .vod_score)).map { String($0) }
        vod_douban_score = (try? c.decode(String.self, forKey: .vod_douban_score))
            ?? (try? c.decode(Double.self, forKey: .vod_douban_score)).map { String($0) }
        vod_actor = try? c.decode(String.self, forKey: .vod_actor)
        vod_director = try? c.decode(String.self, forKey: .vod_director)
        vod_class = try? c.decode(String.self, forKey: .vod_class)
        vod_area = try? c.decode(String.self, forKey: .vod_area)
        vod_lang = try? c.decode(String.self, forKey: .vod_lang)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(vod_id, forKey: .vod_id)
        try c.encode(vod_name, forKey: .vod_name)
        try c.encodeIfPresent(vod_pic, forKey: .vod_pic)
        try c.encodeIfPresent(vod_remarks, forKey: .vod_remarks)
        try c.encodeIfPresent(vod_year, forKey: .vod_year)
        try c.encodeIfPresent(vod_content, forKey: .vod_content)
        try c.encodeIfPresent(vod_play_from, forKey: .vod_play_from)
        try c.encodeIfPresent(vod_play_url, forKey: .vod_play_url)
        try c.encodeIfPresent(vod_score, forKey: .vod_score)
        try c.encodeIfPresent(vod_douban_score, forKey: .vod_douban_score)
        try c.encodeIfPresent(vod_actor, forKey: .vod_actor)
        try c.encodeIfPresent(vod_director, forKey: .vod_director)
        try c.encodeIfPresent(vod_class, forKey: .vod_class)
        try c.encodeIfPresent(vod_area, forKey: .vod_area)
        try c.encodeIfPresent(vod_lang, forKey: .vod_lang)
    }
}

final class CatClient {
    let base: String
    /// 回环基址一律归一到 CatNode 实际监听端口：catBase/历史记录里
    /// 存的旧端口（9988 被占改听 2334/10088 后）不再把请求打到死端口。
    /// 非回环（外部猫源服务）原样保留。
    init(base: String) {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        self.base = CatNode.isLoopbackBase(trimmed) ? CatNode.base : trimmed
    }
    private var isLoopback: Bool { CatNode.isLoopbackBase(base) }

    // POST 只认 .cannotConnectToHost（连接未建立、请求必未到达）：
    // .networkConnectionLost 等可能已到达服务端，重发会重复执行
    // play/init 等动作（监工退修）。GET 幂等可放宽连接类+超时。
    private static func isConnectionError(_ error: Error, isPost: Bool) -> Bool {
        guard let e = error as? URLError else { return false }
        if isPost { return e.code == .cannotConnectToHost }
        switch e.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .networkConnectionLost, .timedOut:
            return true
        default:
            return false
        }
    }

    /// 冷启动竞态 + 自愈重试：回环请求先等服务就绪（未启动就拉起、
    /// 启动中轮询 /check），连接类错误再等就绪重试，至多三次——
    /// 第三次打的是自愈后的实际端口。旧版一发连接拒绝就报
    /// 「猫源连接失败」，用户手动试三次、第三次服务起好才通。
    private func withReadyRetry<T>(isPost: Bool,
                                   _ op: (String) async throws -> T) async throws -> T {
        guard isLoopback else { return try await op(base) }
        if await CatNode.shared.running == false {
            _ = await CatNode.shared.ensureReady()
        }
        var lastError: Error?
        for attempt in 1...3 {
            do {
                return try await op(attempt == 1 ? base : CatNode.base)
            } catch {
                lastError = error
                guard attempt < 3,
                      Self.isConnectionError(error, isPost: isPost)
                else { throw error }
                CatClient.invalidateSitesCache()
                _ = await CatNode.shared.ensureReady(timeout: attempt == 1 ? 35 : 15)
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            }
        }
        throw lastError ?? JSError.message("猫源连接失败")
    }

    private func get(_ path: String) async throws -> Data {
        try await withReadyRetry(isPost: false) { effectiveBase in
            guard let url = URL(string: effectiveBase + path) else {
                throw JSError.message("猫源地址无效")
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            let (data, _) = try await URLSession.shared.data(for: req)
            return data
        }
    }
    // 站源是 POST JSON 协议（沙箱实测，GET 返回 404）
    private func postOnce(_ site: CatSite, _ action: String, _ body: [String: Any],
                          timeout: TimeInterval) async throws -> (Data, Int) {
        let api = site.api ?? "/spider/\(site.key)/3"
        // POST 只对 .cannotConnectToHost 重试（请求没到服务端）；其余可能已
        // 到达，不重发防 play 等动作重复执行
        return try await withReadyRetry(isPost: true) { effectiveBase in
            guard let url = URL(string: effectiveBase + api + "/" + action) else {
                throw JSError.message("猫源地址无效")
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = timeout
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
    // 按现行 /config 核对站源：先按 key、再按站名（key 改过时靠站名找回）。
    // 继续观看的旧记录只有 key/name、api 靠猜，站方 api 不一致即 404，必须先对表。
    func resolveSite(_ site: CatSite) async -> CatSite? {
        guard let live = try? await sites() else { return nil }
        return live.first { $0.key == site.key } ?? live.first { $0.name == site.name }
    }
    static var lastSiteError = ""
    private func post(_ site: CatSite, _ action: String, _ body: [String: Any],
                      timeout: TimeInterval = 60) async throws -> Data {
        // api 缺失（旧记录）先对表拿真 api，不猜 /spider/<key>/3
        var effective = site
        if effective.api == nil, let live = await resolveSite(site) { effective = live }
        let (data, status) = try await postOnce(effective, action, body, timeout: timeout)
        guard status == 404 else { return data }
        // 404 可能是记录里的 api 已变更：对表后 api 不同则用现行 api 重试一次
        if let live = await resolveSite(site) {
            if live.api != effective.api {
                let (retry, retryStatus) = try await postOnce(live, action, body, timeout: timeout)
                if retryStatus != 404 { return retry }
            }
            return data // 站源在现行配置里，404 是条目/动作问题，交调用方原样处理
        }
        // 站源已不在现行配置（下线/改名/换脚本）：明确报错，不再把 404 回包当详情空 list
        let msg = "站源不存在：「\(site.name)」已不在当前猫源配置中"
        CatClient.lastSiteError = msg
        throw JSError.message(msg)
    }
    // /config 短缓存：旧记录每次 post 都要对表，detail 多形态试探不能每发都拉配置
    private static var sitesCache: [String: (Date, [CatSite])] = [:]
    private static let sitesCacheLock = NSLock()
    static func invalidateSitesCache() {
        sitesCacheLock.lock()
        sitesCache.removeAll()
        sitesCacheLock.unlock()
    }
    /// Python 源分流：站是 py 站回对应 PythonCatClient，非 py
    /// 回 nil 走猫源 HTTP；py 文件已删/停用抛人话错，不回退猫源
    /// 猜地址（key 带 py: 前缀猫源配置里不存在，猜必 404）。
    private func pyClient(for site: CatSite) throws -> PythonCatClient? {
        guard site.pyFileName != nil else { return nil }
        guard let path = PySpiderSite.spiderPath(forKey: site.key) else {
            throw JSError.message(
                "Python 源「\(site.pyFileName ?? site.name)」已停用或删除，在设置「Python 源」里启用后重试")
        }
        return PythonCatClient(spiderPath: path)
    }
    func sites() async throws -> [CatSite] {
        // 启用的 Python 源并入站表（猫源首页/全局搜索同表消费）；
        // py 站不进 30 秒缓存，启用/停用即时生效。
        let pySites = PySpiderSite.enabledSites()
        CatClient.sitesCacheLock.lock()
        let cached = CatClient.sitesCache[base]
        CatClient.sitesCacheLock.unlock()
        if let cached, Date().timeIntervalSince(cached.0) < 30 {
            return cached.1 + pySites
        }
        do {
            let data = try await get("/config")
            let cfg = try JSONDecoder().decode(CatConfig.self, from: data)
            let list = (cfg.video?.sites ?? cfg.sites ?? []).filter { ($0.type ?? 3) == 3 }
            CatClient.sitesCacheLock.lock()
            CatClient.sitesCache[base] = (Date(), list)
            CatClient.sitesCacheLock.unlock()
            return list + pySites
        } catch {
            // 猫源 Node 没起/地址无效时 py 源不陪葬：有 py 站先
            // 回 py 站表（猫源站缺席记日志），无 py 才抛原错。
            guard !pySites.isEmpty else { throw error }
            NSLog("[CatSites] config failed, py-only sites=%d", pySites.count)
            return pySites
        }
    }
    // 封面归一化：猫源 vod_pic 形态杂——相对路径、协议相对 //cdn、带 @Referer 后缀、
    // 回环代理地址（spider 按 TVBox 本地服务端口拼的 127.0.0.1:<旧端口>/proxy?…，
    // 本机 Node 在 base 端口，不改写必连不上）。入口统一归一化，列表/详情/历史存的都是可用地址。
    func normalizePic(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        // Python 源 localProxy 已改写的本地端点原样保留：下面回环
        // 改写会把 127.0.0.1:<py端口>/pyproxy/… 误改到猫源端口。
        if t.contains("/pyproxy/") { return t }
        // 后缀标记取最早出现者（与 PosterImage.parse 同口径）：旧版按
        // Referer→UA→Cookie→Origin 顺序找，UA 在 Referer 前时把
        // @User-Agent=… 留在 URL 本体里，地址解析失败封面空白
        var suffix = ""
        let markers = ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="]
        if let r = markers.compactMap({ t.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            suffix = String(t[r.lowerBound...]); t = String(t[..<r.lowerBound])
        }
        if t.hasPrefix("//") { t = "https:" + t }
        // 含空格/中文先编码再判回环/相对：旧版 URL(string:) 直吃，
        // 相对中文路径与回环代理中文路径都解析不出、原样落占位。
        // 编码/相对解析复用 PosterImage.makeURL 单源，不另写一套
        if let u = PosterImage.makeURL(t, baseURL: nil), u.scheme != nil {
            // 原串已是合法绝对地址则不改写形态（历史/缓存键稳定），
            // 只有编码修复过的才落归一串
            if URL(string: t)?.scheme == nil { t = u.absoluteString }
            if let host = u.host, host == "127.0.0.1" || host == "localhost",
               let baseURL = URL(string: base), baseURL.host != host || baseURL.port != u.port {
                var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
                c?.scheme = baseURL.scheme; c?.host = baseURL.host; c?.port = baseURL.port
                if let fixed = c?.url { t = fixed.absoluteString }
            }
        } else if let u = PosterImage.makeURL(t, baseURL: base) {
            t = u.absoluteString
        }
        return t + suffix
    }
    private func normalize(_ list: CatList) -> CatList {
        var out = list
        out.list = list.list?.map { var it = $0; it.vod_pic = normalizePic(it.vod_pic); return it }
        return out
    }
    private func normalize(_ item: CatItem?) -> CatItem? {
        guard var it = item else { return nil }
        it.vod_pic = normalizePic(it.vod_pic); return it
    }
    func home(site: CatSite) async throws -> CatList {
        if let py = try pyClient(for: site) { return try await py.home() }
        _ = try? await post(site, "init", [:])
        let data = try await post(site, "home", [:])
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    func category(site: CatSite, tid: String, page: Int,
                  filters: [String: String] = [:]) async throws -> CatList {
        if let py = try pyClient(for: site) {
            return try await py.category(tid: tid, page: page, filters: filters)
        }
        // FEAT-05：真传用户选的二级筛选（旧版写死空字典，站方筛选永远不生效）
        let data = try await post(site, "category",
                                  ["id": tid, "page": page, "filter": true, "filters": filters])
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    static var lastDetailRaw = ""
    // detail 回包业务错误原样（error/message）：详情错误区上屏，
    // 不再只报通用文案盲查（Da小影 2026-12-22）
    static var lastDetailBusinessError = ""
    // 迷你详情缓存：folder 下钻贵（多组多叶），5 分钟内重进直接回，不再 30-40 秒串行等
    private static var detailCache: [String: (Date, CatItem)] = [:]
    private static let detailCacheLock = NSLock()
    func detail(site: CatSite, id: String,
                recordDiagnostic: Bool = true) async throws -> CatItem? {
        // Python 源：detailContent 直达，不走猫源多形态试探/
        // folder 下钻（那是猫包站形态，py 契约 ids 数组单发）；
        // 先分流再查缓存，源停用后不拿 5 分钟缓存冒充可用。
        if let py = try pyClient(for: site) {
            return try await py.detail(id: id)
        }
        let cacheKey = base + "|" + site.key + "|" + id
        Self.detailCacheLock.lock()
        let hit = Self.detailCache[cacheKey]
        Self.detailCacheLock.unlock()
        if let hit, Date().timeIntervalSince(hit.0) < 300 { return hit.1 }
        _ = try? await post(site, "init", [:], timeout: 15)
        if let item = try await detailDirect(site: site, id: id,
                                             recordDiagnostic: recordDiagnostic) {
            let out = normalize(item)
            if let out { Self.storeDetail(cacheKey, out) }
            return out
        }
        // folder 型站（迷你影视实锤 2026-12-18）：列表条目 vod_tag=folder，
        // detail 恒回 {"list":[]}，须 category(id=vod_id) 下钻：
        // 影片 folder → 网盘分组 folder（百度/夸克）→ 资源叶子，叶子 detail 才有播放串。
        let out = normalize(try await detailFolder(site: site, id: id))
        if let out { Self.storeDetail(cacheKey, out) }
        return out
    }
    private static func storeDetail(_ key: String, _ item: CatItem) {
        detailCacheLock.lock()
        if detailCache.count > 60 { detailCache.removeAll() }
        detailCache[key] = (Date(), item)
        detailCacheLock.unlock()
    }
    private func detailFolder(site: CatSite, id: String) async throws -> CatItem? {
        func folderList(_ fid: String) async -> [CatItem] {
            guard let data = try? await post(site, "category",
                    ["id": fid, "page": 1, "filter": true, "filters": [:] as [String: Any]], timeout: 15),
                  let list = (try? JSONDecoder().decode(CatList.self, from: data)).map { normalize($0) }?.list
            else { return [] }
            return list.filter { !$0.vod_id.isEmpty }
        }
        let first = await folderList(id)
        guard !first.isEmpty else { return nil }
        // 一级能再下钻的是分组，不能下钻的本身就是资源（归默认组）
        // 并行下钻一级分组（旧串行 16 组 × 最长 60s 是 30-40 秒主因），保序回填
        let heads = Array(first.prefix(16))
        var subs: [[CatItem]] = Array(repeating: [], count: heads.count)
        await withTaskGroup(of: (Int, [CatItem]).self) { group in
            for (i, g) in heads.enumerated() {
                group.addTask { (i, await folderList(g.vod_id)) }
            }
            for await (i, sub) in group { subs[i] = sub }
        }
        var groups: [(String, [CatItem])] = []
        var loose: [CatItem] = []
        for (i, g) in heads.enumerated() {
            let sub = subs[i]
            if sub.isEmpty { loose.append(g) } else { groups.append((g.vod_name, Array(sub.prefix(100)))) }
        }
        if !loose.isEmpty { groups.insert(("资源", loose), at: 0) }
        guard !groups.isEmpty else { return nil }
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "$", with: " ").replacingOccurrences(of: "#", with: " ")
        }
        // 叶子真 detail 并行预取（上限 30，旧串行逐个试是卡住主因）；
        // 失败/未登录合成资源集，详情页至少出资源列表，点播 play 报错可见
        let leafIds = Array(groups.flatMap { $0.1 }.prefix(30)).map { $0.vod_id }
        var leafURL: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for lid in leafIds {
                group.addTask {
                    let leaf = try? await self.detailDirect(site: site, id: lid, timeout: 12,
                                                            recordDiagnostic: false)
                    return (lid, leaf?.vod_play_url)
                }
            }
            for await (lid, u) in group {
                if let u, !u.isEmpty { leafURL[lid] = u.replacingOccurrences(of: "$$$", with: "#") }
            }
        }
        var flags: [String] = []
        var urls: [String] = []
        for (flag, resources) in groups {
            var eps: [String] = []
            for r in resources {
                if let u = leafURL[r.vod_id] { eps.append(u); continue }
                eps.append("\(clean(r.vod_name))$\(r.vod_id)")
            }
            if !eps.isEmpty { flags.append(clean(flag)); urls.append(eps.joined(separator: "#")) }
        }
        guard !urls.isEmpty else { return nil }
        return CatItem(vod_id: id, vod_name: "", vod_pic: nil, vod_remarks: nil,
                       vod_year: nil, vod_content: nil,
                       vod_play_from: flags.joined(separator: "$$$"),
                       vod_play_url: urls.joined(separator: "$$$"))
    }
    private func detailDirect(site: CatSite, id: String, timeout: TimeInterval = 20,
                              recordDiagnostic: Bool = true) async throws -> CatItem? {
        // 迷你影视类站 detail 入参/回包形态不一：id 字符串、id 数组各试，
        // 回包认 list/data 数组或顶层单对象
        var ids = [id]
        if let c = id.firstIndex(of: ":") { ids.append(String(id[id.index(after: c)...])) }
        for cand in ids {
            let std = cand.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            if let d = Data(base64Encoded: std + String(repeating: "=", count: (4 - std.count % 4) % 4)),
               let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                if let inner = o["id"] as? String { ids.append(inner) }
                else if let inner = o["id"] as? Int { ids.append(String(inner)) }
            }
        }
        var seenIds = Set<String>(); ids = ids.filter { seenIds.insert($0).inserted }
        // 入参形态：id 字符串 / id 数组 / 纯数字 id 数字形一发
        // （Da小影候选：spider 只认 JSON 数字 id 时字符串恒空）
        var bodies = ids.flatMap({ [["id": $0] as [String: Any],
                                    ["id": [$0]] as [String: Any]] })
        bodies += CatDetailPlay.numericIds(from: ids).map { ["id": $0] as [String: Any] }
        if recordDiagnostic {
            CatClient.lastDetailRaw = ""
            CatClient.lastDetailBusinessError = ""
        }
        for body in bodies {
            guard let data = try? await post(site, "detail", body, timeout: timeout) else { continue }
            if recordDiagnostic {
                CatClient.lastDetailRaw = String(decoding: data.prefix(400), as: UTF8.self)
            }
            if let item = (try? JSONDecoder().decode(CatList.self, from: data))?.list?.first,
               !(item.vod_play_url ?? "").isEmpty { return item }
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for key in ["list", "data"] {
                    if let arr = obj[key] as? [[String: Any]], let first = arr.first,
                       let d = try? JSONSerialization.data(withJSONObject: first),
                       let item = try? JSONDecoder().decode(CatItem.self, from: d),
                       !(item.vod_play_url ?? "").isEmpty { return item }
                }
                if obj["vod_play_url"] != nil,
                   let item = try? JSONDecoder().decode(CatItem.self, from: data),
                   !(item.vod_play_url ?? "").isEmpty { return item }
                // 原始字段直取：解码因某字段类型不符全灭、或播放串
                // 是数组/异名键时，仍拿归一播放串（CatDetailPlay 单源）
                if let (d, play) = CatDetailPlay.findPlay(in: obj) {
                    var item = CatItem(vod_id: id, vod_name: (d["vod_name"] as? String) ?? "",
                                       vod_pic: d["vod_pic"] as? String,
                                       vod_remarks: d["vod_remarks"] as? String,
                                       vod_year: nil, vod_content: d["vod_content"] as? String,
                                       vod_play_from: CatDetailPlay.playFrom(in: d),
                                       vod_play_url: play)
                    item.vod_id = id
                    return item
                }
                // 无播放串：业务错误原样留档上屏，不吞成通用文案
                if recordDiagnostic,
                   let e = CatDetailPlay.businessError(in: obj) {
                    CatClient.lastDetailBusinessError = e
                }
            }
        }
        return nil
    }
    func search(site: CatSite, keyword: String, page: Int, timeout: TimeInterval = 60) async throws -> CatList {
        if let py = try pyClient(for: site) {
            return try await py.search(keyword: keyword, page: page)
        }
        let data = try await post(site, "search", ["wd": keyword, "page": page], timeout: timeout)
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    struct PlayResult {
        var url: String
        var headers: [String: String] = [:]
        var danmaku: String?
        var variants: [(String, String)] = []
        var subtitles: [AetherExternalSubtitle] = []
        // 直播判定真实字段（旧版 play 回包 isLive/type/duration 全丢弃，
        // 入口只剩 URL 形态，裸 m3u8 直播漏判）：显式 > type > 流形态
        var isLive: Bool? = nil
        var type: String? = nil
        var duration: Double? = nil
    }
    func play(site: CatSite, flag: String, id: String) async throws -> PlayResult {
        // Python 源 playerContent；localProxy 形态播放址已在
        // PythonCatClient.play 内改写到本地端点再回。
        if let py = try pyClient(for: site) {
            return try await py.play(flag: flag, id: id)
        }
        let data = try await post(site, "play", ["flag": flag, "id": id])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // P1-宿1：非 JSON 不再拿集 id 当 URL 硬播；纯文本 http(s) 地址容忍，
            // 其余抛错进 error 态可重试（不回原始回包，防签名直链外泄）
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if (text.hasPrefix("http://") || text.hasPrefix("https://")),
               !text.contains(where: { $0.isWhitespace }) {
                return PlayResult(url: text)
            }
            throw JSError.message("猫源 play 返回非 JSON（\(data.count) 字节），无法解析播放地址")
        }
        var result = PlayResult(url: "")
        func liveField(_ keys: [String]) -> String? {
            for k in keys {
                if let v = obj[k] as? String, !v.isEmpty { return v }
                if let v = obj[k] as? NSNumber { return v.stringValue }
            }
            return nil
        }
        result.isLive = LiveClassifier.boolValue(firstOf: [
            liveField(["isLive"]), liveField(["is_live"]), liveField(["live"])])
        result.type = LiveClassifier.firstNonEmpty([
            liveField(["type"]), liveField(["streamType"])])
        result.duration = LiveClassifier.firstDuration([
            liveField(["duration"]), liveField(["durationSeconds"])])
        if let s = obj["url"] as? String {
            result.url = s
        } else if let arr = obj["url"] as? [Any] {
            // [清晰度名, 地址, 清晰度名, 地址...] 成对
            var pairs: [(String, String)] = []
            var i = 0
            while i + 1 < arr.count {
                pairs.append(("\(arr[i])", "\(arr[i + 1])"))
                i += 2
            }
            result.variants = pairs
            func sc(_ l: String) -> Int { let s = l.lowercased()
                    // 预览/试看/转码档时长常只有几分钟（云初令 4:00），永不默认选
                    if s.contains("预览") || s.contains("试看") || s.contains("转码") { return -1 }
                    // 用户定版：默认走代理（原画直连播不了/卡），代理档最高优先
                    if s.contains("代理") { return 9999 }
                    if s.contains("原画") || s.contains("蓝光") { return 4320 }
                    if s.contains("4k") || s.contains("2160") { return 2160 }
                    if s.contains("1080") || s.contains("超清") { return 1080 }
                    if s.contains("720") { return 720 }
                    return 0 }
                if let best = pairs.max(by: { sc($0.0) < sc($1.0) }) { result.url = best.1 }
        }
        if let h = (obj["header"] as? [String: Any]) ?? (obj["headers"] as? [String: Any]) {
            result.headers = h.mapValues { "\($0)" }
        }
        // danmaku 形态：字符串 / [字符串] / [{url|api}] / {url|api}，extra 与顶层同认
        func danmakuURL(_ v: Any?) -> String? {
            if let s = v as? String { return s.hasPrefix("http") ? s : nil }
            if let a = v as? [Any] {
                for el in a { if let u = danmakuURL(el) { return u } }
                return nil
            }
            if let d = v as? [String: Any] {
                return danmakuURL(d["url"]) ?? danmakuURL(d["api"])
            }
            return nil
        }
        result.danmaku = danmakuURL((obj["extra"] as? [String: Any])?["danmaku"])
            ?? danmakuURL(obj["danmaku"])
        // 外挂字幕形态：字符串 / [字符串] / [{url,label|name|title,headers}]，extra 与顶层同认
        func parseSubs(_ v: Any?) -> [AetherExternalSubtitle] {
            if let str = v as? String, let u = URL(string: str), u.scheme?.hasPrefix("http") == true {
                return [AetherExternalSubtitle(url: u)]
            }
            if let a = v as? [Any] { return a.flatMap { parseSubs($0) } }
            if let d = v as? [String: Any], let str = d["url"] as? String,
               let u = URL(string: str), u.scheme?.hasPrefix("http") == true {
                let label = (d["label"] as? String) ?? (d["name"] as? String) ?? (d["title"] as? String)
                let hdrs = ((d["headers"] as? [String: Any]) ?? (d["header"] as? [String: Any]))?.mapValues { "\($0)" }
                return [AetherExternalSubtitle(url: u, label: label, headers: hdrs)]
            }
            return []
        }
        result.subtitles = parseSubs((obj["extra"] as? [String: Any])?["subtitles"])
        if result.subtitles.isEmpty { result.subtitles = parseSubs(obj["subtitles"]) }
        if result.url.hasPrefix("push://") {
            result.url = String(result.url.dropFirst(7))
        }
        // 鸭鸭类站 play 回 base64(JSON{url,name}) 而非直链（测试平台 C8 实锤：
        // 选出地址非 http eyJ1cmwiOi...）：解包取内层 url，variants 同口径；
        // 解包后仍是网盘分享页（光鸭 /s/ 等）不是流，明确抛诊断不喂播放器
        // 黑屏——分享页转存解析无已证 API，不编造（真机/站方口径待定）。
        func unwrapPlayURL(_ raw: String) -> String {
            var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("push://") { t = String(t.dropFirst(7)) }
            for _ in 0..<3 {
                if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
                let std = t.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/")
                guard let d = Data(base64Encoded: std + String(
                        repeating: "=", count: (4 - std.count % 4) % 4)),
                      let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                      let inner = (o["url"] as? String) ?? (o["id"] as? String),
                      !inner.isEmpty, inner != t else { return t }
                t = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.hasPrefix("push://") { t = String(t.dropFirst(7)) }
            }
            return t
        }
        result.url = unwrapPlayURL(result.url)
        result.variants = result.variants.map { ($0.0, unwrapPlayURL($0.1)) }
        if let u = URL(string: result.url), let host = u.host?.lowercased(),
           (host.hasSuffix("guangyapan.com") || host.hasSuffix("guangya.com")),
           u.path.hasPrefix("/s/") {
            throw JSError.message("猫源 play 返回光鸭网盘分享页（非播放流），本站需分享解析/转存后才能播")
        }
        // 鸭鸭解包：play 回空且集 id=base64(JSON{url:光鸭分享链,fileId}) 时，
        // 客户端走光鸭分享解析（匿名 token→分享令牌→下载直链），不猜其它形态
        if result.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           result.variants.isEmpty,
           let gy = GuangyaShare.unpack(episodeId: id) {
            result.url = try await GuangyaShare.resolve(shareURL: gy.url, fileId: gy.fileId)
            result.headers = ["User-Agent": GuangyaShare.ua,
                              "Referer": "https://www.guangyapan.com/"]
            NSLog("[Guangya] unpack resolved fileId=%@", gy.fileId)
            return result
        }
        // P1-宿1：JSON 里无可用 url（且无 variants）抛错，不回空/集 id 硬播
        if result.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           result.variants.isEmpty {
            let msg = (obj["msg"] as? String) ?? (obj["message"] as? String)
            if let msg { NSLog("[CatPlay] no url msg=%@", JSModuleHost.sanitizeError(msg)) }
            throw JSError.message("没找到能播的地址，换一条线路试试")
        }
        return result
    }
}

// MARK: - 光鸭分享解析（鸭鸭集 id 解包）
// 链路（猫包 pancheck 段同口径）：匿名注册→分享令牌→分享下载直链。
// 无需用户登录；匿名 token 缓存 30 分钟防风控。失败抛带 msg 的错进 error 态。
enum GuangyaShare {
    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"
    private static var anonToken = ""
    // 设备标识与匿名注册同源复用；Did/Dt 头照猫包下载兜底实读形态补齐（B9 支持）
    private static let deviceId = UUID().uuidString
    private static var anonExpires = Date.distantPast
    static func unpack(episodeId: String) -> (url: String, fileId: String)? {
        var b64 = episodeId.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let url = obj["url"] as? String, url.contains("guangyapan.com/s/"),
              let fileId = (obj["fileId"] as? String)
                ?? (obj["fileId"] as? NSNumber).map({ $0.stringValue }),
              !fileId.isEmpty else { return nil }
        return (url, fileId)
    }
    private static func post(_ path: String, _ body: [String: Any],
                             token: String) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://api.guangyapan.com" + path)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.guangyapan.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://www.guangyapan.com", forHTTPHeaderField: "Origin")
        req.setValue(deviceId, forHTTPHeaderField: "Did")
        req.setValue("4", forHTTPHeaderField: "Dt")
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
    private static func dataField(_ obj: [String: Any], _ key: String) -> String {
        ((obj["data"] as? [String: Any])?[key] as? String) ?? ""
    }
    static func resolve(shareURL: String, fileId: String) async throws -> String {
        guard let r = shareURL.range(of: "/s/") else {
            throw JSError.message("光鸭分享链形态不对")
        }
        let shareId = String(shareURL[r.upperBound...])
            .split(whereSeparator: { "?#/ ".contains($0) }).first.map(String.init) ?? ""
        guard !shareId.isEmpty else { throw JSError.message("光鸭分享链缺 shareId") }
        if anonToken.isEmpty || Date() >= anonExpires {
            let obj = try await post("/misc/v1/anonymous_signup",
                                     ["deviceId": deviceId], token: "")
            anonToken = dataField(obj, "accessToken")
            anonExpires = Date().addingTimeInterval(1800)
            guard !anonToken.isEmpty else {
                throw JSError.message("光鸭匿名注册失败：\(obj["msg"] as? String ?? "无 token")")
            }
        }
        let shareObj = try await post("/userres/v1/get_share_access_token",
                                      ["shareId": shareId], token: anonToken)
        let shareToken = dataField(shareObj, "accessToken")
        guard !shareToken.isEmpty else {
            throw JSError.message("光鸭分享令牌失败：\(shareObj["msg"] as? String ?? "未知")")
        }
        let dlObj = try await post("/nd.bizuserres.s/v1/get_share_download_url",
                                   ["fileId": fileId, "accessToken": shareToken],
                                   token: anonToken)
        let url = dataField(dlObj, "downloadUrl")
        guard url.hasPrefix("http") else {
            throw JSError.message("光鸭下载直链失败：\(dlObj["msg"] as? String ?? "空地址")")
        }
        return url
    }
}

// MARK: - 猫源 UI 入口（旧版只有客户端无入口，死代码）

struct CatHomeView: View {
    let base: String
    @State private var sites: [CatSite] = []
    @State private var error: String?
    @State private var loading = true
    @State private var started = Date()
    @State private var loadGen = 0
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sites.isEmpty {
                // 四视频片A：旧版整页空白只有转圈无骨架；骨架行与真实
                // SourceRowCard 同高（图标56+上下 padding16），到齐不跳版
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(0..<8, id: \.self) { _ in
                            HStack(spacing: 14) {
                                SkeletonBlock(height: 56, radius: Theme.Radius.l)
                                    .frame(width: 56)
                                VStack(alignment: .leading, spacing: 6) {
                                    SkeletonBlock(height: 16).frame(width: 140)
                                    SkeletonBlock(height: 12).frame(width: 90)
                                }
                                Spacer()
                            }
                            .padding(Theme.Space.l)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.xl)
                                .stroke(Theme.separator, lineWidth: 1))
                        }
                    }
                    .padding(16)
                }
                .overlay(alignment: .bottom) {
                    TimelineView(.periodic(from: started, by: 1)) { ctx in
                        SkeletonWaitIndicator(
                            elapsed: max(0, Int(ctx.date.timeIntervalSince(started))),
                            onRetry: { started = Date(); Task { await load() } })
                    }
                    .id(started)
                }
            } else if let error, sites.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else if sites.isEmpty {
                // 连接成功但配置无站源：旧版空 List 整页空白
                EmptyListView(title: "暂无猫源站",
                              subtitle: "暂时没有可用的猫源站，可重新加载",
                              actionLabel: "重新加载") {
                    Task { await load() }
                }
            } else {
                // 纯文字列表改来源卡（与模块/Emby SourceRowCard 同规格）：
                // 站方无图标字段，用首字渐变图标位占位，不再纯文字无图标
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(sites) { site in
                            NavigationLink { CatSiteView(base: base, site: site) } label: {
                                SourceRowCard(
                                    title: site.name.isEmpty ? site.key : site.name,
                                    subtitle: site.pyFileName.map {
                                        "Python 源 · \($0)"
                                    } ?? (site.key == site.name
                                        ? "猫源站" : "猫源站 · \(site.key)")) {
                                    ZStack {
                                        // 猫源站图标走 catGradient 橙（BUG-43），
                                        // 旧版误用模块色与 Hamo 来源卡撞色
                                        Theme.catGradient
                                        Text(siteInitial(site))
                                            .font(.title3.bold()).foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle("猫源")
        .navigationBarTitleDisplayMode(.inline)
        .task { if sites.isEmpty { await load() } }
    }
    private func siteInitial(_ site: CatSite) -> String {
        let name = site.name.trimmingCharacters(in: .whitespaces)
        let source = name.isEmpty ? site.key : name
        return source.first.map { String($0).uppercased() } ?? "猫"
    }
    private func load() async {
        // 骨架 8 秒重试与首拉并发:旧回包不盖新请求、不提前关骨架
        loadGen += 1; let gen = loadGen
        loading = true; error = nil; started = Date()
        do {
            let s = try await CatClient(base: base).sites()
            guard gen == loadGen else { return }
            sites = s
        } catch {
            guard gen == loadGen else { return }
            NSLog("[CatHome] load failed err=%@", String(describing: error))
            self.error = "猫源连不上，稍后再试"
        }
        if gen == loadGen { loading = false }
    }
}

struct CatSiteView: View {
    let base: String
    let site: CatSite
    @State private var classes: [CatClass] = []
    @State private var items: [CatItem] = []
    @State private var selected: CatClass?
    // FEAT-05 二级：子分类（children/type_pid 树）+ home filters 筛选
    @State private var selectedChild: CatClass?
    @State private var filterDefs: [String: [CatFilter]] = [:]
    @State private var selectedFilters: [String: String] = [:]
    // 筛选默认折叠（片C）：6 行筛选固定占上半屏，只留折叠条一行点开才展
    @State private var filterExpanded = false
    private var filterSummary: String {
        activeFilterDefs.compactMap { f -> String? in
            guard let v = selectedFilters[f.key], !v.isEmpty,
                  let opt = f.options.first(where: { $0.v == v }),
                  !["全部", "不限", "默认"].contains(opt.n) else { return nil }
            return "\(f.name):\(opt.n)"
        }.joined(separator: "·")
    }
    private var roots: [CatClass] {
        let ids = Set(classes.map { $0.type_id })
        let r = classes.filter { c in
            guard let pid = c.type_pid, !pid.isEmpty, pid != "0" else { return true }
            return !ids.contains(pid)
        }
        return r.isEmpty ? classes : r
    }
    private func childrenOf(_ root: CatClass) -> [CatClass] {
        if let ch = root.children, !ch.isEmpty { return ch }
        return classes.filter { $0.type_pid == root.type_id }
    }
    private var effectiveClass: CatClass? { selectedChild ?? selected }
    private var activeFilterDefs: [CatFilter] {
        guard let eff = effectiveClass else { return [] }
        return filterDefs[eff.type_id] ?? (selected.flatMap { filterDefs[$0.type_id] } ?? [])
    }
    @State private var page = 1
    @State private var loading = true // 首帧骨架，不空页白闪（L-007）
    @State private var keyword = ""
    // 分页/搜索/分类共用 items+page，必须 generation 隔离：旧回包不覆盖新列表
    @State private var listGen = 0
    @State private var searching = false
    @State private var hasMore = false
    @State private var searchKeyword = ""
    // 首页态分区标题显「推荐」，不误标首个分类名（loadHome 预选首分类只为高亮）
    @State private var homeMode = true
    // 切分类闪旧（与模块页同口径）：标题认条目归属、switching 同步压暗禁点、
    // 回顶等回包；失败保留旧条目并明说，不冒充新分类
    @State private var itemsOwnerTitle = "推荐"
    @State private var switching = false
    @State private var pendingScrollTop = false
    @State private var listError = false
    // 列表失败人话（Python 源 spider 报错/运行时缺失原样上屏，
    // 旧版 try? 全吞只剩通用文案，真机无法定点）
    @State private var listErrorMessage: String?
    @Namespace private var chipNS
    var body: some View {
        VStack(spacing: 0) {
            if !classes.isEmpty {
                VStack(spacing: 0) {
                    mergedChipRow
                    if !activeFilterDefs.isEmpty {
                        FilterCollapseBar(expanded: $filterExpanded, summary: filterSummary)
                    }
                    if filterExpanded && !activeFilterDefs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(activeFilterDefs) { f in
                                HStack(alignment: .center, spacing: 8) {
                                    Text(f.name).font(.caption.bold()).foregroundStyle(.secondary)
                                        .frame(width: 44, alignment: .leading)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(f.options) { opt in
                                                Button(opt.n) {
                                                    switching = true; pendingScrollTop = true; listError = false; page = 1
                                                    withAnimation(Theme.Motion.base) {
                                                        selectedFilters[f.key] = opt.v
                                                    }
                                                    Task { await loadCategory(reset: true) }
                                                }
                                                .font(.subheadline)
                                                .padding(.horizontal, 12).padding(.vertical, 6)
                                                .background {
                                                    if (selectedFilters[f.key] ?? "") == opt.v {
                                                        Capsule().fill(Theme.accent)
                                                            .matchedGeometryEffect(id: "cat-filter-\(f.key)", in: chipNS)
                                                    } else {
                                                        Capsule().fill(Theme.accentSoft)
                                                    }
                                                }
                                                .foregroundStyle((selectedFilters[f.key] ?? "") == opt.v ? .white : .primary)
                                                .buttonStyle(PressableButtonStyle())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 10)
                        .animation(nil, value: effectiveClass?.id)
                    }
                }
                .background(Theme.card)
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.separator).frame(height: 1) }
            }
            // 切分类/搜索细进度：固定 4pt 槽位常驻防插入/移除跳版（与模块页同口径）
            Color.clear.frame(height: 4)
                .overlay {
                    if loading && !items.isEmpty {
                        ProgressView().progressViewStyle(.linear).tint(Theme.accent)
                    }
                }
            if listError, !items.isEmpty, !loading {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text("加载失败，仍显示「\(itemsOwnerTitle)」").font(.caption).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("重试") {
                        switching = true; listError = false
                        Task { await retryCurrent() }
                    }
                    .font(.caption.bold())
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(Theme.card)
            }
            if loading && items.isEmpty {
                // 猫源首进骨架（旧版只有空网格+页脚转圈，整页空白 L-007）；
                // 分类已回包时真实 chip 行在上方，骨架不再叠第二行 chip 占位
                HomeSkeletonView(onRetry: { Task { await retryCurrent() } },
                                 showChipPlaceholder: classes.isEmpty,
                                 textReserve: 54, resetKey: listGen,
                                 fixedColumns: 3)
            } else if listError, items.isEmpty, !loading {
                // 首进失败整页空白无重试（自审P0）：错误横幅被
                // !items.isEmpty挡掉，空态须有文案+重试认上下文
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text(listErrorMessage ?? "加载失败，源站可能较慢或不可用").font(.footnote)
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("重试") { Task { await retryCurrent() } }
                }
                Spacer()
            } else if items.isEmpty && !switching {
                // 成功回包但为空（分类无内容/搜索无结果/首页无推荐无分类）：
                // 旧版落空网格整页空白；认上下文给出口（与模块页同口径）
                if searching {
                    EmptyListView(icon: "magnifyingglass", title: "无搜索结果",
                                  subtitle: "换个关键词试试，或返回首页",
                                  actionLabel: "返回首页") {
                        keyword = ""
                        Task { await loadHome() }
                    }
                } else {
                    EmptyListView(title: homeMode ? "暂无内容" : "该分类暂无内容",
                                  subtitle: "这里暂时没有内容，可重试或换个分类") {
                        Task { await retryCurrent() }
                    }
                }
            } else {
            ScrollViewReader { proxy in
            ScrollView {
                Color.clear.frame(height: 1).id("top")
                if !items.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(itemsOwnerTitle)
                            .font(.title3.bold())
                        Text("\(items.count)").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.top, 12)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)], spacing: 16) {
                    ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                        NavigationLink { CatDetailView(base: base, site: site, item: item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear
                                    .aspectRatio(0.72, contentMode: .fit)
                                    .overlay { PosterImage(urlString: item.vod_pic, baseURL: base) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                // 标题两行+备注一行常驻预留（与骨架 textReserve 54
                                // 同高）：旧版标题行数/备注有无决定行高，骨架→内容
                                // 与翻页追加整行跳版
                                Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
                                Text(item.vod_remarks.flatMap { $0.isEmpty ? nil : $0 } ?? " ")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        // 身份键带归属+封面+标题：旧版 ForEach 只认 vod_id，
                        // 同 id 跨分类/换图复用旧 cell 残留旧封面状态；
                        // 归属变整格重建，分页 append 归属/内容不变不重建
                        .id(item.catCellIdentity(owner: itemsOwnerTitle))
                        .onAppear {
                            // 提前 9 条触发；首页态走 continueHome 先探首分类重合度再续拉
                            // （旧版首页禁续拉，推荐第一批滚到底停死；直接 append 第 2 页又会串台），
                            // 搜索走自己的分页（旧版搜索只拉第一页）
                            guard idx >= items.count - 9, hasMore, !loading else { return }
                            if searching { Task { await search(reset: false) } }
                            else if homeMode { Task { await continueHome() } }
                            else { Task { await loadCategory(reset: false) } }
                        }
                    }
                }.padding(16)
                // 切分类旧内容全隐（旧 0.35 压暗+骨架层 0.92 半透明背景，
                // 旧封面/旧标题「推荐 N」透骨架残影数秒，真机实锤）；
                // 失败 switching 落 false 旧条目原样恢复+错误横幅，不丢
                .allowsHitTesting(!switching)
                if loading { ProgressView().padding(.bottom, 20) }
                else if hasMore {
                    // 页脚兜底含首页态：自动触发失效可手动续拉，不停在第一批
                    Button("加载更多") {
                        Task {
                            if searching { await search(reset: false) }
                            else if homeMode { await continueHome() }
                            else { await loadCategory(reset: false) }
                        }
                    }
                    .padding(.bottom, 20)
                }
            }
            // 切分类骨架层（补-11，与模块页同口径）：switching 期叠
            // 骨架（秒数+细进度常驻），不只压暗旧内容
            // 整表同隐（含标题行「推荐 N」）：旧版只隐网格，
            // 标题行/页脚在骨架边缘残留（监工FAIL猫残留）
            .opacity(switching ? 0 : 1)
            .animation(nil, value: switching)
            .overlay {
                if switching {
                    HomeSkeletonView(onRetry: { Task { await retryCurrent() } },
                                     showChipPlaceholder: false,
                                     textReserve: 54, resetKey: listGen,
                                     fixedColumns: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // 不透明全覆盖：骨架块本身 surfaceMuted=黑 0.10
                        // 半透明，背景再 0.92 必然透出下层旧网格/旧标题
                        .background(Theme.bg)
                }
            }
            .onChange(of: switching) { now in
                if !now && pendingScrollTop {
                    pendingScrollTop = false
                    proxy.scrollTo("top", anchor: .top)
                }
            }
            }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(site.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $keyword, prompt: "搜索")
        .onSubmit(of: .search) {
            switching = true; pendingScrollTop = true; listError = false
            Task { await search(reset: true) }
        }
        .task { if items.isEmpty { await loadHome() } }
    }
    // 分类+子分类合并一行横滚（补-10）：旧版双 chip 行占两行高、
    // 子分类出现/消失整页跳版；子分类接分类后以分隔线分段。
    // chip 行不套横滚吸附（变宽 chip 吸附停位半截）。
    // 只让选中高亮滑动进动画事务,其余状态同帧无动画落地(与模块页同口径)
    private func chipButton(_ title: String, active: Bool, slideId: String,
                            select: @escaping () -> Void,
                            after: @escaping () -> Void) -> some View {
        Button(title) {
            withAnimation(Theme.Motion.base) { select() }
            after()
        }
        .font(.subheadline.bold())
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background {
            // 选中高亮在 chip 间滑动（与模块页同口径）
            if active {
                Capsule().fill(Theme.accent)
                    .matchedGeometryEffect(id: slideId, in: chipNS)
            } else {
                Capsule().fill(Theme.accentSoft)
                    .overlay(Capsule().stroke(Theme.chipBorder, lineWidth: 1))
            }
        }
        .foregroundStyle(active ? .white : .primary)
        .buttonStyle(PressableButtonStyle())
    }
    @ViewBuilder private var mergedChipRow: some View {
        let kids = selected.map { childrenOf($0) } ?? []
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(roots.enumerated()), id: \.offset) { i, root in
                        chipButton(root.type_name, active: selected?.id == root.id,
                                   slideId: "cat-root",
                                   select: { selected = root }) {
                            switching = true; pendingScrollTop = true; listError = false
                            selectedChild = nil; selectedFilters = [:]
                            filterExpanded = false; page = 1
                            Task { await loadCategory(reset: true) }
                        }
                        .id(i)
                    }
                    if !kids.isEmpty {
                        Rectangle().fill(Theme.separator)
                            .frame(width: 1, height: 18)
                        Group {
                            chipButton("全部", active: selectedChild == nil,
                                       slideId: "cat-child",
                                       select: { selectedChild = nil }) {
                                switching = true; pendingScrollTop = true; listError = false
                                selectedFilters = [:]; filterExpanded = false; page = 1
                                Task { await loadCategory(reset: true) }
                            }
                            ForEach(kids) { kid in
                                chipButton(kid.type_name,
                                           active: selectedChild?.id == kid.id,
                                           slideId: "cat-child",
                                           select: { selectedChild = kid }) {
                                    switching = true; pendingScrollTop = true; listError = false
                                    selectedFilters = [:]; filterExpanded = false; page = 1
                                    Task { await loadCategory(reset: true) }
                                }
                            }
                        }
                        .animation(nil, value: selected?.id)
                    }
                }
                .padding(.horizontal, Theme.Space.m).padding(.vertical, 8)
            }
            .onChange(of: roots.firstIndex(where: { $0.id == selected?.id })) { idx in
                if let idx {
                    withAnimation(Theme.Motion.base) { proxy.scrollTo(idx, anchor: .leading) }
                }
            }
        }
    }
    private func retryCurrent() async {
        listError = false
        if searching { await search(reset: true) }
        else if !homeMode, effectiveClass != nil { await loadCategory(reset: true) }
        else { await loadHome() }
    }
    private func loadHome() async {
        homeMode = true
        searching = false
        hasMore = false
        page = 1
        listGen += 1; let gen = listGen
        loading = true
        if !items.isEmpty { switching = true }
        listError = false
        listErrorMessage = nil
        let homeResult: CatList?
        do {
            homeResult = try await CatClient(base: base).home(site: site)
        } catch {
            if gen == listGen { listErrorMessage = error.localizedDescription }
            homeResult = nil
        }
        if let r = homeResult {
            guard gen == listGen else { return }
            classes = r.class_ ?? []
            if let f = r.filters, !f.isEmpty { filterDefs = f }
            items = r.list ?? []
            itemsOwnerTitle = "推荐"
            selected = roots.first
            selectedChild = nil
            // 首页有条目且有分类即可续拉（continueHome 接首分类分页）；
            // 无分类站 home 即全部，协议无分页入口，hasMore 保持 false
            hasMore = !items.isEmpty && selected != nil
            if items.isEmpty, selected != nil {
                // 首页无推荐时落首分类第一页，分页由 loadCategory 接管
                loading = false
                await loadCategory(reset: true)
                return
            }
        } else if gen == listGen {
            listError = true
        }
        if gen == listGen { loading = false; switching = false }
    }
    // 首页续拉（BUG-24 片B，猫源同查）：home 只回推荐第一批、无分页语义，
    // 旧版 homeMode 禁续拉+藏页脚，首页滚到底停死。先探首分类第 1 页重合度：
    // 首页即该分类第一页则接第 2 页 append；不重合（精选推荐）切分类全表第一页，
    // 不把分类第 2 页混进推荐列表串台。失败留首页态、hasMore 保留可重试，不跳页。
    private func continueHome() async {
        guard let cls = effectiveClass, !loading else { return }
        listGen += 1; let gen = listGen
        loading = true
        let client = CatClient(base: base)
        if let first = try? await client.category(site: site, tid: cls.type_id, page: 1,
                                                  filters: selectedFilters) {
            guard gen == listGen else { return }
            if let f = first.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
            var seenFirst = Set<String>()
            let firstItems = (first.list ?? []).filter { seenFirst.insert($0.id).inserted }
            if firstItems.isEmpty {
                hasMore = false
            } else {
                let known = Set(items.map { $0.id })
                let overlap = firstItems.filter { known.contains($0.id) }.count
                if overlap * 2 >= firstItems.count && items.count >= firstItems.count {
                    if let second = try? await client.category(site: site, tid: cls.type_id, page: 2,
                                                               filters: selectedFilters) {
                        guard gen == listGen else { return }
                        if let f = second.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
                        var seenSecond = known
                        let fresh = (second.list ?? []).filter { seenSecond.insert($0.id).inserted }
                        items += fresh
                        homeMode = false
                        page = 2
                        hasMore = !fresh.isEmpty
                        if let pc = second.pagecount, pc > 0, page >= pc { hasMore = false }
                    }
                    // 第 2 页失败：不改 homeMode/page，页脚重试重新探，不跳页
                } else {
                    items = firstItems
                    itemsOwnerTitle = cls.type_name
                    homeMode = false
                    page = 1
                    hasMore = true
                    if let pc = first.pagecount, pc > 0, page >= pc { hasMore = false }
                }
            }
        }
        if gen == listGen { loading = false }
    }
    private func loadCategory(reset: Bool) async {
        guard let selected = effectiveClass else { switching = false; return }
        // reset（切分类）不被在飞请求吞掉：新 generation 作废旧回包；分页则防重入
        if !reset && loading { return }
        listGen += 1; let gen = listGen
        homeMode = false
        searching = false
        loading = true
        if reset { page = 1; switching = true } else { page += 1 }
        let reqPage = page
        let categoryResult: CatList?
        do {
            categoryResult = try await CatClient(base: base).category(
                site: site, tid: selected.type_id, page: reqPage,
                filters: selectedFilters)
        } catch {
            if gen == listGen { listErrorMessage = error.localizedDescription }
            categoryResult = nil
        }
        if let r = categoryResult {
            guard gen == listGen else { return }
            if let f = r.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
            let list = r.list ?? []
            if reset {
                items = list
                hasMore = !list.isEmpty
                itemsOwnerTitle = selected.type_name
                listError = false
            } else {
                let fresh = list.filter { n in !items.contains { $0.id == n.id } }
                items += fresh
                hasMore = !fresh.isEmpty
            }
            // 站方给了总页数就按它停，不多打空页
            if let pc = r.pagecount, pc > 0, reqPage >= pc { hasMore = false }
        } else if gen == listGen {
            if reset { listError = true } else { page = max(1, page - 1) }
        }
        if gen == listGen { loading = false; if reset { switching = false } }
    }
    private func search(reset: Bool) async {
        if reset {
            let kw = keyword.trimmingCharacters(in: .whitespaces)
            guard !kw.isEmpty else { switching = false; return }
            searchKeyword = kw
            page = 1
        } else {
            guard searching, hasMore, !loading, !searchKeyword.isEmpty else { return }
            page += 1
        }
        listGen += 1; let gen = listGen
        homeMode = false
        searching = true
        loading = true
        if reset { switching = true }
        let reqPage = page
        let searchResult: CatList?
        do {
            searchResult = try await CatClient(base: base).search(
                site: site, keyword: searchKeyword, page: reqPage)
        } catch {
            if gen == listGen { listErrorMessage = error.localizedDescription }
            searchResult = nil
        }
        if let r = searchResult {
            guard gen == listGen else { return }
            let list = r.list ?? []
            if reset {
                items = list
                hasMore = !list.isEmpty
                itemsOwnerTitle = "搜索结果"
                listError = false
            } else {
                let fresh = list.filter { n in !items.contains { $0.id == n.id } }
                items += fresh
                hasMore = !fresh.isEmpty
            }
            if let pc = r.pagecount, pc > 0, reqPage >= pc { hasMore = false }
        } else if gen == listGen {
            if reset { listError = true } else { page = max(1, page - 1) }
        }
        if gen == listGen { loading = false; if reset { switching = false } }
    }
}

struct CatDetailView: View {
    let base: String
    let site: CatSite
    let item: CatItem
    @State private var detail: CatItem?
    @State private var playURL: String?
    @State private var playHeaders: [String: String] = [:]
    @State private var playDanmaku: String? = nil
    @State private var playSubtitles: [AetherExternalSubtitle] = []
    @State private var playVariants: [(String, String)] = []
    @State private var playIsLive: Bool? = nil
    @State private var playType: String? = nil
    @State private var playDuration: Double? = nil
    @State private var playTitle = ""
    @State private var groupIndex = -1
    // 九段模板选集：选中集 key（集号优先、无集号按集名），资源区按此过滤
    @State private var selectedEpisodeKey: String?
    @State private var episodeRange = -2  // 选集区间，-2 未初始化定位已选集
    // 猫源全量档位折叠态：nil=默认只展开第一档大组，用户点过后以集合为准
    @State private var expandedCatDriveGroups: Set<String>?
    // 资源画质 tab（与模块/Emby 详情同口径，QualityTabBar 绑定）
    @State private var qualityTab = "全部"
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedResourceId: String?
    @ObservedObject private var watchlist = WatchlistStore.shared
    @State private var detailError: String?
    // detail 失败诊断（原始回包脱敏截断）：错误区上屏可选中复制，
    // 真机定点回包形态，不再只进 NSLog 盲查
    @State private var detailDiagnostic: String?
    @State private var detailLoading = true
    @State private var detailStarted = Date()
    @State private var detailGen = 0
    // 点资源立即转场解析页（BUG-22）：不等 play 接口回来才弹播放页
    @State private var resolvingTitle: String? = nil
    @State private var resolvingEp: (String, String, String)? = nil
    @State private var playError: String? = nil   // P1-宿1：解析失败 error 态，可重试
    @State private var resolveGen = 0
    // 继续观看旧记录的站源可能已下线/改名：loadDetail 对表或按标题搜回后，
    // 后续 play/切集/历史更新都走找回的站源与条目 id（进度 key 仍用原记录保续播）
    @State private var activeSite: CatSite?
    @State private var activeItemId: String?
    private var effSite: CatSite { activeSite ?? site }
    private var effItemId: String { activeItemId ?? item.vod_id }
    // 详情图优先、空则回列表图：folder 型 detail 合成条目 vod_pic=nil、
    // 部分站 detail 不回图，旧版 (detail ?? item).vod_pic 用空图盖掉列表图，
    // 详情/资源行/继续观看全占位
    private var effectivePic: String? {
        LiveClassifier.firstNonEmpty([detail?.vod_pic, item.vod_pic])
    }
    // 标题详情优先、空则回列表：旧版恒认 item.vod_name，folder
    // 合成条目/列表名为空时详情已回真名头图仍空白（同 effectivePic）
    private var effectiveTitle: String {
        LiveClassifier.firstNonEmpty([detail?.vod_name, item.vod_name]) ?? ""
    }
    // 猫源入口直播判定单一口径 LiveClassifier（集数不参与）：play 回包
    // 显式 isLive > type > 时长点播实锤（.flv 点播纠回）> 流形态
    // （rtmp/rtsp/.flv，m3u8 须 duration<=0 哨兵）> 线路名/集名/备注
    // 段级兜底。裸 m3u8 不断言直播（点播 m3u8 占多数，断言即全锁
    // 倍速/选集），交 DirectPlayerPage 预探 ENDLIST 实锤翻直播；
    // 旧版只认 URL 形态，play 自报与线路「直播」标记全漏。
    private func catEntryIsLive(url: String) -> Bool {
        if let v = playIsLive { return v }
        if let v = LiveClassifier.typeIndicatesLive(playType) { return v }
        if let d = playDuration, d > 0 { return false }
        if LiveClassifier.urlIndicatesLive(url, duration: playDuration) { return true }
        let flag = groups.indices.contains(groupIndex) ? groups[groupIndex].0 : ""
        let remarks = (detail ?? item).vod_remarks
        return LiveClassifier.nameIndicatesLive(flag)
            || (flag.hasPrefix("直播") && !LiveClassifier.isReplayText(flag))
            || LiveClassifier.nameIndicatesLive(resolvingEp?.0)
            || LiveClassifier.nameIndicatesLive(remarks)
    }
    var body: some View {
        // 骨架期不给 backdrop 海报：DetailBackdrop 是整屏模糊海报
        // (opacity 0.35+scale 1.4)，骨架块黑 0.10 半透明，整屏巨图
        // 透骨架卡残影；头图海报仍在 DetailHeroHeader 定高框内显，
        // 详情到齐 backdrop 再淡入取色
        DetailHost(backdropURL: (detailLoading && groups.isEmpty) ? nil : effectivePic,
                   baseURL: base) {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DetailHeroHeader(title: effectiveTitle, meta: catMetaLine,
                                 posterURL: effectivePic, posterBaseURL: base,
                                 hasImage: effectivePic != nil) {
                    // 定框裁切：海报只在头图框（屏高 0.46，Views2 定高）
                    // 内 aspectFill，溢出 clipped 不撑宽/不溢下半页
                    PosterImage(urlString: effectivePic, baseURL: base)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                VStack(alignment: .leading, spacing: 20) {
                // 九段模板：头图→播放行+收藏→简介→评分行→(选季猫源无数据隐藏)→选集横滚
                // →资源画质分组横滚（网盘大组已在资源段内，不再另起网盘段重复）
                // →(演员/剧照无数据隐藏)
                playRow
                if let c = DetailIntroCleaner.clean((detail ?? item).vod_content,
                                                    title: effectiveTitle) {
                    ExpandableText(text: c)
                }
                DetailRatingRow(primaryLabel: "站方评分",
                                primaryValue: (detail ?? item).vod_score.flatMap(Double.init),
                                doubanValue: (detail ?? item).vod_douban_score.flatMap(Double.init))
                if groups.isEmpty {
                    if let detailError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(detailError).font(.subheadline).foregroundStyle(.secondary)
                            if let detailDiagnostic {
                                Text("站源回包：\(detailDiagnostic)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .textSelection(.enabled)
                            }
                            Button("重试") { Task { await loadDetail() } }
                        }
                    } else if detailLoading {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("加载播放源中…").font(.subheadline).foregroundStyle(.secondary)
                            // 骨架与共用选集卡同形（168x94+单行集名，
                            // 同模块详情骨架）：旧 3 条 56 高整宽灰条与
                            // 到齐后的选集横滚异形、整段跳版（片②残留）
                            EpisodeStillCardSkeleton()
                        }
                    } else {
                        Text("暂无播放源")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    episodeSection
                    fullResourceSection
                }
                // 演员段与 TMDB/Emby 同壳同位（资源后）：猫源只有
                // vod_actor/vod_director 名字串、无头像无剧照无相似
                // 接口，名字横滚+首字圆，有名才显、无名整段隐藏，
                // 不编造头像/剧照/相似（站方数据边界）
                catCastSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .detailPageWidth()
        }
        // 猫源详情骨架 8 秒出口(旧版只有灰条干等 detail 超时,无重试):
        // 浮层不进布局流,与模块详情骨架同口径
        .overlay(alignment: .bottom) {
            if detailLoading && groups.isEmpty {
                TimelineView(.periodic(from: detailStarted, by: 1)) { ctx in
                    SkeletonWaitIndicator(
                        elapsed: max(0, Int(ctx.date.timeIntervalSince(detailStarted))),
                        onRetry: { detailStarted = Date(); Task { await loadDetail() } })
                }
                .id(detailStarted)
            }
        }
        }
        .task { if detail == nil { await loadDetail() } }
        .fullScreenCover(item: Binding(
            get: {
                if let playURL { return PlayItem(url: playURL, title: playTitle) }
                if let resolvingTitle { return PlayItem(url: "", title: resolvingTitle) }
                if let playError { return PlayItem(url: "", title: playError) }
                return nil
            },
            set: { if $0 == nil { playURL = nil; resolvingTitle = nil; playError = nil; resolveGen += 1 } })) { p in
            if p.url.isEmpty {
                // 点击同帧转场到解析页：阶段文案+超时诊断+重试/取消，地址回来原位换播放器；
                // 解析失败停在 error 态（stage 显错误），重试重走 beginPlay
                PlayerLoadingView(title: playError == nil ? p.title : playTitle,
                                  stage: playError ?? "正在找播放地址…",
                                  poster: effectivePic, posterBaseURL: base,
                                  timeout: 6,
                                  onCancel: { resolvingTitle = nil; playError = nil; resolveGen += 1 },
                                  onRetry: { if let ep = resolvingEp { beginPlay(ep, force: true) } })
                // 解析期即按点播请求横屏（直播自报才锁竖）：旧版解析页
                // 无方向宿主、竖屏 loading 等地址回来进播放页再等尺寸
                // 转横；换 DirectPlayerPage 时其 beginPlayer 递增代次，
                // 本页 endPlayer 延迟退出作废，不横→竖→横
                .playerOrientation(isLive: playIsLive ?? false)
                .presentationBackground(.black)
            } else {
            NavigationStack {
                DirectPlayerPage(title: p.title, urlString: p.url,
                                 episodeTitles: (groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes).map { "\(item.vod_name) · \($0.0)" },
                                 startEpisode: (groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes).firstIndex { "\(item.vod_name) · \($0.0)" == p.title } ?? 0,
                                 variantLabels: playVariants.map { $0.0 }, variantURLs: playVariants.map { $0.1 },
                                 startVariant: playVariants.firstIndex { $0.1 == p.url } ?? 0,
                                 headers: playHeaders, danmakuURL: playDanmaku, externalSubtitles: playSubtitles,
                                 isLiveInput: catEntryIsLive(url: p.url), progressKey: "cat|\(site.key)|\(item.vod_id)|\(groups.indices.contains(groupIndex) ? groups[groupIndex].0 : "")",
                                 historyId: "cat|\(site.name)|\(item.vod_id)", historyTitle: item.vod_name,
                                 historyPoster: effectivePic, historyModuleId: effSite.historyModuleId(base: base),
                                 historyItemId: effItemId,
                                 resolveEpisodeURL: { idx in
                                     let eps = groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes
                                     guard eps.indices.contains(idx) else { return nil }
                                     guard let r = try? await CatClient(base: base).play(site: effSite, flag: eps[idx].1, id: eps[idx].2),
                                           !r.url.isEmpty else {
                                         // 猫源专属指证日志：与宿主 [Preload] direct 日志配对，
                                         // 证明预载/切集确实走猫源 play 回调而非通用路冒充
                                         NSLog("[Preload] cat resolve ep=%d site=%@ failed", idx, effSite.key)
                                         return nil
                                     }
                                     NSLog("[Preload] cat resolve ep=%d site=%@ ok headers=%d variants=%d",
                                           idx, effSite.key, r.headers.count, r.variants.count)
                                     // headers 随集透传：预载/切集命中后宿主换新集头，
                                     // 不再拿旧集 headers 播新集链（防盗链拒播死点）
                                     return DirectResolvedURL(url: r.url, headers: r.headers,
                                                             variantLabels: r.variants.map { $0.0 },
                                                             variantURLs: r.variants.map { $0.1 })
                                 })
            }
            .presentationBackground(.black)
            }
        }
    }
    // MARK: - 九段模板（选集/画质资源/收藏）
    private struct CatEpisodeChoice: Identifiable {
        var key: String
        var name: String
        var number: Int?
        var index: Int
        var id: String { key }
    }
    // 集号单一真源：DanmakuTitle 解析优先，漏形态（「10集·1.1GB」
    // 无「第」、集名头数字）Cat 侧补认，仍无才按序。旧版 number 为
    // nil 时占位/角标用 index+1、卡下标题却是真实集名，两处必错位
    // （占位第1集 vs 标题第10集）；占位/角标/标题同认此值
    private static func displayEpisodeNumber(name: String, index: Int) -> Int {
        if let n = DanmakuTitle.episodeNumber(in: name) { return n }
        for pat in [#"(\d+)\s*[集话回]"#, #"(?i)\bEP?\s*0*(\d{1,4})\b"#,
                    #"^\s*0*(\d{1,4})\s*[.·、:：\-]"#] {
            if let r = name.range(of: pat, options: .regularExpression) {
                let digits = name[r].filter { $0.isNumber }
                if let n = Int(digits), n > 0 { return n }
            }
        }
        return index + 1
    }
    private static func episodeKey(name: String) -> String {
        if let n = DanmakuTitle.episodeNumber(in: name) { return "n\(n)" }
        return "name:\(name)"
    }
    // 选集清单：以集数最多线路为序，余线路独有集追加；同集号/同名去重
    private var episodeChoices: [CatEpisodeChoice] {
        guard let baseGroup = groups.max(by: { $0.1.count < $1.1.count }) else { return [] }
        var seen = Set<String>()
        var out: [CatEpisodeChoice] = []
        for ep in baseGroup.1 {
            let key = Self.episodeKey(name: ep.0)
            if seen.insert(key).inserted {
                out.append(CatEpisodeChoice(key: key, name: ep.0,
                                            number: DanmakuTitle.episodeNumber(in: ep.0),
                                            index: out.count))
            }
        }
        for g in groups {
            for ep in g.1 {
                let key = Self.episodeKey(name: ep.0)
                if seen.insert(key).inserted {
                    out.append(CatEpisodeChoice(key: key, name: ep.0,
                                                number: DanmakuTitle.episodeNumber(in: ep.0),
                                                index: out.count))
                }
            }
        }
        return out
    }
    private var resumeEpisodeKey: String? {
        guard let entry = HistoryStore.shared.entries.first(where: {
            $0.id == "cat|\(site.name)|\(item.vod_id)"
        }), let key = entry.progressKey else { return nil }
        // progressKey: cat|site.key|vod_id|flag|集序
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5, let idx = Int(parts[parts.count - 1]) else { return nil }
        let flag = parts[parts.count - 2]
        if let g = groups.first(where: { $0.0 == flag }), g.1.indices.contains(idx) {
            return Self.episodeKey(name: g.1[idx].0)
        }
        return episodeChoices.indices.contains(idx) ? episodeChoices[idx].key : nil
    }
    private var selectedChoice: CatEpisodeChoice? {
        let choices = episodeChoices
        if let key = selectedEpisodeKey, let hit = choices.first(where: { $0.key == key }) {
            return hit
        }
        return choices.first
    }
    // 某线路里复数对位选中集：同集多清晰度变体（百度/夸克一集多文件）全量返回，
    // 不再 first 截断；集号匹配优先，无集号同名全量，线路集名全无集号才按集序；
    // 对不上返回空跳过不展开全部。去重只去完全相同条目（同 flag+同 id/url）
    private func matchedEpisodes(in group: (String, [(String, String, String)]),
                                 choice: CatEpisodeChoice) -> [(String, String, String)] {
        let hits: [(String, String, String)]
        if let n = choice.number {
            hits = group.1.filter { DanmakuTitle.episodeNumber(in: $0.0) == n }
            if hits.isEmpty {
                let anyNumbered = group.1.contains { DanmakuTitle.episodeNumber(in: $0.0) != nil }
                if anyNumbered { return [] }
                return group.1.indices.contains(choice.index) ? [group.1[choice.index]] : []
            }
        } else {
            hits = group.1.filter { $0.0 == choice.name }
            if hits.isEmpty {
                return group.1.indices.contains(choice.index) ? [group.1[choice.index]] : []
            }
        }
        var seen = Set<String>()
        return hits.filter { seen.insert($0.1 + "|" + $0.2).inserted }
    }
    // 资源条目单一真源：大播放键与绿勾共用；旧版播放键全区最优、
    // 绿勾每档首卡各一张，切集还不重置 tab/选中，三处必分叉。
    // 猫源不归池不留三，资源区全量展示（归池留三只模块 Hamo/TMDB）
    private func catEntries(choice: CatEpisodeChoice) -> [CatResourceEntry] {
        // 大组内同卡去重在条目层先行：tab 计数/将播目标/选中
        // 勾与分组卡同认去重后条目（旧版只分组时去重，目标卡
        // 可被去重掉、计数对不上卡数）
        DriveGroup.dedupeWithinMajor(
        groups.enumerated().flatMap { i, g in
            matchedEpisodes(in: g, choice: choice).enumerated().map { j, ep in
                CatResourceEntry(
                    id: "\(i)|\(j)|\(ep.1)|\(ep.2)|\(ep.0)",
                    groupIndex: i,
                    line: g.0.isEmpty ? "线路\(i + 1)" : g.0,
                    ep: ep,
                    bucket: QualityBucket.bucket(g.0 + " " + ep.0))
            }
        },
            line: { $0.line },
            key: { DriveGroup.dedupeKey(name: $0.ep.0, bucket: $0.bucket)
                + "|\(QualityBucket.parseSize($0.ep.0))" })
    }
    // tab 生效值：旧档位在本集消失回落全部，高亮/过滤/播放同认
    private func resolvedQualityTab(entries: [CatResourceEntry]) -> String {
        if qualityTab == "全部" { return qualityTab }
        return entries.contains { $0.bucket == qualityTab } ? qualityTab : "全部"
    }
    // 将播目标：显式选中（须在生效 tab 内）> 生效 tab 内画质优先
    // （同画质比格式/大小）；绿勾只认此目标 id，全区仅一张
    private func catPlayTarget(entries: [CatResourceEntry]) -> CatResourceEntry? {
        let tab = resolvedQualityTab(entries: entries)
        let pool = tab == "全部" ? entries : entries.filter { $0.bucket == tab }
        if let id = selectedResourceId, let hit = pool.first(where: { $0.id == id }) {
            return hit
        }
        var best: CatResourceEntry?
        var bestRank = Int.max, bestFormat = Int.max, bestSize = -1.0
        for entry in pool {
            let rank = QualityBucket.rank(entry.bucket)
            let format = QualityBucket.formatRank(entry.line + " " + entry.ep.0)
            let size = QualityBucket.parseSize(entry.ep.0)
            if best == nil || rank < bestRank
                || (rank == bestRank && format < bestFormat)
                || (rank == bestRank && format == bestFormat && size > bestSize) {
                bestRank = rank; bestFormat = format; bestSize = size; best = entry
            }
        }
        return best
    }
    private var favoriteModuleId: String { effSite.historyModuleId(base: base) }
    private var favoriteItem: Item {
        Item(id: effItemId, title: item.vod_name, poster: effectivePic)
    }
    private var playRow: some View {
        DetailGlassActionBar {
            if let choice = selectedChoice,
               let target = catPlayTarget(entries: catEntries(choice: choice)) {
                Button {
                    groupIndex = target.groupIndex
                    beginPlay(target.ep)
                } label: {
                    Label(episodeChoices.count > 1 ? "播放\(choice.name)" : "播放",
                          systemImage: "play.fill")
                        .font(.headline).lineLimit(1)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(Color.white, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(PressableButtonStyle())
            } else {
                Label(detailLoading ? "加载播放源中…" : "暂无播放源", systemImage: "play.fill")
                    .font(.headline).lineLimit(1)
                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                    .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                    .foregroundStyle(.white)
            }
            Button {
                watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
            } label: {
                Image(systemName: watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem)
                      || watchlist.contains(item.vod_name) ? "bookmark.fill" : "bookmark")
                    .font(.title3)
                    .frame(width: 48, height: 48)
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("收藏")
        }
    }
    // 选集横滚：共用 EpisodeStillCard 168x94+集号角标，选中 accent 描边并滚入视野；单集（电影）整段隐藏
    @ViewBuilder private var episodeSection: some View {
        let choices = episodeChoices
        if choices.count > 1 {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("选集").font(.title3.bold())
                    Spacer()
                    if let sel = selectedChoice {
                        Text("已选\(sel.name)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                EpisodeRangeBar(total: choices.count,
                                current: selectedChoice?.index ?? 0,
                                rangeIndex: $episodeRange)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(choices.filter {
                                EpisodeRange.slice(total: choices.count,
                                                   rangeIndex: episodeRange).contains($0.index)
                            }) { choice in
                                Button {
                                    selectedEpisodeKey = choice.key
                                    expandedCatDriveGroups = nil
                                    // 切集真重置：旧 tab 档位/旧选中在本集
                                    // 可能不存在，残留会空列表/多绿勾
                                    qualityTab = "全部"
                                    selectedResourceId = nil
                                } label: {
                                    let epNo = Self.displayEpisodeNumber(
                                        name: choice.name, index: choice.index)
                                    // 共用选集剧照卡 168x94；
                                    // 猫源无单集剧照数据，退详情封面
                                    // effectivePic 作选集封面（同 TMDB/
                                    // Emby 无单集剧照退背景/海报口径），
                                    // 集号角标+集名区分集；旧版传 nil
                                    // 恒灰占位（选集剧照封面不出真机报），
                                    // 无封面才落占位，其余传空不编造
                                    EpisodeStillCard(
                                        imageURL: effectivePic,
                                        baseURL: base,
                                        fallbackEpisode: epNo,
                                        primaryReason: effectivePic == nil ? "无单集剧照" : nil,
                                        badge: "\(epNo)",
                                        title: choice.name,
                                        selected: selectedChoice?.key == choice.key)
                                    // 卡身份带集 key+集号：LazyHStack 跳滚到
                                    // 已选集时槽位复用，旧卡占位集号残留
                                    // 与新卡标题错位（第1集 vs 第10集）；
                                    // 身份变整卡重建不串占位
                                    .id("epcard|\(choice.key)|\(epNo)")
                                }
                                .buttonStyle(PressableButtonStyle())
                                .id(choice.key)
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .defaultScrollAnchor(.leading)
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                    // 定位锚 leading 不用 center：横滚 viewAligned 吸附
                    // 按卡缘对齐，center 停位与吸附打架、邻卡半裁停死；
                    // leading 选中卡贴左内边距整卡可见、吸附同口径
                    // 同 TMDB/Emby/模块口径:区间内首屏(前2集)不滚停
                    // 首集左对齐,首屏外才锚leading;旧版无条件滚,
                    // 默认第1集也滚+吸附settle邻卡半裁错位(f7)
                    .onAppear {
                        let slice = EpisodeRange.slice(total: choices.count, rangeIndex: episodeRange)
                        if let sel = selectedChoice,
                           let pos = slice.firstIndex(of: sel.index), pos >= 2 {
                            proxy.scrollTo(sel.key, anchor: .leading)
                        }
                    }
                    .onChange(of: selectedEpisodeKey) { _, newKey in
                        let slice = EpisodeRange.slice(total: choices.count, rangeIndex: episodeRange)
                        guard let newKey,
                              let sel = selectedChoice, sel.key == newKey,
                              let pos = slice.firstIndex(of: sel.index), pos >= 2 else { return }
                        withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newKey, anchor: .leading) }
                    }
                    // 换区间复位:ScrollView身份不变offset保留,旧区间滑多远
                    // 新区间停多远集号错位;选中在新区间滚选中否则滚首集
                    .onChange(of: episodeRange) { _, _ in
                        let slice = EpisodeRange.slice(total: choices.count, rangeIndex: episodeRange)
                        if let sel = selectedChoice, slice.contains(sel.index) {
                            proxy.scrollTo(sel.key, anchor: .leading)
                        } else if let first = choices.first(where: { slice.contains($0.index) }) {
                            proxy.scrollTo(first.key, anchor: .leading)
                        }
                    }
                }
            }
        }
    }
    // 同壳不同策·猫源全量：不归池留三、不截断——选中集对位资源全量按
    // 网盘大组→档位子组分组，默认只展开第一档大组、其余折叠（点组头
    // 展开/收起），组内再按画质 4K→1080P→720P→其他分组横滚。
    // 与模块精选共用 ResourceLineCard/组头壳，策略只差全量+折叠
    private struct CatResourceEntry: Identifiable {
        var id: String
        var groupIndex: Int
        var line: String
        var ep: (String, String, String)
        var bucket: String
    }
    // 资源组头（猫源）：只显组名+计数，不带「全量」策略标签
    // （真机内部话外漏；ResourceGroupHeader 在 Views2 恒显徽标，
    // 本片不改该文件，猫源侧自绘同排版组头）
    private func catGroupHeader(title: String, total: Int,
                                font: Font = .headline) -> some View {
        HStack(spacing: 8) {
            Text(title).font(font).lineLimit(1).truncationMode(.tail)
                .layoutPriority(-1)
            Text("\(total)").font(.caption)
                .foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var fullResourceSection: some View {
        if let choice = selectedChoice {
            let allEntries = catEntries(choice: choice)
            // 高亮认生效值；切 tab 清选中并回默认展开（展开含新目标大组）
            let effectiveQualityTab = resolvedQualityTab(entries: allEntries)
            QualityTabBar(selected: Binding(
                get: { effectiveQualityTab },
                set: { qualityTab = $0; selectedResourceId = nil; expandedCatDriveGroups = nil }),
                counts: Dictionary(grouping: allEntries, by: \.bucket).mapValues(\.count))
            let tabEntries = effectiveQualityTab == "全部" ? allEntries
                : allEntries.filter { $0.bucket == effectiveQualityTab }
            let driveGroups = DriveGroup.groupTwoLevel(tabEntries,
                line: { $0.line },
                bucket: { $0.bucket },
                size: { QualityBucket.parseSize($0.ep.0) },
                formatRank: { QualityBucket.formatRank($0.line + " " + $0.ep.0) },
                dedupeKey: { DriveGroup.dedupeKey(name: $0.ep.0, bucket: $0.bucket)
                    + "|\(QualityBucket.parseSize($0.ep.0))" })
            // 绿勾只认大播放键将播目标一张（旧版每档首卡都绿勾）
            let effectiveSelectedResourceId = catPlayTarget(entries: allEntries)?.id
            // 默认展开含将播目标的大组（旧版恒首组，目标在折叠组里
            // 绿勾不在屏）；用户显式展开集合优先
            let expandedMajors: Set<String> = expandedCatDriveGroups ?? {
                if let selId = effectiveSelectedResourceId,
                   let major = driveGroups.first(where: { drive in
                       drive.subs.contains { $0.entries.contains { $0.id == selId } }
                   })?.major {
                    return Set([major])
                }
                return Set(driveGroups.first.map { [$0.major] } ?? [])
            }()
            VStack(alignment: .leading, spacing: 16) {
                catGroupHeader(title: "资源", total: allEntries.count,
                               font: .title3.bold())
                if driveGroups.isEmpty {
                    Text("该集暂无资源").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(driveGroups, id: \.major) { drive in
                    let driveTotal = drive.subs.reduce(0) { $0 + $1.entries.count }
                    let driveExpanded = expandedMajors.contains(drive.major)
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            var next = expandedMajors
                            if driveExpanded { next.remove(drive.major) }
                            else { next.insert(drive.major) }
                            expandedCatDriveGroups = next
                        } label: {
                            HStack(spacing: 8) {
                                catGroupHeader(title: drive.major, total: driveTotal)
                                Image(systemName: driveExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption.bold()).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        if driveExpanded {
                            ForEach(drive.subs, id: \.sub) { subGroup in
                                VStack(alignment: .leading, spacing: 8) {
                                    // 组头去重：单子组且子组名=大组名（如百度/百度）
                                    // 只留大组一行；多子组保留子组头区分档位池
                                    if !DriveGroup.isRedundantSub(major: drive.major, sub: subGroup.sub, subCount: drive.subs.count) {
                                        catGroupHeader(title: subGroup.sub,
                                                       total: subGroup.entries.count,
                                                       font: .subheadline.bold())
                                    }
                                    // 组内画质分组：4K→1080P→720P→其他，空档不显
                                    ForEach(QualityBucket.order, id: \.self) { bucket in
                                        let bucketEntries = subGroup.entries.filter { $0.bucket == bucket }
                                        if !bucketEntries.isEmpty {
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text("\(bucket) · \(bucketEntries.count)")
                                                    .font(.caption.bold()).foregroundStyle(.secondary)
                                                ScrollViewReader { proxy in
                                                ScrollView(.horizontal, showsIndicators: false) {
                                                    LazyHStack(spacing: 10) {
                                                        ForEach(bucketEntries) { entry in
                                                            let option = ResourceLineOption(
                                                                id: entry.id,
                                                                title: entry.line.components(separatedBy: .whitespacesAndNewlines)
                                                                    .filter { !$0.isEmpty }.joined(separator: " "),
                                                                path: ResourceLineOption.displayPath(
                                                                    entry.ep.1,
                                                                    fallback: "\(entry.bucket) · \(entry.ep.0)"),
                                                                source: effSite.name,
                                                                desc: "\(entry.bucket) · \(entry.ep.0)",
                                                                badgeText: entry.line + " " + entry.ep.0)
                                                            Button {
                                                                selectedResourceId = entry.id
                                                                let all = subGroup.entries
                                                                lineSheet = ResourceLineSheetData(
                                                                    title: effSite.name,
                                                                    options: all.map { e in
                                                                        ResourceLineOption(
                                                                            id: e.id, title: e.line,
                                                                            path: ResourceLineOption.displayPath(
                                                                                e.ep.1,
                                                                                fallback: "\(e.bucket) · \(e.ep.0)"),
                                                                            source: effSite.name,
                                                                            desc: "\(e.bucket) · \(e.ep.0)",
                                                                            badgeText: e.line + " " + e.ep.0)
                                                                    },
                                                                    selectedId: entry.id,
                                                                    onSelect: {
                                                                        selectedResourceId = $0.id
                                                                        var next = expandedMajors
                                                                        next.insert(drive.major)
                                                                        expandedCatDriveGroups = next
                                                                    },
                                                                    action: { opt in
                                                                        guard let hit = all.first(where: { $0.id == opt.id })
                                                                        else { return }
                                                                        selectedResourceId = opt.id
                                                                        groupIndex = hit.groupIndex
                                                                        beginPlay(hit.ep)
                                                                    })
                                                            } label: {
                                                                ResourceLineCard(
                                                                    option: option,
                                                                    selected: effectiveSelectedResourceId == entry.id)
                                                            }
                                                            .buttonStyle(PressableButtonStyle())
                                                            .id(entry.id)
                                                        }
                                                    }
                                                    .padding(.trailing, 4)
                                                    .horizontalScrollSnapLayout()
                                                }
                                                .horizontalScrollSnap()
                                                .detailHorizontalBleed()
                                                // 选中卡滚入屏：目标在本行才滚
                                                .onAppear {
                                                    if let selId = effectiveSelectedResourceId,
                                                       bucketEntries.contains(where: { $0.id == selId }) {
                                                        proxy.scrollTo(selId, anchor: .leading)
                                                    }
                                                }
                                                .onChange(of: effectiveSelectedResourceId) { _, newId in
                                                    guard let newId,
                                                          bucketEntries.contains(where: { $0.id == newId })
                                                    else { return }
                                                    withAnimation(Theme.Motion.scroll) { proxy.scrollTo(newId, anchor: .leading) }
                                                }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .resourceLineSheet($lineSheet)
        }
    }
    // 演职员清洗走 PeopleCleaner 单源（同 Rex/详情口径）：猫源
    // vod_actor/vod_director 可能是 BBCode 代码串
    // `[a=cr:{"id":…,"name":"皮弗"}]皮弗[/a]`，旧版自拆逗号/
    // 斜杠把 JSON 切碎上屏、导演原样上屏（2026-12-22 真机）。
    // 详情清洗为空（全是代码无真名）时落列表字段，不被遮蔽。
    private var catCastNames: [String] {
        for raw in [detail?.vod_actor, item.vod_actor] {
            guard let raw else { continue }
            let names = PeopleCleaner.names(from: raw)
            if !names.isEmpty { return names }
        }
        return []
    }
    private var catDirectorNames: [String] {
        for raw in [detail?.vod_director, item.vod_director] {
            guard let raw else { continue }
            let names = PeopleCleaner.names(from: raw)
            if !names.isEmpty { return names }
        }
        return []
    }
    @ViewBuilder private var catCastSection: some View {
        let names = catCastNames
        let director = catDirectorNames.isEmpty
            ? nil : catDirectorNames.joined(separator: "、")
        if !names.isEmpty || director != nil {
            VStack(alignment: .leading, spacing: 14) {
                Text("演员").font(.title3.bold())
                if let director {
                    Text("导演：\(director)")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if !names.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(names, id: \.self) { name in
                                // 猫源只有名字串无头像数据：首字圆
                                // 不编造头像，点入人物页查 TMDB
                                // 头像/作品（同 TMDB/Emby 演员入口）
                                NavigationLink { PersonView(name: name, knownForTitle: LiveClassifier.firstNonEmpty([detail?.vod_name, item.vod_name])) } label: {
                                VStack(spacing: 8) {
                                    ZStack {
                                        Circle().fill(Theme.accentSoft)
                                            .frame(width: 76, height: 76)
                                        Text(String(name.prefix(1)))
                                            .font(.title2.bold())
                                            .foregroundStyle(Theme.accent)
                                    }
                                    Text(name).font(.caption)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2).frame(width: 84)
                                        .multilineTextAlignment(.center)
                                }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }
    private var catMetaLine: String {
        let d = detail ?? item
        // 纯空白段不进胶囊（旧版 " ·  · 站名" 空段残留）；
        // 年份/备注详情空则回列表同 effectivePic 口径
        var parts: [String] = []
        if let y = LiveClassifier.firstNonEmpty([d.vod_year, item.vod_year]) {
            parts.append(y)
        }
        if let r = LiveClassifier.firstNonEmpty([d.vod_remarks, item.vod_remarks]) {
            parts.append(r)
        }
        // 类型/地区/语言有才进胶囊（vod_class 等站方字段），与
        // TMDB/Emby 元信息同口径；备注已含同词不重复拼
        for extra in [LiveClassifier.firstNonEmpty([d.vod_class, item.vod_class]),
                      LiveClassifier.firstNonEmpty([d.vod_area, item.vod_area]),
                      LiveClassifier.firstNonEmpty([d.vod_lang, item.vod_lang])] {
            if let extra, !parts.contains(extra) { parts.append(extra) }
        }
        if let name = LiveClassifier.firstNonEmpty([site.name]) {
            parts.append(name)
        }
        return parts.joined(separator: " · ")
    }
    private func loadDetail() async {
        // 骨架重试与首拉并发:旧回包不盖新请求、旧 defer 不提前关骨架
        detailGen += 1; let gen = detailGen
        detailLoading = true; detailStarted = Date()
        defer {
            if gen == detailGen {
                detailLoading = false
                if groupIndex < 0, !groups.isEmpty { groupIndex = 0 }
                if selectedEpisodeKey == nil {
                    // 默认选中续播集（历史 progressKey 集序对位），无则第 1 集
                    selectedEpisodeKey = resumeEpisodeKey ?? episodeChoices.first?.key
                }
            }
        }
        detailError = nil
        detailDiagnostic = nil
        CatClient.lastSiteError = ""
        let client = CatClient(base: base)
        do {
            let d = try await client.detail(site: effSite, id: effItemId)
            guard gen == detailGen else { return }
            detail = d
        } catch {
            guard gen == detailGen else { return }
            detail = nil
            if CatClient.lastSiteError.isEmpty {
                NSLog("[CatDetail] load failed id=%@ err=%@", effItemId,
                      String(describing: error))
                // Python 源报错人话原样上屏（运行时缺失/spider
                // 异常），不被猫源业务错误残留或通用文案盖掉
                detailError = effSite.pyFileName != nil
                    ? error.localizedDescription
                    : (CatClient.lastDetailBusinessError.isEmpty
                        ? "播放源没加载出来，可重试或换个站"
                        : CatClient.lastDetailBusinessError)
                let diag = CatDetailPlay.diagnostic(raw: CatClient.lastDetailRaw)
                detailDiagnostic = diag.isEmpty ? nil : diag
            }
        }
        if detail == nil, !CatClient.lastSiteError.isEmpty {
            // 站源已不在现行配置：按标题在现行站源里搜回同名条目再取详情
            if await recoverByTitle(client: client, gen: gen) { return }
            guard gen == detailGen else { return }
            NSLog("[CatDetail] site gone id=%@ raw=%@", effItemId,
                  CatClient.lastSiteError)
            detailError = "这个站暂时用不了，重新从猫源列表进入一次即可"
            return
        }
        if detail == nil, detailError == nil {
            NSLog("[CatDetail] empty detail id=%@ raw=%@", effItemId,
                  CatClient.lastDetailRaw)
            // 业务错误原样上屏 + 脱敏回包诊断（Da小影定点口径）
            detailError = CatClient.lastDetailBusinessError.isEmpty
                ? "播放源没加载出来，可重试或换个站"
                : CatClient.lastDetailBusinessError
            let diag = CatDetailPlay.diagnostic(raw: CatClient.lastDetailRaw)
            detailDiagnostic = diag.isEmpty ? nil : diag
        }
    }
    private func recoverByTitle(client: CatClient, gen: Int) async -> Bool {
        let title = item.vod_name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, let live = try? await client.sites() else { return false }
        for s in live {
            guard gen == detailGen else { return false }
            guard let r = try? await client.search(site: s, keyword: title, page: 1, timeout: 4),
                  let hit = (r.list ?? []).first(where: { $0.vod_name == title && !$0.vod_id.isEmpty })
            else { continue }
            if let d = try? await client.detail(site: s, id: hit.vod_id,
                                                recordDiagnostic: false) {
                guard gen == detailGen else { return false }
                activeSite = s
                activeItemId = hit.vod_id
                detail = d
                detailError = nil
                return true
            }
        }
        return false
    }
    private struct PlayItem: Identifiable { let url: String; let title: String; var id: String { title } }
    // vod_play_url: 线路$$$线路，集#集，名$地址
    private var groups: [(String, [(String, String, String)])] {
        let d = detail ?? item
        guard let playUrl = d.vod_play_url, !playUrl.isEmpty else { return [] }
        let flags = (d.vod_play_from ?? "").components(separatedBy: "$$$")
        return playUrl.components(separatedBy: "$$$").enumerated().map { i, group in
            let flag = flags.indices.contains(i) ? flags[i] : ""
            let eps: [(String, String, String)] = group.split(separator: "#").compactMap { ep in
                let kv = ep.split(separator: "$", maxSplits: 1)
                return kv.count == 2 ? (String(kv[0]), flag, String(kv[1])) : nil
            }
            return (flag, eps)
        }.filter { !$0.1.isEmpty }
    }
    private var episodes: [(String, String, String)] {
        let d = detail ?? item
        guard let playUrl = d.vod_play_url, !playUrl.isEmpty else { return [] }
        let flags = (d.vod_play_from ?? "").components(separatedBy: "$$$")
        var result: [(String, String, String)] = []
        for (i, group) in playUrl.components(separatedBy: "$$$").enumerated() {
            let flag = flags.indices.contains(i) ? flags[i] : ""
            for ep in group.split(separator: "#") {
                let kv = ep.split(separator: "$", maxSplits: 1)
                if kv.count == 2 {
                    result.append((String(kv[0]), flag, String(kv[1])))
                }
            }
        }
        return result
    }
    // 同步进解析态再发请求：点击<200ms 转场，连点防抖，取消后迟到回包作废
    private func beginPlay(_ ep: (String, String, String), force: Bool = false) {
        if !force { guard resolvingTitle == nil, playURL == nil else { return } }
        resolveGen += 1
        let gen = resolveGen
        playError = nil
        resolvingEp = ep
        resolvingTitle = "\(item.vod_name) · \(ep.0)"
        Task { await play(ep, gen: gen) }
    }
    private func play(_ ep: (String, String, String), gen: Int) async {
        // progressKey 与播放页保存 key 对齐：cat|site.key|vod_id|flag|集序（集序口径同播放页 startEpisode）
        let eps = groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes
        let epIdx = eps.firstIndex { $0.0 == ep.0 } ?? 0
        let flag = groups.indices.contains(groupIndex) ? groups[groupIndex].0 : ""
        HistoryStore.shared.record(id: "cat|\(site.name)|\(item.vod_id)", title: item.vod_name,
                                   poster: effectivePic, progressKey: "cat|\(site.key)|\(item.vod_id)|\(flag)|\(epIdx)",
                                   moduleId: effSite.historyModuleId(base: base), itemId: effItemId)
        playTitle = "\(item.vod_name) · \(ep.0)"
        do {
            let r = try await CatClient(base: base).play(site: effSite, flag: ep.1, id: ep.2)
            guard gen == resolveGen, resolvingTitle != nil else { return }
            playHeaders = r.headers
            playDanmaku = r.danmaku
            playSubtitles = r.subtitles
            playVariants = r.variants
            playIsLive = r.isLive; playType = r.type; playDuration = r.duration
            playURL = r.url
            resolvingTitle = nil
        } catch {
            guard gen == resolveGen, resolvingTitle != nil else { return }
            resolvingTitle = nil
            NSLog("[CatPlay] resolve failed err=%@",
                  JSModuleHost.sanitizeError(error.localizedDescription))
            playError = effSite.pyFileName != nil
                ? error.localizedDescription
                : "没找到能播的地址，换一条线路试试"
        }
    }
}
