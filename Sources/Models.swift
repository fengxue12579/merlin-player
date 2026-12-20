import Foundation

// 正则编译缓存：集号/大小/徽标/分组在详情 body 与排序比较器里被反复调用，
// 旧版每次现编译 NSRegularExpression（单次几十~上百微秒），滚动+匹配期
// body 重算时成千次编译是详情页轻微卡的主因。编译结果按 pattern 缓存复用
enum RegexCache {
    private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()
    static func regex(_ pattern: String) -> NSRegularExpression? {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[pattern] { return hit }
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        cache[pattern] = re
        return re
    }
    static func matches(_ pattern: String, in text: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
    static func firstRange(_ pattern: String, in text: String) -> Range<String.Index>? {
        guard let re = regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return Range(m.range, in: text)
    }
}

// 容错字符串：数字/布尔自动转字符串
// P0-13：整数先走 Int64/UInt64 精确转串（大整数 id 不丢精度）；
// 超出整数范围的数值（如模块回 id:1e30）只格式化 Double，
// 绝不 Int(n) 强转——旧版 1e30 直接 trap 崩 App
struct FlexString: Codable, Hashable {
    var value: String
    init(_ v: String) { value = v }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let b = try? c.decode(Bool.self) { value = String(b) }
        else if let n = try? c.decode(Int64.self) { value = String(n) }
        else if let n = try? c.decode(UInt64.self) { value = String(n) }
        else if let n = try? c.decode(Double.self) {
            if !n.isFinite { value = "" }
            else if n == n.rounded() { value = String(format: "%.0f", n) }
            else { value = String(n) }
        } else { value = "" }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(value)
    }
}

extension KeyedDecodingContainer {
    // P1-宿1：字段缺失/null 回空数组（协议容忍），字段存在但形态错误抛带字段名
    // 的错误，不再吞成空列表让界面误报「无内容」
    func strictArray<T: Decodable>(_ type: [T].Type, _ key: Key) throws -> [T] {
        guard contains(key), try !decodeNil(forKey: key) else { return [] }
        do { return try decode(type, forKey: key) }
        catch {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: self,
                debugDescription: "\(key.stringValue) 字段形态错误（期望数组）: \(error.localizedDescription)")
        }
    }
    func flexString(_ key: Key) -> String? {
        (try? decodeIfPresent(FlexString.self, forKey: key))??.value
    }
    func flexStringDict(_ key: Key) -> [String: String]? {
        guard let raw = (try? decodeIfPresent([String: FlexString].self, forKey: key)) ?? nil
        else { return nil }
        return raw.mapValues { $0.value }
    }
}

// P0-13 id 校验：空/纯空白 id 视为缺失走兜底（空 id 会让 ForEach 身份全撞、
// 详情/取流键互相覆盖）；列表按 id 去重保首条，与 App 层 dedupe 同口径
func nonEmptyId(_ raw: String?, fallback: @autoclosure () -> String) -> String {
    guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return fallback() }
    return raw
}
extension Array where Element: Identifiable, Element.ID == String {
    func dedupedById() -> [Element] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}
extension Array where Element: Hashable {
    // 线路/集数 id 是 resolve 回传键：同 id 不同内容不删（删了丢可播集），
    // 只去完全相同的重复条目
    func dedupedExact() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

// 直播判定单一口径（监工 FAIL：守卫只认集数/名称猜）：真实字段优先——
// 模块显式 isLive > type 形态 > 时长（>0 必点播）> 流形态（rtmp/rtsp/.flv，
// m3u8 须带 duration<=0 哨兵才认，裸 m3u8 点播直播都有不猜，清单
// ENDLIST 判定归 StreamProbe）。名称段级判据只作详情层兜底，不单独
// 把点播片名判直播。集数不参与判定：直播间可多线路多「集」，
// 点播电影恒 1 集，拿集数当直播守卫两个方向都错。
enum LiveClassifier {
    static func boolValue(_ raw: String?) -> Bool? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !s.isEmpty else { return nil }
        if ["true", "1", "yes", "y", "on", "live", "直播"].contains(s) { return true }
        if ["false", "0", "no", "n", "off", "vod", "video"].contains(s) { return false }
        return nil
    }
    // 别名链取首个可解析值：旧版 isLive="unknown"/"" 非 nil 即遮蔽
    // is_live/live 别名（?? 只跳 nil 不跳不可解析），模块双写字段时
    // 真值被废值挡住、直播漏判。canonical 优先序不变：首个可解析胜。
    static func boolValue(firstOf raws: [String?]) -> Bool? {
        for raw in raws { if let v = boolValue(raw) { return v } }
        return nil
    }
    // type 别名链同理：type="" 遮蔽 streamType="live" 是同族残留
    static func firstNonEmpty(_ raws: [String?]) -> String? {
        for raw in raws {
            let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !s.isEmpty { return s }
        }
        return nil
    }
    // 时长别名链：duration="abc"/"nan" 遮蔽 durationSeconds 同族；
    // 非有限值（nan/inf）视为未报，不进判定（nan 比较恒假会静默废判据）
    static func firstDuration(_ raws: [String?]) -> Double? {
        for raw in raws {
            if let v = raw.flatMap(Double.init), v.isFinite { return v }
        }
        return nil
    }
    // 回放语境：直播回放/重播是点播，名称与 type 两层都先排除。
    // 旧版只靠「直播回放」不以直播结尾侥幸不判，「直播·回放」
    // 段级命中、type="live_replay" contains 直播、线路名 hasPrefix
    // 直播三路全误判直播（藏进度/倍速/选集，点播被锁）。
    static func isReplayText(_ s: String) -> Bool {
        let t = s.lowercased()
        return t.contains("回放") || t.contains("重播") || t.contains("replay")
    }
    // type 形态：live 系 true、点播系 false、其余（flv/hls/web 等容器/入口
    // 形态）nil 不定性，交下一层判据。web 是嗅探入口不是直播。
    static func typeIndicatesLive(_ raw: String?) -> Bool? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !s.isEmpty else { return nil }
        if isReplayText(s) { return false }
        if s == "live" || s == "livestream" || s == "live_stream" || s == "live-stream"
            || s == "livetv" || s == "live_tv" || s == "live-tv"
            || s.contains("直播") { return true }
        if ["vod", "video", "movie", "episode", "series", "web",
            "playback", "点播"].contains(s) { return false }
        return nil
    }
    // 名称段级判据（与 App 播放页同口径）：分隔段恰为直播/直播间或以
    // 直播/直播间结尾；片名中间带直播二字不误判，回放语境一律不判。
    static func nameIndicatesLive(_ raw: String?) -> Bool {
        guard let s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return false }
        if isReplayText(s) { return false }
        if s.hasSuffix("直播") || s.hasSuffix("直播间") { return true }
        let separators = CharacterSet(charactersIn: "·•|/\\-—–:：()（）[]【】 \t")
        return s.components(separatedBy: separators)
            .contains { $0 == "直播" || $0 == "直播间" }
    }
    static func urlIndicatesLive(_ urlString: String, duration: Double?) -> Bool {
        if let duration, duration > 0 { return false }
        let lower = urlString.lowercased()
        if lower.hasPrefix("rtmp://") || lower.hasPrefix("rtmps://")
            || lower.hasPrefix("rtsp://") { return true }
        // query 与 fragment 都剥：旧版只剥 ?，room.flv#t=0 后缀不命中漏判
        let path = lower.split(whereSeparator: { $0 == "?" || $0 == "#" })
            .first.map(String.init) ?? lower
        if path.hasSuffix(".flv") { return true }
        // m3u8 只在模块明示无时长（duration<=0 哨兵）时认直播；
        // 裸 m3u8 不猜，ENDLIST 有无由 StreamProbe 实探。
        if let duration, duration <= 0, path.hasSuffix(".m3u8") { return true }
        return false
    }
    static func classify(explicit: Bool?, type: String?, url: String?,
                         duration: Double?) -> Bool {
        if let explicit { return explicit }
        if let byType = typeIndicatesLive(type) { return byType }
        if let duration, duration > 0 { return false }
        guard let url else { return false }
        return urlIndicatesLive(url, duration: duration)
    }
}

struct JSModule: Codable, Identifiable, Hashable {
    var id: String          // meta.id
    var name: String
    var version: String
    var icon: String?
    var code: String
    var sourceURL: String?
    var configSchemaJSON: String?
    var capabilities: [String]?
    var envPaths: [String]?
    var readme: String?
    var subscriptionId: String?
    var subscriptionName: String?
    var subscriptionURL: String?
}

struct Category: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var filters: [Filter]?
    // 二级分类（FEAT-05）：官方协议二级靠 filters，宿主另容忍 children/subcategories
    // 分类树，模块按站方栏目给树时渲染第二行，点子分类以子 id 调 category
    var children: [Category]?
    enum CodingKeys: String, CodingKey { case id, name, filters, filter, children, subcategories }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.flexString(.name) ?? ""
        id = nonEmptyId(c.flexString(.id),
                        fallback: nonEmptyId(name, fallback: UUID().uuidString))
        filters = ((try? c.decodeIfPresent([Filter].self, forKey: .filters)) ?? nil
            ?? (try? c.decodeIfPresent([Filter].self, forKey: .filter)) ?? nil)?
            .dedupedById()
        if filters?.isEmpty == true { filters = nil }
        children = ((try? c.decodeIfPresent([Category].self, forKey: .children)) ?? nil
            ?? (try? c.decodeIfPresent([Category].self, forKey: .subcategories)) ?? nil)?
            .dedupedById()
        if children?.isEmpty == true { children = nil }
    }
    // 手写 encode 只编 canonical 键：CodingKeys 含别名 case（filter/subcategories）
    // 无存储属性，合成 Encodable 编不过（监工 00:49 编译阻断）
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
        try c.encodeIfPresent(filters, forKey: .filters)
        try c.encodeIfPresent(children, forKey: .children)
    }
    struct Filter: Codable, Identifiable, Hashable {
        var key: String
        var name: String
        var options: [Option]
        var id: String { key }
        enum CodingKeys: String, CodingKey { case key, name, options, value }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            key = nonEmptyId(c.flexString(.key),
                             fallback: nonEmptyId(name, fallback: UUID().uuidString))
            if name.isEmpty { name = key }
            // 官方 options:[{value,name}]；容忍猫源式 value:[{n,v}]
            options = ((try? c.decodeIfPresent([Option].self, forKey: .options)) ?? nil
                ?? (try? c.decodeIfPresent([Option].self, forKey: .value)) ?? nil ?? [])
                .dedupedById()
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
            try c.encode(options, forKey: .options)
        }
        struct Option: Codable, Identifiable, Hashable {
            var value: String
            var name: String
            var id: String { value + "|" + name }
            enum CodingKeys: String, CodingKey { case value, name, v, n }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                value = c.flexString(.value) ?? c.flexString(.v) ?? ""
                name = c.flexString(.name) ?? c.flexString(.n) ?? value
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(value, forKey: .value); try c.encode(name, forKey: .name)
            }
        }
    }
}

struct Item: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    enum CodingKeys: String, CodingKey {
        case id, title, poster, backdrop, summary, status, genres, ref, aspectRatio
        case type, streamType, isLive, is_live, live
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = nonEmptyId(c.flexString(.id), fallback: UUID().uuidString)
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster); backdrop = c.flexString(.backdrop)
        summary = c.flexString(.summary); status = c.flexString(.status)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres) ?? nil
        ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        aspectRatio = try? c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? nil
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        // 显式直播归一进 status：详情页 isLiveDetail 已认 item.status，
        // 不改 App 也能让「进入直播/直播线路」在详情层成立。
        if isLiveContent, status?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
            status = "直播"
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encodeIfPresent(aspectRatio, forKey: .aspectRatio)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(isLive, forKey: .isLive)
    }
    var poster: String?
    var backdrop: String?
    var summary: String?
    var status: String?
    var genres: [String]?
    var ref: JSONValue?
    var aspectRatio: Double?
    // 模块自报形态（直播判定真实字段）：type/isLive 缺失为 nil，不靠标题猜
    var type: String? = nil
    var isLive: Bool? = nil
    var isLiveContent: Bool {
        LiveClassifier.classify(explicit: isLive, type: type, url: nil, duration: nil)
    }
    init(id: String, title: String, poster: String? = nil) {
        self.id = id; self.title = title; self.poster = poster
    }
}

struct HomeResult: Codable {
    var categories: [Category]
    var items: [Item]
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case categories, items, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.strictArray([Category].self, .categories).dedupedById()
        items = try c.strictArray([Item].self, .items).dedupedById()
        filters = (try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil)?
            .dedupedById()
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(categories, forKey: .categories)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct ListResult: Codable {
    var items: [Item]
    var page: Int
    var categories: [Category]?
    var filters: [Category.Filter]?
    enum CodingKeys: String, CodingKey { case items, page, categories, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.strictArray([Item].self, .items).dedupedById()
        // 页码钳制：模块回 0/负数/超大数不进分页状态机（Int 解析失败已回 1）
        page = max(1, Int(c.flexString(.page) ?? "") ?? 1)
        categories = (try? c.decodeIfPresent([Category].self, forKey: .categories) ?? nil)?
            .dedupedById()
        filters = (try? c.decodeIfPresent([Category.Filter].self, forKey: .filters) ?? nil)?
            .dedupedById()
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items); try c.encode(page, forKey: .page)
        try c.encodeIfPresent(categories, forKey: .categories)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}

struct DetailResult: Codable {
    var id: String
    var title: String
    var poster: String?
    var backdrop: String?
    var previewPoster: String?
    var summary: String?
    var year: String?
    var status: String?
    var genres: [String]?
    // 站方评分（模块可选给）：rating/score/vote_average 任一，豆瓣分 doubanRating
    var rating: Double?
    var doubanRating: Double?
    var actors: [String]?
    var cast: [CastMember]?
    // id/name 走 FlexString：模块回数值 id 不整表解码失败（P0-13 同类）
    struct CastMember: Codable, Hashable {
        var id: String?; var name: String; var avatar: String?; var character: String?; var ref: JSONValue?
        enum CodingKeys: String, CodingKey { case id, name, avatar, character, ref }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexString(.id)
            if id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { id = nil }
            name = c.flexString(.name) ?? ""
            avatar = c.flexString(.avatar); character = c.flexString(.character)
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encodeIfPresent(avatar, forKey: .avatar)
            try c.encodeIfPresent(character, forKey: .character)
            try c.encodeIfPresent(ref, forKey: .ref)
        }
    }
    var sources: [Source]
    // 模块自报形态（直播判定真实字段，旧版详情解码直接丢弃、只剩名称猜）
    var type: String? = nil
    var isLive: Bool? = nil
    // 详情层直播判定：显式 isLive/type 优先；无自报才看 status/genres/
    // 线路名段级形态。集数不参与（多线路直播间 epCount>1 也判直播，
    // 单集电影 epCount==1 不误判）。显式 isLive=false 压名称兜底。
    var isLiveContent: Bool {
        if let isLive { return isLive }
        if let byType = LiveClassifier.typeIndicatesLive(type) { return byType }
        if LiveClassifier.nameIndicatesLive(status) { return true }
        if (genres ?? []).contains(where: { LiveClassifier.nameIndicatesLive($0) }) {
            return true
        }
        return sources.contains {
            // hasPrefix 认「直播线路」类段级不命中的线路名，但回放
            // 线路（直播回放线路）是点播，须与 nameIndicatesLive 同排除
            LiveClassifier.nameIndicatesLive($0.name)
                || ($0.name.hasPrefix("直播") && !LiveClassifier.isReplayText($0.name))
        }
    }
    enum CodingKeys: String, CodingKey {
        case id, title, poster, backdrop, previewPoster, summary, year, status, genres, actors, cast, sources
        case rating, score, vote_average, doubanRating, douban_score
        case type, streamType, isLive, is_live, live
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.flexString(.title) ?? ""
        id = nonEmptyId(c.flexString(.id),
                        fallback: nonEmptyId(title, fallback: UUID().uuidString))
        poster = c.flexString(.poster); backdrop = c.flexString(.backdrop)
        previewPoster = c.flexString(.previewPoster); summary = c.flexString(.summary)
        year = c.flexString(.year); status = c.flexString(.status)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres) ?? nil
        rating = [c.flexString(.rating), c.flexString(.score), c.flexString(.vote_average)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        doubanRating = [c.flexString(.doubanRating), c.flexString(.douban_score)]
            .compactMap { $0.flatMap(Double.init) }.first { $0 > 0 }
        actors = try? c.decodeIfPresent([String].self, forKey: .actors) ?? nil
        cast = try? c.decodeIfPresent([CastMember].self, forKey: .cast) ?? nil
        sources = try c.strictArray([Source].self, .sources).dedupedExact()
        // 资源卡标题兜底：多条无名线路旧版全叫「线路」，卡面无法区分
        // 选哪条；按序编号（单条无名保持「线路」不编造站方名）
        if sources.count > 1 {
            for i in sources.indices where sources[i].name == "线路" {
                sources[i].name = "线路\(i + 1)"
                // id 同为兜底「线路」时一并编号：多条无名线路 id 全撞，
                // ForEach 身份与选中键互相覆盖（模块未给 id 才兜底，
                // 编号不改变回传语义）
                if sources[i].id == "线路" { sources[i].id = sources[i].name }
            }
        }
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        // 显式直播归一进 status（同 Item）：详情页现行 isLiveDetail 认
        // status，归一后「直播线路」段与选集模板守卫不靠集数成立。
        if isLiveContent, status?.trimmingCharacters(in: .whitespaces).isEmpty ?? true {
            status = "直播"
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(title, forKey: .title)
        try c.encodeIfPresent(poster, forKey: .poster)
        try c.encodeIfPresent(backdrop, forKey: .backdrop)
        try c.encodeIfPresent(previewPoster, forKey: .previewPoster)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(year, forKey: .year)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(genres, forKey: .genres)
        try c.encodeIfPresent(rating, forKey: .rating)
        try c.encodeIfPresent(doubanRating, forKey: .doubanRating)
        try c.encodeIfPresent(actors, forKey: .actors)
        try c.encodeIfPresent(cast, forKey: .cast)
        try c.encode(sources, forKey: .sources)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(isLive, forKey: .isLive)
    }
    struct Source: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var episodes: [Episode]
        enum CodingKeys: String, CodingKey { case id, name, episodes }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = nonEmptyId(c.flexString(.name), fallback: "线路")
            id = nonEmptyId(c.flexString(.id), fallback: name)
            episodes = try c.strictArray([Episode].self, .episodes)
            // 资源卡 desc/选集兜底：集名缺失旧版卡面只剩「其他 · 」、
            // 选集空白钮；单集「正片」、多集按序「第N集」（不拿 id
            // 充名，id 可能是令牌串）。编号后再去重，防同名误并。
            for i in episodes.indices
            where episodes[i].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                episodes[i].name = episodes.count == 1 ? "正片" : "第\(i + 1)集"
            }
            episodes = episodes.dedupedExact()
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encode(episodes, forKey: .episodes)
        }
    }
    struct Episode: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var ref: JSONValue?
        var still: String?
        enum CodingKeys: String, CodingKey { case id, name, ref, still, still_path, poster, thumbnail, previewPoster, image }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            id = nonEmptyId(c.flexString(.id),
                            fallback: nonEmptyId(name, fallback: UUID().uuidString))
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
            still = [c.flexString(.still), c.flexString(.still_path), c.flexString(.poster),
                     c.flexString(.thumbnail), c.flexString(.previewPoster), c.flexString(.image)]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(name, forKey: .name)
            try c.encodeIfPresent(ref, forKey: .ref)
            try c.encodeIfPresent(still, forKey: .still)
        }
    }
}

struct ResolveResult: Codable {
    var url: String
    enum CodingKeys: String, CodingKey {
        case url, headers, type, kernel, format, variants, audio, danmaku, subtitles
        case streamType, isLive, is_live, live, duration, durationSeconds
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.flexString(.url) ?? ""
        headers = c.flexStringDict(.headers)
        type = LiveClassifier.firstNonEmpty([c.flexString(.type), c.flexString(.streamType)])
        kernel = c.flexString(.kernel); format = c.flexString(.format)
        isLive = LiveClassifier.boolValue(firstOf: [c.flexString(.isLive),
                                          c.flexString(.is_live), c.flexString(.live)])
        duration = LiveClassifier.firstDuration([c.flexString(.duration),
                                                 c.flexString(.durationSeconds)])
        variants = (try? c.decodeIfPresent([Variant].self, forKey: .variants) ?? nil)?
            .dedupedById()
        audio = try? c.decodeIfPresent(AudioTrack.self, forKey: .audio) ?? nil
        // danmaku 形态：字符串 / [字符串] / [{url|api}] / {url|api}
        if let s = c.flexString(.danmaku), s.hasPrefix("http") { danmaku = s }
        else if let a = (try? c.decodeIfPresent([FlexString].self, forKey: .danmaku)) ?? nil,
                let first = a.first?.value, first.hasPrefix("http") {
            danmaku = first
        } else if let a = (try? c.decodeIfPresent([[String: FlexString]].self, forKey: .danmaku)) ?? nil {
            danmaku = a.first?["url"]?.value ?? a.first?["api"]?.value
        } else if let d = (try? c.decodeIfPresent([String: FlexString].self, forKey: .danmaku)) ?? nil {
            danmaku = d["url"]?.value ?? d["api"]?.value
        } else { danmaku = nil }
        subtitles = (try? c.decodeIfPresent([Subtitle].self, forKey: .subtitles) ?? nil)?
            .dedupedById()
        // 直播归一进 type：播放页 isLiveStream 现行只认 resolved.type，
        // 显式 isLive/时长/流形态在此折进同一通道，不改 App 也生效。
        // type=web 是嗅探入口不覆盖。名称兜底（标题/线路名含直播）
        // 在 App 播放页复判，Models 封不了，属 App 路边界见报告。
        if isLiveContent, type?.lowercased() != "web" { type = "live" }
        // 反向归一：显式 isLive=false 或回放 type（live_replay/直播回放）
        // 时 type 原样留着，下游 contains("直播")/contains("live")
        // 复判会把点播再判直播（播放页/预载守卫实查）。判定已定案
        // 非直播，type 折成 vod 封口；web 嗅探入口不覆盖。
        if !isLiveContent, let t = type, t.lowercased() != "web",
           LiveClassifier.isReplayText(t)
            || (isLive == false && LiveClassifier.typeIndicatesLive(t) == true) {
            type = "vod"
        }
        // P1-宿1：resolve 无 url 不再回空串硬播；有 variants/audio 兜底才放行
        if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (variants?.isEmpty ?? true), audio == nil {
            throw DecodingError.dataCorruptedError(
                forKey: .url, in: c,
                debugDescription: "resolve.url 缺失或为空（且无 variants/audio 兜底）")
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(headers, forKey: .headers)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(kernel, forKey: .kernel)
        try c.encodeIfPresent(format, forKey: .format)
        try c.encodeIfPresent(variants, forKey: .variants)
        try c.encodeIfPresent(audio, forKey: .audio)
        try c.encodeIfPresent(danmaku, forKey: .danmaku)
        try c.encodeIfPresent(subtitles, forKey: .subtitles)
        try c.encodeIfPresent(isLive, forKey: .isLive)
        try c.encodeIfPresent(duration, forKey: .duration)
    }
    var subtitles: [Subtitle]?
    struct Subtitle: Codable, Identifiable, Hashable {
        var id: String { url }
        var label: String?
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case label, url, headers }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = c.flexString(.label)
            url = c.flexString(.url) ?? ""
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(label, forKey: .label); try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
    var headers: [String: String]?
    var type: String?
    var kernel: String?
    var format: String?
    var variants: [Variant]?
    var danmaku: String?
    var audio: AudioTrack?
    // 模块自报直播/时长（旧版解码丢弃）：isLive 显式值、duration 秒
    // （>0 点播实锤，<=0 无时长哨兵）。判定口径见 LiveClassifier。
    var isLive: Bool? = nil
    var duration: Double? = nil
    var isLiveContent: Bool {
        LiveClassifier.classify(explicit: isLive, type: type, url: url,
                                duration: duration)
    }
    // id/label/url 走 FlexString：数值 id（如 1080）不整表解码失败（P0-13 同类）
    struct Variant: Codable, Identifiable, Hashable {
        var id: String
        var label: String
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case id, label, url, headers }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = c.flexString(.url) ?? ""
            label = c.flexString(.label) ?? ""
            id = nonEmptyId(c.flexString(.id),
                            fallback: nonEmptyId(label, fallback: url))
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id); try c.encode(label, forKey: .label)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
    struct AudioTrack: Codable, Hashable {
        var url: String
        var headers: [String: String]?
        enum CodingKeys: String, CodingKey { case url, headers }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            url = c.flexString(.url) ?? ""
            headers = c.flexStringDict(.headers)
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(url, forKey: .url)
            try c.encodeIfPresent(headers, forKey: .headers)
        }
    }
}

// P0-13：整数走 int/uint 分支原样保存回传（ref 大整数 >2^53 旧版全走
// Double 丢精度，如 9007199254740993 变 …992）；只有小数/超 UInt64
// 范围（如 1e30）才落 Double。foundation 回 NSNumber 保整数形态进
// JSONSerialization，不被桥成 Double
enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(UInt64.self) { self = .uint(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .null }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .uint(let v): try c.encode(v)
        case .number(let v): try c.encode(v.isFinite ? v : 0)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .int(let v): return NSNumber(value: v)
        case .uint(let v): return NSNumber(value: v)
        case .number(let v): return v.isFinite ? v : 0
        case .string(let v): return v
        case .array(let v): return v.map { $0.foundation }
        case .object(let v): return v.mapValues { $0.foundation }
        }
    }
}
