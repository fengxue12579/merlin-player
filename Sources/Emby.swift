import Foundation

struct EmbyServer: Codable, Identifiable, Hashable {
    var id: String          // baseURL + userId
    var name: String
    var baseURL: String
    var userId: String
    var token: String
    var username: String
}

struct EmbyItem: Codable, Identifiable, Hashable {
    var Id: String
    var Name: String
    var type: String?
    enum CodingKeys: String, CodingKey { case Id, Name, type = "Type", ProductionYear, Overview, ImageTags, BackdropImageTags, SeriesName, IndexNumber, ParentIndexNumber, SeriesId }
    var ProductionYear: Int?
    var Overview: String?
    var ImageTags: [String: String]?
    var BackdropImageTags: [String]?
    var SeriesName: String?
    var IndexNumber: Int?
    var ParentIndexNumber: Int?
    var SeriesId: String?
    var id: String { Id }
}

struct EmbyItemsResponse: Codable {
    var Items: [EmbyItem]
    var TotalRecordCount: Int?
}

final class EmbyClient {
    let server: EmbyServer
    init(server: EmbyServer) { self.server = server }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
        guard let url = URL(string: server.baseURL + path) else { throw JSError.message("地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        req.setValue("MediaBrowser Client=\"MerlinPlayer\", Device=\"iPhone\", DeviceId=\"merlin-player\", Version=\"\(appVersion)\"", forHTTPHeaderField: "X-Emby-Authorization")
        if !server.token.isEmpty {
            req.setValue(server.token, forHTTPHeaderField: "X-Emby-Token")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("Emby 请求失败 HTTP \(http.statusCode)")
        }
        return data
    }

    static func login(baseURL: String, username: String, password: String) async throws -> EmbyServer {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if !base.hasPrefix("http") { base = "http://" + base }
        let probe = EmbyServer(id: "", name: "", baseURL: base, userId: "", token: "", username: username)
        let client = EmbyClient(server: probe)
        let data = try await client.request("/Users/AuthenticateByName", method: "POST",
                                            body: ["Username": username, "Pw": password])
        struct Auth: Codable {
            var AccessToken: String
            var User: U
            var ServerId: String?
            struct U: Codable { var Id: String; var Name: String }
        }
        let auth = try JSONDecoder().decode(Auth.self, from: data)
        var name = URL(string: base)?.host ?? "Emby"
        if let infoData = try? await EmbyClient(server: EmbyServer(
            id: "", name: "", baseURL: base, userId: auth.User.Id,
            token: auth.AccessToken, username: username)).request("/System/Info"),
           let obj = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
           let serverName = obj["ServerName"] as? String, !serverName.isEmpty {
            name = serverName
        }
        return EmbyServer(id: base + "|" + auth.User.Id, name: name, baseURL: base,
                          userId: auth.User.Id, token: auth.AccessToken, username: username)
    }

    func views() async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Views")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func items(parentId: String, startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let path = "/Users/\(server.userId)/Items?ParentId=\(parentId)&StartIndex=\(startIndex)&Limit=\(limit)"
            + "&Recursive=true&IncludeItemTypes=Movie,Series,Video&Fields=Overview,ProductionYear"
            + "&SortBy=DateCreated&SortOrder=Descending"
        let data = try await request(path)
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func seasons(seriesId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(seriesId)/Seasons?userId=\(server.userId)")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func episodes(seriesId: String, seasonId: String) async throws -> [EmbyItem] {
        let data = try await request("/Shows/\(seriesId)/Episodes?userId=\(server.userId)&seasonId=\(seasonId)&Fields=Overview")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }

    func imageURL(item: EmbyItem, type: String = "Primary", maxWidth: Int = 400) -> String? {
        if type == "Backdrop" {
            guard let tag = item.BackdropImageTags?.first else { return nil }
            return "\(server.baseURL)/Items/\(item.Id)/Images/Backdrop/0?maxWidth=900&tag=\(tag)&api_key=\(server.token)"
        }
        guard let tag = item.ImageTags?["Primary"] else { return nil }
        return "\(server.baseURL)/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&tag=\(tag)&api_key=\(server.token)"
    }

    func resume(startIndex: Int = 0, limit: Int = 20) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items/Resume?StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func latest(limit: Int = 20) async throws -> [EmbyItem] {
        // Latest 接口无 StartIndex，续拉靠加大 Limit 取全量前缀再去重
        let data = try await request("/Users/\(server.userId)/Items/Latest?Limit=\(limit)&Fields=Overview,ProductionYear")
        return try JSONDecoder().decode([EmbyItem].self, from: data)
    }
    func byTmdbId(_ tmdbId: Int) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items?AnyProviderIdEquals=tmdb.\(tmdbId)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=20&Fields=Overview,ProductionYear,ProviderIds")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func search(_ keyword: String) async throws -> [EmbyItem] {
        let q = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let data = try await request("/Users/\(server.userId)/Items?SearchTerm=\(q)&Recursive=true&IncludeItemTypes=Movie,Series&Limit=60&Fields=Overview,ProductionYear")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func favorites(startIndex: Int = 0, limit: Int = 60) async throws -> [EmbyItem] {
        let data = try await request("/Users/\(server.userId)/Items?Filters=IsFavorite&Recursive=true&IncludeItemTypes=Movie,Series&StartIndex=\(startIndex)&Limit=\(limit)&Fields=Overview,ProductionYear")
        return try JSONDecoder().decode(EmbyItemsResponse.self, from: data).Items
    }
    func streamURL(itemId: String) -> String {
        "\(server.baseURL)/Videos/\(itemId)/stream?static=true&api_key=\(server.token)"
    }
}

@MainActor
final class EmbyStore: ObservableObject {
    @Published var servers: [EmbyServer] = []
    private let key = "emby.servers.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([EmbyServer].self, from: data) {
            servers = list
        }
    }
    func add(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        servers.append(s)
        save()
    }
    func remove(_ s: EmbyServer) {
        servers.removeAll { $0.id == s.id }
        save()
    }
    private func save() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
