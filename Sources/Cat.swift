
import Foundation

struct CatSite: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var type: Int?
    var id: String { key }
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
    enum CodingKeys: String, CodingKey { case class_ = "class", list, page, pagecount }
}
struct CatClass: Codable, Identifiable, Hashable {
    var type_id: String
    var type_name: String
    var id: String { type_id }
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
    var id: String { vod_id }
}

final class CatClient {
    let base: String
    init(base: String) { self.base = base.hasSuffix("/") ? String(base.dropLast()) : base }

    private func get(_ path: String) async throws -> Data {
        guard let url = URL(string: base + path) else { throw JSError.message("猫源地址无效") }
        let (data, _) = try await URLSession.shared.data(from: url)
        return data
    }
    func sites() async throws -> [CatSite] {
        let data = try await get("/config")
        let cfg = try JSONDecoder().decode(CatConfig.self, from: data)
        return cfg.video?.sites ?? cfg.sites ?? []
    }
    func home(site: CatSite) async throws -> CatList {
        let data = try await get("/spider/\(site.key)/home")
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    func category(site: CatSite, tid: String, page: Int) async throws -> CatList {
        let data = try await get("/spider/\(site.key)/category?tid=\(tid)&pg=\(page)")
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    func detail(site: CatSite, id: String) async throws -> CatItem? {
        let data = try await get("/spider/\(site.key)/detail?id=\(id)")
        return try JSONDecoder().decode(CatList.self, from: data).list?.first
    }
    func search(site: CatSite, keyword: String, page: Int) async throws -> CatList {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let data = try await get("/spider/\(site.key)/search?wd=\(q)&pg=\(page)")
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    func play(site: CatSite, flag: String, id: String) async throws -> String {
        let f = flag.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? flag
        let i = id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
        let data = try await get("/spider/\(site.key)/play?flag=\(f)&id=\(i)")
        struct Play: Codable { var url: String? }
        return try JSONDecoder().decode(Play.self, from: data).url ?? id
    }
}
