import Foundation

struct JSModule: Codable, Identifiable, Hashable {
    var id: String          // meta.id
    var name: String
    var version: String
    var icon: String?
    var code: String
    var sourceURL: String?
}

struct Category: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var filters: [Filter]?
    struct Filter: Codable, Identifiable, Hashable {
        var key: String
        var name: String
        var options: [Option]
        var id: String { key }
        struct Option: Codable, Identifiable, Hashable {
            var value: String
            var name: String
            var id: String { value + "|" + name }
        }
    }
}

struct Item: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var poster: String?
    var backdrop: String?
    var summary: String?
    var status: String?
    var genres: [String]?
    var ref: JSONValue?
    var aspectRatio: Double?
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
    struct CastMember: Codable, Hashable { var id: String?; var name: String; var avatar: String?; var character: String? }
    var sources: [Source]
    struct Source: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var episodes: [Episode]
    }
    struct Episode: Codable, Identifiable, Hashable {
        var id: String
        var name: String
        var ref: JSONValue?
        var still: String?
    }
}

struct ResolveResult: Codable {
    var url: String
    var headers: [String: String]?
    var type: String?
    var kernel: String?
    var format: String?
    var variants: [Variant]?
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
