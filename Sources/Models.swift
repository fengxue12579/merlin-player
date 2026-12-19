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
    enum CodingKeys: String, CodingKey { case id, title, poster, backdrop, summary, status, genres, ref, aspectRatio }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = nonEmptyId(c.flexString(.id), fallback: UUID().uuidString)
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster); backdrop = c.flexString(.backdrop)
        summary = c.flexString(.summary); status = c.flexString(.status)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres) ?? nil
        ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        aspectRatio = try? c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? nil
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
    }
    var poster: String?
    var backdrop: String?
    var summary: String?
    var status: String?
    var genres: [String]?
    var ref: JSONValue?
    var aspectRatio: Double?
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
    enum CodingKeys: String, CodingKey {
        case id, title, poster, backdrop, previewPoster, summary, year, status, genres, actors, cast, sources
        case rating, score, vote_average, doubanRating, douban_score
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
            episodes = try c.strictArray([Episode].self, .episodes).dedupedExact()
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
    enum CodingKeys: String, CodingKey { case url, headers, type, kernel, format, variants, audio, danmaku, subtitles }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.flexString(.url) ?? ""
        headers = c.flexStringDict(.headers)
        type = c.flexString(.type); kernel = c.flexString(.kernel); format = c.flexString(.format)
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
