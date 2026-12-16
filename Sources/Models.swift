import Foundation

// 容错字符串：数字/布尔自动转字符串
struct FlexString: Codable, Hashable {
    var value: String
    init(_ v: String) { value = v }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let n = try? c.decode(Double.self) {
            value = n == n.rounded() ? String(Int(n)) : String(n)
        } else if let b = try? c.decode(Bool.self) { value = String(b) }
        else { value = "" }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(value)
    }
}

extension KeyedDecodingContainer {
    func flexString(_ key: Key) -> String? {
        (try? decodeIfPresent(FlexString.self, forKey: key))??.value
    }
    func flexStringDict(_ key: Key) -> [String: String]? {
        guard let raw = (try? decodeIfPresent([String: FlexString].self, forKey: key)) ?? nil
        else { return nil }
        return raw.mapValues { $0.value }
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
}

struct Category: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var filters: [Filter]?
    enum CodingKeys: String, CodingKey { case id, name, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.flexString(.name) ?? ""
        id = c.flexString(.id) ?? name
        filters = try? c.decodeIfPresent([Filter].self, forKey: .filters) ?? nil
    }
    struct Filter: Codable, Identifiable, Hashable {
        var key: String
        var name: String
        var options: [Option]
        var id: String { key }
        enum CodingKeys: String, CodingKey { case key, name, options }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.flexString(.key) ?? ""
            name = c.flexString(.name) ?? key
            options = (try? c.decodeIfPresent([Option].self, forKey: .options)) ?? nil ?? []
        }
        struct Option: Codable, Identifiable, Hashable {
            var value: String
            var name: String
            var id: String { value + "|" + name }
            enum CodingKeys: String, CodingKey { case value, name }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                value = c.flexString(.value) ?? ""
                name = c.flexString(.name) ?? value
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
        id = c.flexString(.id) ?? UUID().uuidString
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster); backdrop = c.flexString(.backdrop)
        summary = c.flexString(.summary); status = c.flexString(.status)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres) ?? nil
        ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
        aspectRatio = try? c.decodeIfPresent(Double.self, forKey: .aspectRatio) ?? nil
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
    enum CodingKeys: String, CodingKey { case categories, items }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.decodeIfPresent([Category].self, forKey: .categories) ?? []
        items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
    }
}

struct ListResult: Codable {
    var items: [Item]
    var page: Int
    var categories: [Category]?
    enum CodingKeys: String, CodingKey { case items, page, categories }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([Item].self, forKey: .items)) ?? nil ?? []
        page = Int(c.flexString(.page) ?? "") ?? 1
        categories = try? c.decodeIfPresent([Category].self, forKey: .categories) ?? nil
    }
}

struct DetailResult: Codable {
    var id: String
    var title: String
    var poster: String?
    var summary: String?
    var year: String?
    var status: String?
    var genres: [String]?
    var actors: [String]?
    var cast: [CastMember]?
    struct CastMember: Codable, Hashable { var id: String?; var name: String; var avatar: String?; var character: String?; var ref: JSONValue? }
    var sources: [Source]
    enum CodingKeys: String, CodingKey {
        case id, title, poster, summary, year, status, genres, actors, cast, sources
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id) ?? ""
        title = c.flexString(.title) ?? ""
        poster = c.flexString(.poster); summary = c.flexString(.summary)
        year = c.flexString(.year); status = c.flexString(.status)
        genres = try? c.decodeIfPresent([String].self, forKey: .genres) ?? nil
        actors = try? c.decodeIfPresent([String].self, forKey: .actors) ?? nil
        cast = try? c.decodeIfPresent([CastMember].self, forKey: .cast) ?? nil
        sources = (try? c.decodeIfPresent([Source].self, forKey: .sources)) ?? nil ?? []
    }
    struct Source: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var episodes: [Episode]
        enum CodingKeys: String, CodingKey { case id, name, episodes }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? "线路"
            id = c.flexString(.id) ?? name
            episodes = (try? c.decodeIfPresent([Episode].self, forKey: .episodes)) ?? nil ?? []
        }
    }
    struct Episode: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var ref: JSONValue?
        var still: String?
        enum CodingKeys: String, CodingKey { case id, name, ref, still }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = c.flexString(.name) ?? ""
            id = c.flexString(.id) ?? name
            ref = try? c.decodeIfPresent(JSONValue.self, forKey: .ref) ?? nil
            still = c.flexString(.still)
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
        variants = try? c.decodeIfPresent([Variant].self, forKey: .variants) ?? nil
        audio = try? c.decodeIfPresent(AudioTrack.self, forKey: .audio) ?? nil
        // danmaku 形态：字符串 / [字符串] / {url|api}
        if let s = c.flexString(.danmaku), s.hasPrefix("http") { danmaku = s }
        else if let a = (try? c.decodeIfPresent([FlexString].self, forKey: .danmaku)) ?? nil {
            danmaku = a.first?.value
        } else if let d = (try? c.decodeIfPresent([String: FlexString].self, forKey: .danmaku)) ?? nil {
            danmaku = d["url"]?.value ?? d["api"]?.value
        } else { danmaku = nil }
        subtitles = try? c.decodeIfPresent([Subtitle].self, forKey: .subtitles) ?? nil
    }
    var subtitles: [Subtitle]?
    struct Subtitle: Codable, Identifiable, Hashable {
        var id: String { url }
        var label: String?
        var url: String
        var headers: [String: String]?
    }
    var headers: [String: String]?
    var type: String?
    var kernel: String?
    var format: String?
    var variants: [Variant]?
    var danmaku: String?
    var audio: AudioTrack?
    struct Variant: Codable, Identifiable, Hashable {
        var id: String
        var label: String
        var url: String
        var headers: [String: String]?
    }
    struct AudioTrack: Codable, Hashable {
        var url: String
        var headers: [String: String]?
    }
}

enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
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
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map { $0.foundation }
        case .object(let v): return v.mapValues { $0.foundation }
        }
    }
}
