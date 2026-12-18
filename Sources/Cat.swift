
import Foundation
import SwiftUI

struct CatSite: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var type: Int?
    var api: String?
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
    enum CodingKeys: String, CodingKey { case type_id, type_name }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type_id = (try? c.decode(String.self, forKey: .type_id))
            ?? (try? c.decode(Int.self, forKey: .type_id)).map(String.init) ?? ""
        type_name = (try? c.decode(String.self, forKey: .type_name)) ?? ""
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
    var id: String { vod_id }
    enum CodingKeys: String, CodingKey {
        case vod_id, vod_name, vod_pic, vod_remarks, vod_year, vod_content, vod_play_from, vod_play_url
    }
    init(vod_id: String, vod_name: String, vod_pic: String?, vod_remarks: String?,
         vod_year: String?, vod_content: String?, vod_play_from: String?, vod_play_url: String?) {
        self.vod_id = vod_id; self.vod_name = vod_name; self.vod_pic = vod_pic
        self.vod_remarks = vod_remarks; self.vod_year = vod_year; self.vod_content = vod_content
        self.vod_play_from = vod_play_from; self.vod_play_url = vod_play_url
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
    }
}

final class CatClient {
    let base: String
    init(base: String) { self.base = base.hasSuffix("/") ? String(base.dropLast()) : base }

    private func get(_ path: String) async throws -> Data {
        guard let url = URL(string: base + path) else { throw JSError.message("猫源地址无效") }
        let (data, _) = try await URLSession.shared.data(from: url)
        return data
    }
    // 站源是 POST JSON 协议（沙箱实测，GET 返回 404）
    private func post(_ site: CatSite, _ action: String, _ body: [String: Any]) async throws -> Data {
        let api = site.api ?? "/spider/\(site.key)/3"
        guard let url = URL(string: base + api + "/" + action) else {
            throw JSError.message("猫源地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }
    func sites() async throws -> [CatSite] {
        let data = try await get("/config")
        let cfg = try JSONDecoder().decode(CatConfig.self, from: data)
        return (cfg.video?.sites ?? cfg.sites ?? []).filter { ($0.type ?? 3) == 3 }
    }
    func home(site: CatSite) async throws -> CatList {
        _ = try? await post(site, "init", [:])
        let data = try await post(site, "home", [:])
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    func category(site: CatSite, tid: String, page: Int) async throws -> CatList {
        let data = try await post(site, "category",
                                  ["id": tid, "page": page, "filter": true, "filters": [:]])
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    static var lastDetailRaw = ""
    func detail(site: CatSite, id: String) async throws -> CatItem? {
        _ = try? await post(site, "init", [:])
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
        for body in ids.flatMap({ [["id": $0] as [String: Any], ["id": [$0]] as [String: Any]] }) {
            guard let data = try? await post(site, "detail", body) else { continue }
            CatClient.lastDetailRaw = String(decoding: data.prefix(400), as: UTF8.self)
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
                   let item = try? JSONDecoder().decode(CatItem.self, from: data) { return item }
                // 原始字段直取：解码因某字段类型不符全灭时，仍拿播放串
                func findPlay(_ o: Any) -> [String: Any]? {
                    if let d = o as? [String: Any] {
                        if let u = d["vod_play_url"] as? String, !u.isEmpty { return d }
                        for v in d.values { if let r = findPlay(v) { return r } }
                    } else if let a = o as? [Any] {
                        for v in a { if let r = findPlay(v) { return r } }
                    }
                    return nil
                }
                if let d = findPlay(obj) {
                    var item = CatItem(vod_id: id, vod_name: (d["vod_name"] as? String) ?? "",
                                       vod_pic: d["vod_pic"] as? String,
                                       vod_remarks: d["vod_remarks"] as? String,
                                       vod_year: nil, vod_content: d["vod_content"] as? String,
                                       vod_play_from: d["vod_play_from"] as? String,
                                       vod_play_url: d["vod_play_url"] as? String)
                    item.vod_id = id
                    return item
                }
            }
        }
        return nil
    }
    func search(site: CatSite, keyword: String, page: Int) async throws -> CatList {
        let data = try await post(site, "search", ["wd": keyword, "page": page])
        return try JSONDecoder().decode(CatList.self, from: data)
    }
    struct PlayResult {
        var url: String
        var headers: [String: String] = [:]
        var danmaku: String?
        var variants: [(String, String)] = []
    }
    func play(site: CatSite, flag: String, id: String) async throws -> PlayResult {
        let data = try await post(site, "play", ["flag": flag, "id": id])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return PlayResult(url: id) }
        var result = PlayResult(url: id)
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
        if let extra = obj["extra"] as? [String: Any] {
            if let s = extra["danmaku"] as? String { result.danmaku = s }
            else if let a = extra["danmaku"] as? [Any], let s = a.first as? String { result.danmaku = s }
            else if let d = extra["danmaku"] as? [String: Any] {
                result.danmaku = (d["url"] as? String) ?? (d["api"] as? String)
            }
        }
        if result.danmaku == nil { result.danmaku = obj["danmaku"] as? String }
        if result.url.hasPrefix("push://") {
            result.url = String(result.url.dropFirst(7))
        }
        return result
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
    // 分页/搜索/分类共用 items+page，必须 generation 隔离：旧回包不覆盖新列表
    @State private var listGen = 0
    @State private var searching = false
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
            ScrollViewReader { proxy in
            ScrollView {
                Color.clear.frame(height: 1).id("top")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)], spacing: 16) {
                    ForEach(items) { item in
                        NavigationLink { CatDetailView(base: base, site: site, item: item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear
                                    .aspectRatio(0.72, contentMode: .fit)
                                    .overlay { PosterImage(urlString: item.vod_pic) }
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                if let r = item.vod_remarks {
                                    Text(r).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            // 搜索结果列表不触发分类分页（旧版会把分类页 append 进搜索结果）
                            if !searching, item.id == items.last?.id { Task { await loadCategory(reset: false) } }
                        }
                    }
                }.padding(16)
                if loading { ProgressView().padding(.bottom, 20) }
            }
            .onChange(of: selected?.id) { _ in proxy.scrollTo("top", anchor: .top) }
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
        listGen += 1; let gen = listGen
        loading = true
        if let r = try? await CatClient(base: base).home(site: site) {
            guard gen == listGen else { return }
            classes = r.class_ ?? []
            items = r.list ?? []
            selected = classes.first
            if items.isEmpty, selected != nil {
                loading = false
                await loadCategory(reset: true)
                return
            }
        }
        if gen == listGen { loading = false }
    }
    private func loadCategory(reset: Bool) async {
        guard let selected else { return }
        // reset（切分类）不被在飞请求吞掉：新 generation 作废旧回包；分页则防重入
        if !reset && loading { return }
        listGen += 1; let gen = listGen
        searching = false
        loading = true
        if reset { page = 1 } else { page += 1 }
        let reqPage = page
        if let r = try? await CatClient(base: base).category(site: site, tid: selected.type_id, page: reqPage) {
            guard gen == listGen else { return }
            let list = r.list ?? []
            if reset { items = list } else {
                items += list.filter { n in !items.contains { $0.id == n.id } }
            }
        }
        if gen == listGen { loading = false }
    }
    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        listGen += 1; let gen = listGen
        searching = true
        loading = true
        if let r = try? await CatClient(base: base).search(site: site, keyword: kw, page: 1) {
            guard gen == listGen else { return }
            items = r.list ?? []
        }
        if gen == listGen { loading = false }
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
    @State private var playVariants: [(String, String)] = []
    @State private var playTitle = ""
    @State private var groupIndex = -1
    @State private var detailError: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PosterImage(urlString: (detail ?? item).vod_pic)
                    .frame(height: 320)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Text(item.vod_name).font(.title2.bold())
                if let c = (detail ?? item).vod_content, !c.isEmpty {
                    ExpandableText(text: c, color: .secondary)
                }
                if groups.isEmpty {
                    if let detailError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("播放源加载失败：\(detailError)").font(.subheadline).foregroundStyle(.secondary)
                            Button("重试") { Task { await loadDetail() } }
                        }
                    } else {
                        Text(detail == nil ? "加载播放源中…" : "暂无播放源（站方未返回）")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                // 迷你影视式两级：先选网盘（夸克/UC/百度…+资源数），再选资源
                ForEach(Array(groups.enumerated()), id: \.offset) { i, g in
                    Button {
                        groupIndex = groupIndex == i ? -1 : i
                    } label: {
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Theme.card).frame(width: 56, height: 56)
                                .overlay(Image(systemName: "externaldrive").foregroundStyle(.secondary))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(g.0.isEmpty ? "线路\(i + 1)" : g.0).font(.headline).foregroundStyle(.primary)
                                Text("\(g.1.count) 条资源").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: groupIndex == i ? "chevron.down" : "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if groupIndex == i {
                        ForEach(Array(g.1.enumerated()), id: \.offset) { _, ep in
                            Button { Task { await play(ep) } } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: (detail ?? item).vod_pic)
                                        .frame(width: 56, height: 56).clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ep.0).font(.subheadline).foregroundStyle(.primary)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                        Text(g.0).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }.padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(item.vod_name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { if detail == nil { await loadDetail() } }
        .fullScreenCover(item: Binding(
            get: { playURL.map { PlayItem(url: $0, title: playTitle) } },
            set: { if $0 == nil { playURL = nil } })) { p in
            NavigationStack {
                DirectPlayerPage(title: p.title, urlString: p.url,
                                 episodeTitles: (groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes).map { "\(item.vod_name) · \($0.0)" },
                                 startEpisode: (groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes).firstIndex { "\(item.vod_name) · \($0.0)" == p.title } ?? 0,
                                 variantLabels: playVariants.map { $0.0 }, variantURLs: playVariants.map { $0.1 },
                                 startVariant: playVariants.firstIndex { $0.1 == p.url } ?? 0,
                                 headers: playHeaders, danmakuURL: playDanmaku, progressKey: "cat|\(site.key)|\(item.vod_id)|\(groups.indices.contains(groupIndex) ? groups[groupIndex].0 : "")",
                                 historyId: "cat|\(site.name)|\(item.vod_id)", historyTitle: item.vod_name,
                                 historyPoster: (detail ?? item).vod_pic, historyModuleId: "cat|\(base)|\(site.key)|\(site.name)",
                                 historyItemId: item.vod_id,
                                 resolveEpisodeURL: { idx in
                                     let eps = groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes
                                     guard eps.indices.contains(idx) else { return nil }
                                     return (try? await CatClient(base: base).play(site: site, flag: eps[idx].1, id: eps[idx].2))?.url ?? eps[idx].2
                                 })
            }
        }
    }
    private func loadDetail() async {
        detailError = nil
        do {
            detail = try await CatClient(base: base).detail(site: site, id: item.vod_id)
            if detail == nil { detailError = "站方未返回详情 id=\(item.vod_id) 回包:\(CatClient.lastDetailRaw)" }
        } catch {
            detailError = error.localizedDescription
        }
    }
    private struct PlayItem: Identifiable { let url: String; let title: String; var id: String { url } }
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
    private func play(_ ep: (String, String, String)) async {
        // progressKey 与播放页保存 key 对齐：cat|site.key|vod_id|flag|集序（集序口径同播放页 startEpisode）
        let eps = groups.indices.contains(groupIndex) ? groups[groupIndex].1 : episodes
        let epIdx = eps.firstIndex { $0.0 == ep.0 } ?? 0
        let flag = groups.indices.contains(groupIndex) ? groups[groupIndex].0 : ""
        HistoryStore.shared.record(id: "cat|\(site.name)|\(item.vod_id)", title: item.vod_name,
                                   poster: (detail ?? item).vod_pic, progressKey: "cat|\(site.key)|\(item.vod_id)|\(flag)|\(epIdx)",
                                   moduleId: "cat|\(base)|\(site.key)|\(site.name)", itemId: item.vod_id)
        let r = try? await CatClient(base: base).play(site: site, flag: ep.1, id: ep.2)
        playHeaders = r?.headers ?? [:]
        playDanmaku = r?.danmaku
        playVariants = r?.variants ?? []
        playTitle = "\(item.vod_name) · \(ep.0)"
        playURL = r?.url ?? ep.2
    }
}
