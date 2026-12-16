
import Foundation
import SwiftUI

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

// MARK: - 猫源 UI 入口（旧版只有客户端无入口，死代码）

struct CatHomeView: View {
    let base: String
    @State private var sites: [CatSite] = []
    @State private var error: String?
    @State private var loading = false
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sites.isEmpty {
                ProgressView().controlSize(.large)
            } else if let error, sites.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else {
                List(sites) { site in
                    NavigationLink { CatSiteView(base: base, site: site) } label: {
                        Text(site.name)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("猫源")
        .navigationBarTitleDisplayMode(.inline)
        .task { if sites.isEmpty { await load() } }
    }
    private func load() async {
        loading = true; error = nil
        do { sites = try await CatClient(base: base).sites() }
        catch { self.error = "猫源连接失败：\(error.localizedDescription)" }
        loading = false
    }
}

struct CatSiteView: View {
    let base: String
    let site: CatSite
    @State private var classes: [CatClass] = []
    @State private var items: [CatItem] = []
    @State private var selected: CatClass?
    @State private var page = 1
    @State private var loading = false
    @State private var keyword = ""
    var body: some View {
        VStack(spacing: 0) {
            if !classes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(classes) { c in
                            Button(c.type_name) {
                                selected = c; page = 1
                                Task { await loadCategory(reset: true) }
                            }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(selected?.id == c.id ? Theme.accent : Theme.card, in: Capsule())
                            .foregroundStyle(selected?.id == c.id ? .white : .primary)
                        }
                    }.padding(12)
                }
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)], spacing: 16) {
                    ForEach(items) { item in
                        NavigationLink { CatDetailView(base: base, site: site, item: item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                PosterImage(urlString: item.vod_pic)
                                    .aspectRatio(0.72, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                if let r = item.vod_remarks {
                                    Text(r).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            if item.id == items.last?.id { Task { await loadCategory(reset: false) } }
                        }
                    }
                }.padding(16)
                if loading { ProgressView().padding(.bottom, 20) }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(site.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $keyword, prompt: "搜索")
        .onSubmit(of: .search) { Task { await search() } }
        .task { if items.isEmpty { await loadHome() } }
    }
    private func loadHome() async {
        loading = true
        if let r = try? await CatClient(base: base).home(site: site) {
            classes = r.class_ ?? []
            items = r.list ?? []
            selected = classes.first
        }
        loading = false
    }
    private func loadCategory(reset: Bool) async {
        guard let selected, !loading else { return }
        loading = true
        if reset { page = 1 } else { page += 1 }
        if let r = try? await CatClient(base: base).category(site: site, tid: selected.type_id, page: page) {
            let list = r.list ?? []
            if reset { items = list } else {
                items += list.filter { n in !items.contains { $0.id == n.id } }
            }
        }
        loading = false
    }
    private func search() async {
        guard !keyword.isEmpty else { return }
        loading = true
        if let r = try? await CatClient(base: base).search(site: site, keyword: keyword, page: 1) {
            items = r.list ?? []
        }
        loading = false
    }
}

struct CatDetailView: View {
    let base: String
    let site: CatSite
    let item: CatItem
    @State private var detail: CatItem?
    @State private var playURL: String?
    @State private var playTitle = ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PosterImage(urlString: (detail ?? item).vod_pic)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Text(item.vod_name).font(.title2.bold())
                if let c = (detail ?? item).vod_content, !c.isEmpty {
                    Text(c).font(.subheadline).foregroundStyle(.secondary)
                }
                Text("选集").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                    ForEach(Array(episodes.enumerated()), id: \.offset) { _, ep in
                        Button(ep.0) { Task { await play(ep) } }
                            .font(.subheadline).lineLimit(1)
                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }.padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(item.vod_name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task {
            if detail == nil {
                detail = try? await CatClient(base: base).detail(site: site, id: item.vod_id)
            }
        }
        .fullScreenCover(item: Binding(
            get: { playURL.map { PlayItem(url: $0, title: playTitle) } },
            set: { if $0 == nil { playURL = nil } })) { p in
            NavigationStack {
                DirectPlayerPage(title: p.title, urlString: p.url,
                                 episodeTitles: episodes.map { "\(item.vod_name) · \($0.0)" },
                                 startEpisode: episodes.firstIndex { "\(item.vod_name) · \($0.0)" == p.title } ?? 0,
                                 resolveEpisodeURL: { idx in
                                     let eps = episodes
                                     guard eps.indices.contains(idx) else { return nil }
                                     return (try? await CatClient(base: base).play(site: site, flag: eps[idx].1, id: eps[idx].2)) ?? eps[idx].2
                                 })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { playURL = nil }
                        }
                    }
            }
        }
    }
    private struct PlayItem: Identifiable { let url: String; let title: String; var id: String { url } }
    // vod_play_url: 线路$$$线路，集#集，名$地址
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
    private func play(_ ep: (String, String, String)) async {
        let url = (try? await CatClient(base: base).play(site: site, flag: ep.1, id: ep.2)) ?? ep.2
        playTitle = "\(item.vod_name) · \(ep.0)"
        playURL = url
    }
}
