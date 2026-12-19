import SwiftUI
import AetherKit
import FSKit
import WebKit
import MediaPlayer
import AVFoundation

// 详情页右滑返回兜底：系统边缘手势会被 ScrollView 吃掉时，左边缘右滑手动 dismiss
struct EdgeSwipeBack: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.startLocation.x < 28,
                       value.translation.width > 80,
                       abs(value.translation.height) < 60 {
                        dismiss()
                    }
                }
        )
    }
}
extension View {
    func edgeSwipeBack() -> some View { modifier(EdgeSwipeBack()) }
}

// MARK: - 设置键
enum SettingsKey {
    static let tmdbKey = "settings.tmdbKey"
    static let defaultRate = "settings.defaultRate"
    static let aspectFill = "settings.aspectFill"
    static let rememberProgress = "settings.rememberProgress"
    static let autoRotate = "settings.autoRotate"
    static let bufferSeconds = "settings.bufferSeconds"
    static let autoPiP = "settings.autoPiP"
    static let defaultKernel = "settings.defaultKernel"
    static let watchlist = "watchlist.v1"
    static let progress = "progress.v1"
    static let danmakuBase = "settings.danmakuBase"
    static let remuxMaxBitrate = "settings.remuxMaxBitrate" // Mbps，0=不限（P2-8 省流档）
    static let hdrToSDR = "settings.hdrToSDR" // Bool 默认 true：HDR10 转 SDR，杜比视界保留
    static let nextEpisodePreload = "settings.nextEpisodePreload" // Bool 默认 true（App 路读此 key）
    static let autoSkip = "settings.autoSkip" // Bool 默认 true：开自动跳片头尾，关显示 Rex 跳过按钮
}

// MARK: - 根标签栏
struct RootView: View {
    @State private var toast: String?
    @State private var toastToken = UUID()
    @State private var toastWork: DispatchWorkItem?
    var body: some View {
        TabView {
            TMDBHomeView()
                .tabItem { Label("首页", systemImage: "house.fill") }
            LibraryView()
                .tabItem { Label("媒体库", systemImage: "externaldrive.fill") }
            WatchlistView()
                .tabItem { Label("待看", systemImage: "bookmark.fill") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
        .tint(Theme.accent)
        .overlay(alignment: .top) {
            if let toast {
                Text(toast).font(.subheadline.bold())
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.black.opacity(0.8), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.top, 60)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(Theme.Motion.base, value: toast)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinToast"))) { note in
            // token + 取消旧 timer 双保险：连续 toast 旧计时器不误清新 toast
            let token = UUID(); toastToken = token
            toastWork?.cancel()
            withAnimation(Theme.Motion.base) { toast = note.object as? String }
            let work = DispatchWorkItem {
                if toastToken == token { withAnimation(Theme.Motion.base) { toast = nil } }
            }
            toastWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
    }
}

// MARK: - TMDB 首页
// P0-7：TMDB 电影/剧集数字 id 各自编号会撞号，身份用复合键
// movie:<id>/tv:<id>（Identifiable.id 即复合键，ForEach/待看全走它）；
// 数字 id 另存 tmdbId 供 API 路径/Emby 匹配，Codable 仍编 "id" 数字，
// 旧待看数据与 TMDB 回包格式不变
struct TMDBItem: Codable, Identifiable, Hashable {
    var tmdbId: Int
    var title: String?
    var name: String?
    var poster_path: String?
    var backdrop_path: String?
    var overview: String?
    var vote_average: Double?
    var vote_count: Int?
    var popularity: Double?
    var release_date: String?
    var first_air_date: String?
    var media_type: String?
    enum CodingKeys: String, CodingKey {
        case tmdbId = "id"
        case title, name, poster_path, backdrop_path, overview
        case vote_average, vote_count, popularity
        case release_date, first_air_date, media_type
    }
    var isTV: Bool { media_type == "tv" || (media_type == nil && name != nil && title == nil) }
    var id: String { (isTV ? "tv:" : "movie:") + String(tmdbId) }
    // 落盘前补全 media_type：discover 接口不回 media_type，只靠
    // title/name 推断，补全后身份不再依赖字段形态
    var canonicalized: TMDBItem {
        var copy = self
        if copy.media_type != "tv" && copy.media_type != "movie" {
            copy.media_type = isTV ? "tv" : "movie"
        }
        return copy
    }
    var displayTitle: String { title ?? name ?? "" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var posterURL: String? { poster_path.map { "https://image.tmdb.org/t/p/w500" + $0 } }
}
struct TMDBResponse: Codable { var results: [TMDBItem]; var total_pages: Int? }

struct TMDBHomeView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject private var historyStore = HistoryStore.shared
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @AppStorage("catBase") private var catBase = ""
    @State private var sections: [(String, [TMDBItem])] = []
    private var orderedSections: [(String, [TMDBItem])] {
        let order = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
        let hidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
        let visible = sections.filter { !hidden.contains($0.0) }
        guard !order.isEmpty else { return visible }
        return visible.sorted {
            (order.firstIndex(of: $0.0) ?? 999) < (order.firstIndex(of: $1.0) ?? 999)
        }
    }
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0
    @State private var failedSections: [String] = []
    @State private var showSearch = false

    // 继续观看分区（有/无 TMDB Key 共用，无 Key 首页不再是死页 P1-1）
    @ViewBuilder private var continueWatchingSection: some View {
        if !historyStore.entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("继续观看").font(.title3.bold())
                    Spacer()
                    NavigationLink { HistoryView() } label: {
                        Text("历史").font(.subheadline)
                    }
                }.padding(.horizontal, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(historyStore.entries.prefix(16)) { e in
                            NavigationLink {
                                if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId {
                                    if let rec = CatSite.fromHistory(moduleId: mid, currentBase: catBase) {
                                        CatDetailView(
                                            base: rec.base,
                                            site: rec.site,
                                            item: CatItem(vod_id: iid, vod_name: e.title, vod_pic: e.poster,
                                                          vod_remarks: nil, vod_year: nil, vod_content: nil,
                                                          vod_play_from: nil, vod_play_url: nil))
                                    } else {
                                        Text("旧记录无来源，重新播放一次即可续播").foregroundStyle(.secondary)
                                    }
                                } else if let mid = e.moduleId, mid.hasPrefix("emby|"), let iid = e.itemId,
                                          let server = embyStore.servers.first(where: { "emby|" + $0.id == mid }) {
                                    EmbyDetailView(server: server,
                                                   item: EmbyItem(Id: iid, Name: e.title,
                                                                  type: { if case .string(let t)? = e.itemRef { return t }; return nil }()))
                                } else if let mid = e.moduleId, let iid = e.itemId,
                                   let m = store.modules.first(where: { $0.id == mid }) {
                                    DetailView(module: m, item: { var it = Item(id: iid, title: e.title, poster: e.poster); it.ref = e.itemRef; return it }())
                                } else {
                                    Text("旧记录无来源，重新播放一次即可续播").foregroundStyle(.secondary)
                                }
                            } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear.aspectRatio(0.72, contentMode: .fit)
                                    .frame(width: 96)
                                    .overlay { PosterImage(urlString: e.poster,
                                           module: e.moduleId.flatMap { mid in store.modules.first { $0.id == mid } },
                                           baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Text(e.title).font(.footnote.weight(.medium))
                                    .lineLimit(2).frame(width: 96, alignment: .leading)
                                if let s = historyStore.progressSeconds(e), s > 0 {
                                    Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                                        .font(.caption2).foregroundStyle(Theme.accent)
                                }
                            }
                            }
                            .buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 16)
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if tmdbKey.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            continueWatchingSection
                            VStack(alignment: .leading, spacing: 12) {
                                Text("快捷入口").font(.title3.bold())
                                NavigationLink { LibraryView() } label: {
                                    Label("媒体库（模块 / Emby / 猫源）", systemImage: "externaldrive.fill")
                                }
                                NavigationLink { WatchlistView() } label: {
                                    Label("待看", systemImage: "bookmark.fill")
                                }
                                Button { showSearch = true } label: {
                                    Label("全局搜索（模块 / Emby / 猫源）", systemImage: "magnifyingglass")
                                }
                                Text("填入 TMDB API Key 后，首页还会按电影 / 剧集 / 动漫分区展示热门（设置 → TMDB）。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }.padding(.horizontal, 16)
                        }.padding(.vertical, 16)
                    }
                } else if loading && sections.isEmpty {
                    ProgressView().controlSize(.large)
                } else if let error, sections.isEmpty {
                    VStack(spacing: 12) {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await load(force: true) } }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            continueWatchingSection
                            ForEach(orderedSections, id: \.0) { section in
                                VStack(alignment: .leading, spacing: 10) {
                                    NavigationLink {
                                        TMDBGridView(title: section.0, initial: section.1, path: sectionPath(section.0))
                                    } label: {
                                        HStack {
                                            Text(section.0).font(.title3.bold())
                                            Image(systemName: "chevron.right").font(.subheadline.bold())
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                        }.padding(.horizontal, 16)
                                    }.buttonStyle(.plain)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(alignment: .top, spacing: 12) {
                                            ForEach(section.1) { item in
                                                NavigationLink(value: item) {
                                                    VStack(alignment: .leading, spacing: 6) {
                                                        Color.clear
                                                            .aspectRatio(0.72, contentMode: .fit)
                                                            .frame(width: 118)
                                                            .overlay { PosterImage(urlString: item.posterURL) }
                                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                        Text(item.displayTitle).font(.footnote.weight(.medium))
                                                            .lineLimit(2).frame(width: 118, alignment: .leading)
                                                        if let v = item.vote_average, v > 0 {
                                                            Text(String(format: "★ %.1f  %@", v, item.year))
                                                                .font(.caption2).foregroundStyle(.secondary)
                                                        }
                                                    }
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                    }
                                }
                            }
                            if !failedSections.isEmpty {
                                HStack(spacing: 10) {
                                    Text("分区加载失败：\(failedSections.joined(separator: "、"))")
                                        .font(.footnote).foregroundStyle(.secondary)
                                    Button("重试") { Task { await load(force: true) } }
                                        .font(.footnote.bold())
                                }.padding(.horizontal, 16)
                            }
                        }
                        .padding(.vertical, 16)
                    }
                    .refreshable { await load(force: true) }
                }
            }
            .navigationTitle("Merlin 播放器")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSearch = true } label: { Image(systemName: "magnifyingglass") }
                }
            }
            .sheet(isPresented: $showSearch) { GlobalSearchView() }
            .navigationDestination(for: TMDBItem.self) { item in
                TMDBDetailView(item: item)
            }
            .task(id: tmdbKey) {
                if tmdbKey.isEmpty { loadGen += 1; loading = false }
                else { await load() }
            }
        }
    }

    // 分区单份配置表（P1-1）：首页加载与网格翻页共用，日期动态生成不写死年份。
    // 每个分区必须有自己的 path，新增分区只加这一处。
    static func sectionDefs() -> [(String, String)] {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: Date())
        return [
            ("电影", "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=\(today)&vote_count.gte=10&with_original_language=zh"),
            ("剧集", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_original_language=zh"),
            ("动漫", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_genres=16&with_original_language=ja"),
            ("欧美剧", "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=\(today)&vote_count.gte=10&with_original_language=en"),
            ("热门电影", "movie/popular?"), ("热门剧集", "tv/popular?"),
            ("高分电影", "movie/top_rated?"), ("高分剧集", "tv/top_rated?"),
            ("正在热映", "movie/now_playing?"), ("今日播出", "tv/airing_today?"),
            ("韩剧", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ko"),
            ("日剧", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ja"),
            ("动作电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=28"),
            ("喜剧电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=35"),
            ("爱情电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=10749"),
            ("科幻电影", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=878"),
            ("综艺", "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_genres=10764&with_original_language=zh"),
            ("纪录片", "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=99"),
        ]
    }
    private func sectionPath(_ name: String) -> String {
        Self.sectionDefs().first { $0.0 == name }?.1
            ?? "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10"
    }

    private func fetch(_ path: String, key: String) async throws -> [TMDBItem] {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: key),
            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
        }
        return try JSONDecoder().decode(TMDBResponse.self, from: data).results
    }

    private struct CachedSection: Codable { var name: String; var items: [TMDBItem] }
    private func load(force: Bool = false) async {
        // 短时缓存 + stale-while-revalidate（P1-1）：先显缓存，30 分钟内不重复拉 18 分区
        let cacheKey = "home.tmdbCache.v1", cacheDateKey = "home.tmdbCache.date"
        // 缓存绑 Key 指纹（只存哈希）：换 Key 不显旧 Key 的分区
        let fingerprint = String(HamoFile.sha256(tmdbKey).prefix(16))
        if UserDefaults.standard.string(forKey: "home.tmdbCache.fingerprint") != fingerprint {
            UserDefaults.standard.removeObject(forKey: cacheKey)
            UserDefaults.standard.removeObject(forKey: cacheDateKey)
            UserDefaults.standard.set(fingerprint, forKey: "home.tmdbCache.fingerprint")
            sections = []
        }
        if sections.isEmpty,
           let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([CachedSection].self, from: data),
           !cached.isEmpty {
            sections = cached.map { ($0.name, $0.items) }
        }
        if !force, !sections.isEmpty,
           let at = UserDefaults.standard.object(forKey: cacheDateKey) as? Date,
           Date().timeIntervalSince(at) < 1800 { return }
        loadGen += 1; let gen = loadGen; let key = tmdbKey
        loading = true; error = nil
        let defs = Self.sectionDefs()
        var collected: [String: [TMDBItem]] = [:]
        var failed: [String] = []
        // 并发上限 6 分批（旧版 4+14 全并发），单分区失败记名可重试不吞成空
        for batchStart in stride(from: 0, to: defs.count, by: 6) {
            let batch = Array(defs[batchStart..<min(batchStart + 6, defs.count)])
            await withTaskGroup(of: (String, [TMDBItem]?).self) { group in
                for (name, path) in batch {
                    group.addTask { (name, try? await self.fetch(path, key: key)) }
                }
                for await (name, items) in group {
                    if let items { collected[name] = items } else { failed.append(name) }
                }
            }
            guard gen == loadGen else { return }
        }
        let result = defs.compactMap { d -> (String, [TMDBItem])? in
            guard let items = collected[d.0], !items.isEmpty else { return nil }
            return (d.0, items)
        }
        if result.isEmpty {
            if sections.isEmpty { error = "TMDB 分区全部加载失败，检查 Key 与网络后重试" }
        } else {
            sections = result
            if let data = try? JSONEncoder().encode(
                result.map { CachedSection(name: $0.0, items: $0.1) }) {
                UserDefaults.standard.set(data, forKey: cacheKey)
                UserDefaults.standard.set(Date(), forKey: cacheDateKey)
            }
        }
        failedSections = defs.map(\.0).filter { failed.contains($0) }
        if gen == loadGen { loading = false }
    }
}

struct TMDBGridView: View {
    let title: String
    let initial: [TMDBItem]
    let path: String
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @State private var items: [TMDBItem] = []
    @State private var page = 1
    @State private var loading = false
    @State private var year = 0
    @State private var genre = 0
    @State private var loadGen = 0
    @State private var loadingGen = -1
    @State private var hasMore = true
    private let genres: [(String, Int)] = [("全部",0),("动作",28),("喜剧",35),("爱情",10749),("科幻",878),("悬疑",9648),("恐怖",27),("剧情",18),("动画",16),("犯罪",80),("战争",10752)]
    // run351:430 type-check 超时拆分：body 只组装，筛选栏/网格/格子各单独 type-check，逻辑零改动
    private var yearOptions: [Int] {
        [0] + (0...8).map { Calendar.current.component(.year, from: Date()) - $0 }
    }
    var body: some View {
        VStack(spacing: 0) {
            yearFilterBar
            genreFilterBar
            gridScroll
        }
    }
    @ViewBuilder private var yearFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(yearOptions, id: \.self) { y in
                    filterChip(label: y == 0 ? "全部年份" : "\(y)", selected: year == y) {
                        year = y; Task { await reload() }
                    }
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
        }
    }
    @ViewBuilder private var genreFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(genres, id: \.1) { g in
                    filterChip(label: g.0, selected: genre == g.1) {
                        genre = g.1; Task { await reload() }
                    }
                }
            }.padding(.horizontal, 16).padding(.bottom, 8)
        }
    }
    private func filterChip(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .font(.subheadline.bold())
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(selected ? Theme.accent : Theme.accentSoft, in: Capsule())
            .overlay(Capsule().stroke(selected ? Color.clear : Theme.chipBorder, lineWidth: 1))
            .foregroundStyle(selected ? .white : .primary)
            .buttonStyle(PressableButtonStyle())
    }
    @ViewBuilder private var gridScroll: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 16) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    gridCell(idx: idx, item: item)
                }
            }.padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if items.isEmpty {
                items = initial
                if initial.isEmpty { await loadMore() }
            }
        }
    }
    private func gridCell(idx: Int, item: TMDBItem) -> some View {
        NavigationLink { TMDBDetailView(item: item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PosterImage(urlString: item.posterURL)
                    .aspectRatio(0.72, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                Text(item.year).font(.caption2).foregroundStyle(.secondary)
            }
        }.buttonStyle(PressableButtonStyle())
        .onAppear { if idx >= items.count - 9 { Task { await loadMore() } } }
    }
    private func reload() async {
        loadGen += 1; let gen = loadGen
        page = 0; items = []; hasMore = true
        await loadMore(gen: gen)
    }
    private func loadMore() async {
        await loadMore(gen: loadGen)
    }
    private func loadMore(gen: Int) async {
        guard gen == loadGen, hasMore, !(loading && loadingGen == gen) else { return }
        loading = true; loadingGen = gen; page += 1
        let reqPage = page; let reqYear = year; let reqGenre = genre; let reqKey = tmdbKey
        var fullPath = path
        if reqYear > 0 {
            fullPath += path.contains("movie") ? "&primary_release_year=\(reqYear)" : "&first_air_date_year=\(reqYear)"
        }
        if reqGenre > 0 {
            // 分区 path 里可能已有 with_genres，先剥掉再拼，避免重复参数
            if let r = fullPath.range(of: "&with_genres=") {
                let tail = fullPath[r.upperBound...]
                let rest = tail.firstIndex(of: "&").map { String(tail[$0...]) } ?? ""
                fullPath = String(fullPath[..<r.lowerBound]) + rest
            }
            fullPath += "&with_genres=\(reqGenre)"
        }
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + fullPath)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: reqKey),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "page", value: String(reqPage))]
        var ok = false
        if let url = comps.url, let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(TMDBResponse.self, from: data),
           gen == loadGen {
            ok = true
            let fresh = decoded.results.filter { r in !items.contains { $0.id == r.id } }
            items += fresh
            hasMore = !fresh.isEmpty && (decoded.total_pages.map { reqPage < $0 } ?? true)
        }
        if gen == loadGen {
            if !ok { page = max(0, page - 1) } // 失败回滚，页脚重试不跳页
            loading = false
        }
    }
}

struct TMDBSeasonInfo: Codable, Identifiable, Hashable {
    var id: Int
    var season_number: Int
    var name: String?
    var episode_count: Int?
}
struct TMDBTVDetail: Codable { var seasons: [TMDBSeasonInfo]? }
struct TMDBEpisodeInfo: Codable, Identifiable, Hashable {
    var id: Int
    var episode_number: Int
    var name: String?
    var overview: String?
    var air_date: String?
    var runtime: Int?
    var still_path: String?
    // TMDB still_path 是相对路径（/xxx.jpg），拼 image CDN w300（still 合法尺寸
    // w92/w185/w300/original，无需鉴权）；容忍已是完整 URL / 缺前导斜杠 / 带空白
    var stillURL: String? {
        let t = still_path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if t.isEmpty { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        return "https://image.tmdb.org/t/p/w300" + (t.hasPrefix("/") ? t : "/" + t)
    }
}
struct TMDBSeasonDetail: Codable { var episodes: [TMDBEpisodeInfo]? }


struct TMDBCastMember: Codable, Identifiable, Hashable {
    var id: Int
    var name: String
    var character: String?
    var profile_path: String?
    var order: Int?
}
struct TMDBCreditsResponse: Codable { var cast: [TMDBCastMember]? }
struct TMDBImagesResponse: Codable {
    struct Img: Codable, Hashable { var file_path: String? }
    var backdrops: [Img]?
    var posters: [Img]?
}
// 资源画质分组：只按线路名+集名里的画质标记分桶（模块名带 4K 字样会误桶，不参与），
// 顺序 4K→1080→720→其他（录屏排版）；4K 只认 4K/2160/UHD 实际标记，
// 蓝光/原盘多为 1080P 归 1080P（1080 原盘不再误桶 4K，带 4K 标记才进 4K）
enum QualityBucket {
    static func bucket(_ text: String) -> String {
        let t = text.lowercased()
        if t.contains("4k") || t.contains("2160") || t.contains("uhd") { return "4K" }
        if t.contains("1080") || t.contains("蓝光") || t.contains("原盘")
            || t.contains("超清") || t.contains("超高清") { return "1080P" }
        if t.contains("720") || t.contains("高清") { return "720P" }
        return "其他"
    }
    static let order = ["4K", "1080P", "720P", "其他"]
    // 画质优先排序键：4K 最小；播放行默认选最高画质变体用
    static func rank(_ bucket: String) -> Int { order.firstIndex(of: bucket) ?? order.count }
    // 格式徽标（用户令并入资源卡）：只认线路名+集名里的明确标记，
    // 无标记不编造。杜比全景声/Atmos 是音频标记，不冒充杜比视界；
    // 裸「杜比/Dolby」（非全景声语境）按站方简写认杜比档。
    // SDR 与杜比/HDR 互斥展示：同名带杜比/HDR 时不再挂 SDR
    static func badges(_ text: String) -> [String] {
        let t = text.lowercased()
        func token(_ pattern: String) -> Bool {
            RegexCache.matches("(?<![a-z0-9])" + pattern + "(?![a-z0-9])", in: t)
        }
        let atmos = token("atmos") || t.contains("全景声")
        // 剥掉全景声语境再判杜比视频档，防「杜比全景声」误升杜比视界
        var video = t
        for phrase in ["dolby atmos", "dolbyatmos", "杜比全景声", "全景声"] {
            video = video.replacingOccurrences(of: phrase, with: " ")
        }
        let vision = video.contains("杜比视界") || video.contains("杜比影像")
            || video.contains("dolby vision") || video.contains("dolbyvision")
            || RegexCache.matches("(?<![a-z0-9])(dv|dovi)(?![a-z0-9])", in: video)
        let dolby = vision || video.contains("杜比")
            || RegexCache.matches("(?<![a-z0-9])dolby(?![a-z0-9])", in: video)
        // HDR 形态补全：HDR10Plus/HDR Vivid 旧版 token 边界全漏（hdr 后
        // 紧跟 10plus/vivid 非分隔），高动态范围中文标记同漏
        let hdr = token("hdr10\\+") || token("hdr10plus") || token("hdr10")
            || token("hdr") || token("hlg") || token("hdrvivid")
            || t.contains("hdr vivid") || t.contains("高动态范围")
        var out: [String] = []
        if vision { out.append("杜比视界") } else if dolby { out.append("杜比") }
        if hdr { out.append("HDR") }
        if atmos { out.append("Atmos") }
        if !dolby, !hdr, token("sdr") { out.append("SDR") }
        return out
    }
    // 编码徽标（线路列表行）：只认名称里明确标记，无标记不编造；
    // HEVC/H.265/x265 归一 HEVC，AVC/H.264/x264 归一 AVC
    static func codecBadges(_ text: String) -> [String] {
        let t = text.lowercased()
        var out: [String] = []
        if t.contains("hevc") || t.contains("h.265") || t.contains("h265") || t.contains("x265") {
            out.append("HEVC")
        } else if t.contains("avc") || t.contains("h.264") || t.contains("h264") || t.contains("x264") {
            out.append("AVC")
        }
        if t.contains("av1") { out.append("AV1") }
        if t.contains("vp9") { out.append("VP9") }
        out += badges(text)
        return out
    }
    // HDR10 路由判据（名称侧）：明确 HDR 标记且非杜比视界/杜比档；
    // 杜比保留 Aether（FS 免费版 P5 绿屏），设置关转 SDR 时不路由
    static func isHDR10Name(_ text: String) -> Bool {
        let found = badges(text)
        // 明确 SDR 与 HDR 同现（HDR转SDR/SDR版）实际是 SDR 或双版歧义：
        // 名称不路由，交流内预探定案，防 SDR 片误进 FS 转色
        let explicitSDR = RegexCache.matches(
            "(?<![a-z0-9])sdr(?![a-z0-9])", in: text.lowercased())
        return found.contains("HDR") && !explicitSDR
            && !found.contains("杜比视界") && !found.contains("杜比")
    }
    static func isDolbyVisionName(_ text: String) -> Bool {
        badges(text).contains("杜比视界")
    }
    static var hdrRouteFSEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.hdrToSDR) as? Bool ?? true
    }
    // 同画质格式排序键：杜比 > HDR > SDR > 无标记；Atmos 只挂徽标不参与
    static func formatRank(_ text: String) -> Int {
        let found = badges(text)
        if found.contains("杜比视界") || found.contains("杜比") { return 0 }
        if found.contains("HDR") { return 1 }
        if found.contains("SDR") { return 2 }
        return 3
    }
    // 文件名里解析大小（2.0GB/800MB 等）作同画质码率代理；无大小回 0 不编造。
    // 收窄口径：数字须有左边界（前字非字母数字，不抓 EP12GB 这类尾巴数字；
    // 点号是文件名分隔符放行，HDR.18.5GB 要能抓）、单位只认
    // TB/GB/MB/KB 全称（单字母 G/M 会误抓 5G/60M，混写 Mb/Gb 是比特不认）、
    // 单位后跟字母或 /s 是码率（10Mbps/10MB/s）不抓
    static func parseSize(_ text: String) -> Double {
        let pattern = #"(?<![0-9A-Za-z])([0-9]+(?:\.[0-9]+)?)\s*(TB|GB|MB|KB|tb|gb|mb|kb)(?![A-Za-z]|/s(?![A-Za-z]))"#
        guard let re = RegexCache.regex(pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numRange = Range(m.range(at: 1), in: text),
              let unitRange = Range(m.range(at: 2), in: text),
              let value = Double(text[numRange]) else { return 0 }
        switch text[unitRange].uppercased() {
        case "TB": return value * 1_099_511_627_776
        case "GB": return value * 1_073_741_824
        case "MB": return value * 1_048_576
        case "KB": return value * 1_024
        default: return 0
        }
    }
    // 同集只留最优三个（用户定版）：画质优先，同画质先比格式（杜比>HDR>SDR）再比码率/大小，
    // 无速度数据按原顺序不编造；三个名额尽量不同档（一档一个最优），
    // 不足三档才同档补第二优。返回按综合排序（第一即播放默认）
    static func pickTop3<T>(_ items: [T], bucket: (T) -> String, size: (T) -> Double,
                            formatRank: (T) -> Int = { _ in 3 }) -> [T] {
        // 综合排序：画质档 > 同档格式（杜比>HDR>SDR>无标记）> 大小 > 原序。
        // 排序键每元素只算一次（旧版比较器里反复算徽标/大小，O(n log n) 次）
        typealias Keyed = (offset: Int, element: T, rank: Int, format: Int, size: Double)
        func precedes(_ a: Keyed, _ b: Keyed) -> Bool {
            if a.rank != b.rank { return a.rank < b.rank }
            if a.format != b.format { return a.format < b.format }
            if a.size != b.size { return a.size > b.size }
            return a.offset < b.offset
        }
        let sorted: [Keyed] = items.enumerated().map {
            (offset: $0.offset, element: $0.element,
             rank: rank(bucket($0.element)),
             format: formatRank($0.element), size: size($0.element))
        }.sorted(by: precedes)
        guard items.count > 3 else { return sorted.map(\.element) }
        var picked: [Keyed] = []
        var pickedBuckets = Set<String>()
        for entry in sorted where picked.count < 3 {
            if pickedBuckets.insert(bucket(entry.element)).inserted { picked.append(entry) }
        }
        if picked.count < 3 {
            let pickedOffsets = Set(picked.map(\.offset))
            for entry in sorted where picked.count < 3 && !pickedOffsets.contains(entry.offset) {
                picked.append(entry)
            }
        }
        return picked.sorted(by: precedes).map(\.element)
    }
}

// 档位/线路类型分组（用户追加）：百度/夸克/UC/115/阿里/迅雷/天翼/123/无限/直连
// 各成一组不跨组抢名额，每组内留最优三个；组序无测速数据按站方原序（首现顺序），
// 不编造速度。认不出的线路以线路名自成一组（等各成一组）
enum DriveGroup {
    // 大组：网盘类型。先认网盘名（夸克无限属夸克、UC无限属UC，不因「无限」
    // 误并百度）；「无限」只作兜底——无网盘名的裸「无限」是百度无限简写，归百度
    static func major(_ lineName: String) -> String {
        let t = lineName.lowercased()
        if t.contains("百度") { return "百度" }
        if t.contains("夸克") { return "夸克" }
        // UC/115/123 边界匹配，与 sub 同口径，防英文词/长数字误认
        if RegexCache.matches("(?<![a-z])uc(?![a-z])", in: t) { return "UC" }
        if RegexCache.matches("(?<![0-9])115(?![0-9])", in: t) { return "115" }
        if t.contains("阿里") { return "阿里" }
        if t.contains("迅雷") { return "迅雷" }
        if t.contains("天翼") { return "天翼" }
        if RegexCache.matches("(?<![0-9])123(?![0-9])", in: t) { return "123" }
        if t.contains("直连") { return "直连" }
        if t.contains("无限") { return "百度" }
        let name = lineName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "其他" : name
    }
    // 子组（档位池）：已知网盘一律归一化为规范池名（百度/百度无限/夸克/
    // 夸克无限/UC/UC无限/115/阿里/迅雷/天翼/123/直连，带「无限」加后缀），
    // 站方写法差异（百度网盘/阿里云盘/夸克网盘4K-2 等）不再各成一池；
    // 未知线路保留原名，只剥画质词与镜像后缀 -2/-3/-4
    static func sub(_ lineName: String) -> String {
        let t = lineName.lowercased()
        // 顺序与 major 一致；UC/115/123 用边界匹配防英文词/长数字误认
        let known: [(token: String, canonical: String)] = [
            ("百度", "百度"), ("夸克", "夸克"),
            ("(?<![a-z])uc(?![a-z])", "UC"),
            ("(?<![0-9])115(?![0-9])", "115"),
            ("阿里", "阿里"), ("迅雷", "迅雷"), ("天翼", "天翼"),
            ("(?<![0-9])123(?![0-9])", "123"), ("直连", "直连"),
        ]
        for entry in known
        where RegexCache.matches(entry.token, in: t) {
            // 直连无无限池；其余已知网盘带「无限」归无限池
            if entry.canonical != "直连", t.contains("无限") {
                return entry.canonical + "无限"
            }
            return entry.canonical
        }
        var name = lineName
        for token in ["2160P", "2160", "1080P", "1080", "720P", "720", "4K", "UHD",
                      "原盘", "蓝光", "超高清", "超清", "高清"] {
            name = name.replacingOccurrences(of: token, with: "", options: [.caseInsensitive])
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        // 镜像后缀：尾部 -数字（-2/-3/-4…）剥掉归池；循环防 -2-3 连缀
        while let dash = name.lastIndex(of: "-") {
            let tail = name[name.index(after: dash)...]
            guard !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) else { break }
            name = String(name[..<dash])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t-_|·/"))
        }
        if name.isEmpty { return major(lineName) }
        // 裸「无限」=百度无限简写，与百度无限同池；未知线路带无限保留原名
        if name == "无限" { return "百度无限" }
        return name
    }
    // 组头去重判据：单子组且子组名与大组名相同/互为前缀（百度/百度精选、
    // 专享/专享4K）只留大组一行；多子组保留子组头区分档位池
    static func isRedundantSub(major: String, sub: String, subCount: Int) -> Bool {
        subCount == 1 && (sub == major || sub.hasPrefix(major) || major.hasPrefix(sub))
    }
    // 两层全量分组（同壳不同策的分组底座）：大组（首现顺序，无测速不编造
    // 速度）→ 档位子组（首现顺序）→ 组内全量，画质优先、同画质比大小、
    // 其余原序。模块精选与猫源全量共用此分组，只差展示策略
    static func groupTwoLevel<T>(_ items: [T], line: (T) -> String,
                                 bucket: (T) -> String, size: (T) -> Double,
                                 formatRank: (T) -> Int = { _ in 3 })
        -> [(major: String, subs: [(sub: String, entries: [T])])] {
        var majorOrder: [String] = []
        var subOrder: [String: [String]] = [:]
        var grouped: [String: [String: [T]]] = [:]
        for item in items {
            let lineName = line(item)
            let m = major(lineName), s = sub(lineName)
            if grouped[m] == nil { majorOrder.append(m) }
            if grouped[m]?[s] == nil { subOrder[m, default: []].append(s) }
            grouped[m, default: [:]][s, default: []].append(item)
        }
        return majorOrder.map { m in
            (major: m, subs: (subOrder[m] ?? []).map { s in
                // 排序键每元素只算一次，不在比较器里反复算徽标/大小
                (sub: s, entries: (grouped[m]?[s] ?? []).enumerated().map {
                    (offset: $0.offset, element: $0.element,
                     rank: QualityBucket.rank(bucket($0.element)),
                     format: formatRank($0.element), size: size($0.element))
                }.sorted {
                    if $0.rank != $1.rank { return $0.rank < $1.rank }
                    if $0.format != $1.format { return $0.format < $1.format }
                    if $0.size != $1.size { return $0.size > $1.size }
                    return $0.offset < $1.offset
                }.map(\.element))
            })
        }
    }
}

// 选集资源对位：先按集名集号匹配（线路集数不足/起始集号偏移时不错位），
// 集名全无集号才按索引；对不上返回 nil，调用方跳过该线路，不展开全部集数刷屏
enum EpisodeMatcher {
    // 复数对位：同线路同集多清晰度变体（百度/夸克一集 4K/1080/720 多文件）全量返回，
    // 不再 first 截断只剩首个。去重只去完全相同条目（同 id+同名），
    // 不同清晰度/大小/后缀（名或 id 任一不同）一律保留
    static func matchAll(_ episodes: [DetailResult.Episode], number: Int) -> [DetailResult.Episode] {
        guard number > 0, !episodes.isEmpty else { return [] }
        let hits = episodes.filter { DanmakuTitle.episodeNumber(in: $0.name) == number }
        if !hits.isEmpty {
            var seen = Set<String>()
            return hits.filter { seen.insert($0.id + "|" + $0.name).inserted }
        }
        let anyNumbered = episodes.contains { DanmakuTitle.episodeNumber(in: $0.name) != nil }
        if anyNumbered { return [] }
        return episodes.indices.contains(number - 1) ? [episodes[number - 1]] : []
    }
    // 单数对位（播放行等）：同集变体里选最优，画质优先、同画质先比格式再比大小、
    // 再同则原序（旧版只比画质 rank，同画质恒取首项）
    static func match(_ episodes: [DetailResult.Episode], number: Int) -> DetailResult.Episode? {
        // 排序键每元素只算一次，不在比较器里反复算
        matchAll(episodes, number: number).enumerated().map {
            (offset: $0.offset, element: $0.element,
             rank: QualityBucket.rank(QualityBucket.bucket($0.element.name)),
             format: QualityBucket.formatRank($0.element.name),
             size: QualityBucket.parseSize($0.element.name))
        }.min {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.format != $1.format { return $0.format < $1.format }
            if $0.size != $1.size { return $0.size > $1.size }
            return $0.offset < $1.offset
        }?.element
    }
}

// 同壳不同策共享组头：模块精选 / 猫源全量共用同一组头与徽标，
// 策略差异只在条目截取与折叠，不另起一套排版。组题必标精选/全量
struct ResourceStrategyBadge: View {
    var label: String
    var body: some View {
        Text(label).font(.caption2.bold())
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Theme.accent.opacity(0.14), in: Capsule())
            .foregroundStyle(Theme.accent)
    }
}
struct ResourceGroupHeader: View {
    var title: String
    var strategy: String
    var shown: Int
    var total: Int
    var font: Font = .headline
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(font)
            ResourceStrategyBadge(label: strategy)
            Text(shown == total ? "\(total)" : "\(shown)/\(total)")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}
// Rex 画质 tab：全部/4K/1080P/720P/其他，只显实际有资源的档位+计数，
// 四详情共用同一组件；选中 accent 胶囊，未选卡色胶囊
struct QualityTabBar: View {
    @Binding var selected: String
    var counts: [String: Int]
    var body: some View {
        let tabs = ["全部"] + QualityBucket.order.filter { (counts[$0] ?? 0) > 0 }
        if tabs.count > 2 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(tabs, id: \.self) { tab in
                        Button {
                            withAnimation(Theme.Motion.fast) { selected = tab }
                        } label: {
                            Text(tab == "全部" ? "全部 \(counts.values.reduce(0, +))"
                                               : "\(tab) \(counts[tab] ?? 0)")
                                .font(.subheadline.weight(selected == tab ? .bold : .regular))
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(selected == tab ? AnyShapeStyle(Theme.accent)
                                                            : AnyShapeStyle(Theme.card),
                                            in: Capsule())
                                .foregroundStyle(selected == tab ? .white : .primary)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityAddTraits(selected == tab ? .isSelected : [])
                    }
                }
                .padding(.trailing, 4)
            }
            .detailHorizontalBleed()
        }
    }
}

// 四详情共用评分行：左卡数据源评分（TMDB/站方/Emby），右卡豆瓣。
// 无分数明说暂无评分/暂无数据源，不编造；四详情同壳同位（简介后）
struct DetailRatingRow: View {
    var primaryLabel: String
    var primaryValue: Double?
    var primarySuffix: String = ""
    var doubanValue: Double? = nil
    var body: some View {
        HStack(spacing: 12) {
            ratingCard(label: primaryLabel, value: primaryValue,
                       suffix: primarySuffix, emptyText: "暂无评分")
            ratingCard(label: "豆瓣", value: doubanValue,
                       suffix: "", emptyText: "暂无数据源")
        }
    }
    private func ratingCard(label: String, value: Double?,
                            suffix: String, emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.bold()).foregroundStyle(.secondary)
            if let v = value, v > 0 {
                Text(String(format: "★ %.1f", v) + suffix).font(.title3.bold())
            } else {
                Text(emptyText).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
    }
}

// 模块精选展开钮：精选 3 之外还有条目才出现，点开全量、再点收回精选
struct ShowAllResourcesButton: View {
    var total: Int
    var expanded: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(expanded ? "收起精选" : "查看全部 \(total)")
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
            }
            .font(.caption.bold()).foregroundStyle(Theme.accent)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(PressableButtonStyle())
    }
}



// Rex 背景随海报：海报平均色渐变铺全页（PosterImage.cachedTint 真取色，
// 退修·背景取色），模糊图层保留作质感；取色未命中先模糊层、海报入缓存后
// 淡入主色，不白闪。四详情共用；图失败回退 Theme.bg 不抢内容。
struct DetailBackdrop: View {
    var urlString: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    @State private var tint: Color? = nil
    var body: some View {
        ZStack {
            Theme.bg
            if let tint {
                LinearGradient(colors: [tint.opacity(0.55), tint.opacity(0.18), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
                    .transition(.opacity)
            }
            PosterImage(urlString: urlString, module: module, baseURL: baseURL,
                        onLoaded: { ui in
                            // 事件驱动取色：海报落位即算主色（后台采样），
                            // 不再轮询等缓存（慢网晚到同样命中）
                            Task.detached(priority: .utility) {
                                let hit = PosterImage.averageColor(of: ui)
                                await MainActor.run {
                                    if let hit {
                                        withAnimation(Theme.Motion.base) {
                                            tint = Color(uiColor: hit)
                                        }
                                    }
                                }
                            }
                        })
                .blur(radius: 60)
                .opacity(tint == nil ? 0.35 : 0.18)
                .scaleEffect(1.4)
            LinearGradient(colors: [.clear, Theme.bg.opacity(0.72), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: (module?.id ?? baseURL ?? "") + "|" + (urlString ?? "")) {
            tint = nil
            // 首查缓存命中即上色；未命中等 PosterImage onLoaded 事件，
            // 不轮询、不为背景色单独发请求。换图 task 重启旧结果不串。
            let hit = await Task.detached(priority: .utility) {
                PosterImage.cachedTint(urlString: urlString, module: module,
                                       baseURL: baseURL)
            }.value
            if let hit, !Task.isCancelled {
                withAnimation(Theme.Motion.base) { tint = Color(uiColor: hit) }
            }
        }
    }
}

// MARK: - Rex 沉浸头图（四详情统一）：到顶沉浸、标题/元信息/评分压图底、
// 元信息毛玻璃胶囊、上滚视差（图慢移+放大防露边）、下拉放大
struct DetailHeroHeader<ImageContent: View>: View {
    let title: String
    let meta: String
    @ViewBuilder var image: () -> ImageContent
    var body: some View {
        GeometryReader { geo in
            let minY = geo.frame(in: .global).minY
            ZStack(alignment: .bottom) {
                image()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .scaleEffect(minY > 0 ? 1 + minY / 300 : 1.15)
                    .offset(y: minY < 0 ? -minY * 0.35 : 0)
                LinearGradient(colors: [.clear, Theme.bg.opacity(0.55), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
                VStack(spacing: 8) {
                    Text(title).font(.title2.bold())
                        .multilineTextAlignment(.center).lineLimit(3)
                        .padding(.horizontal, 28)
                    if !meta.isEmpty {
                        Text(meta).font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                .padding(.bottom, 8)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}

extension View {
    // 详情横滚全宽到边：抵消页面 20 边距，内容首尾仍留 20 内边距，
    // 滑动时卡片能滑到屏幕边缘不被空条阻隔（Rex 规格）
    func detailHorizontalBleed() -> some View {
        padding(.horizontal, -20)
            .contentMargins(.horizontal, 20, for: .scrollContent)
    }
}

// MARK: - 播放资源线路卡/列表（参考格式：卡横滚，点卡弹线路列表）
// 卡：线路名 + 展开标 / 路径（截断去 query 防 token 露出）/ 来源 + 选中勾。
// 列表 sheet：来源名 (n) + 关闭，行=完整线路名/说明/编码徽标/勾选，
// 点行即播（destination 导航或 action 回调，猫源走 action 关 sheet 后解析）。
struct ResourceLineOption: Identifiable {
    var id: String
    var title: String      // 线路完整名
    var path: String       // 路径/集名副行
    var source: String     // 来源（模块/站源/服务器名）
    var desc: String       // 说明（画质 · 集名等）
    var badgeText: String  // 编码徽标认字文本
    // 路径展示：URL/路径只留尾部两段加省略号、剥 query/fragment；
    // 非路径形态（纯 id/集名）回退 fallback，不把令牌类 id 整串露出
    static func displayPath(_ raw: String, fallback: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.contains("/") else { return fallback }
        if let cut = t.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            t = String(t[..<cut])
        }
        let parts = t.split(separator: "/").map(String.init)
            .filter { !$0.isEmpty && !$0.contains(":") }
        guard parts.count >= 2 else { return fallback }
        return "…/" + parts.suffix(2).joined(separator: "/")
    }
}
struct ResourceLineCard: View {
    var option: ResourceLineOption
    var selected: Bool
    var icon: String = "puzzlepiece.extension.fill"
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(option.title).font(.footnote.bold())
                    .lineLimit(2).truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.bold()).foregroundStyle(.secondary)
            }
            Text(option.path).font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption).foregroundStyle(Theme.accent)
                Text(option.source).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.green : Color.secondary.opacity(0.5))
            }
        }
        // Rex 尺寸：卡 156×88（退修定高88），标题 2 行截断、点开看全名；
        // 计数在组头（ResourceGroupHeader shown/total），卡内不重复
        .frame(width: 136, height: 68, alignment: .leading)
        .padding(10) // 含内边距总尺寸 156×88
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
            .stroke(selected ? Color.green.opacity(0.6) : .clear, lineWidth: 1.5))
        .accessibilityElement(children: .combine)
        .accessibilityLabel([option.title, option.path, option.source,
                             selected ? "已选" : ""].filter { !$0.isEmpty }
            .joined(separator: "，"))
    }
}
struct ResourceLineSheetData: Identifiable {
    let id = UUID()
    var title: String
    var options: [ResourceLineOption]
    var selectedId: String?
    var onSelect: (ResourceLineOption) -> Void = { _ in }
    var destination: ((ResourceLineOption) -> AnyView)? = nil
    var action: ((ResourceLineOption) -> Void)? = nil
}
struct ResourceLineListSheet: View {
    let data: ResourceLineSheetData
    @Environment(\.dismiss) private var dismiss
    @State private var selectedId: String?
    init(data: ResourceLineSheetData) {
        self.data = data
        _selectedId = State(initialValue: data.selectedId ?? data.options.first?.id)
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(data.options) { option in
                        if let destination = data.destination {
                            NavigationLink { destination(option) } label: {
                                row(option)
                            }
                            .buttonStyle(PressableButtonStyle())
                            .simultaneousGesture(TapGesture().onEnded {
                                selectedId = option.id
                                data.onSelect(option)
                            })
                        } else {
                            Button {
                                selectedId = option.id
                                data.onSelect(option)
                                dismiss()
                                data.action?(option)
                            } label: { row(option) }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                }
                .padding(16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("\(data.title) (\(data.options.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
    private func row(_ option: ResourceLineOption) -> some View {
        let badges = QualityBucket.codecBadges(option.badgeText)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(option.title).font(.headline)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if !option.desc.isEmpty {
                    Text(option.desc).font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !badges.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(badges, id: \.self) { badge in
                            Text(badge).font(.caption.bold().italic())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: selectedId == option.id
                  ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.title3)
                .foregroundStyle(selectedId == option.id
                                 ? Color.green : Color.secondary.opacity(0.6))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([option.title, option.desc,
                             selectedId == option.id ? "已选" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，"))
    }
}

struct TMDBDetailView: View {
    let item: TMDBItem
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject var watchlist = WatchlistStore.shared
    @State private var matches: [(JSModule, DetailResult, Item)] = []
    @State private var embyMatches: [(EmbyServer, EmbyItem)] = []
    // 初始即匹配中：转场首帧骨架/匹配文案，不闪「暂无资源」（BUG-22）
    @State private var matching = true
    @State private var searchedModules = 0
    @State private var enabledModuleCount = 0
    @State private var seasons: [TMDBSeasonInfo] = []
    @State private var selectedSeason = 1
    @State private var episodes: [TMDBEpisodeInfo] = []
    @State private var episodesLoaded = false
    @State private var selectedEpisode: TMDBEpisodeInfo?
    @State private var embyDiag = ""
    @State private var matchGen = 0
    @State private var seasonGen = 0
    // 模块精选展开态：key=大组|档位子组，展开后该组全量、其余仍精选 3
    @State private var expandedResourceGroups: Set<String> = []
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedResourceId: String?
    @State private var qualityTab = "全部"
    @State private var cast: [TMDBCastMember] = []
    @State private var stills: [String] = []
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    // 切季/首载集数加载期：selectedEpisode 已清、episodes 未到，
    // 资源区只显骨架，不按未选集展开全部集数刷屏
    private var episodesLoading: Bool { item.isTV && !episodesLoaded }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DetailHeroHeader(title: item.displayTitle, meta: metaLine) {
                    PosterImage(urlString: item.backdrop_path.map { "https://image.tmdb.org/t/p/w1280" + $0 } ?? item.posterURL)
                }
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        if let first = firstPlayable {
                            let source = first.1
                            let ep = first.2
                            NavigationLink {
                                PlayerPage(module: first.0, detail: first.3, source: source, episode: ep, sourceItem: first.4)
                            } label: {
                                Label(selectedEpisode.map { "播放第\($0.episode_number)集" } ?? "播放", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else if !episodesLoading, let em = embyMatches.first {
                            NavigationLink {
                                EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
                            } label: {
                                Label("播放（Emby）", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else {
                            Label(episodesLoading ? "加载集数中…" : (matching ? "匹配资源中…" : (selectedEpisode != nil && !matches.isEmpty ? "该集暂无资源" : "暂无资源")), systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                                .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                .foregroundStyle(.white)
                        }
                        Button { watchlist.toggleItem(item) } label: {
                            Image(systemName: watchlist.containsItem(item) ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 54, height: 54)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    if let overview = item.overview, !overview.isEmpty {
                        ExpandableText(text: overview)
                    }
                    ratingRow
                    if item.isTV {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if let sel = selectedEpisode {
                                Text("已选第\(sel.episode_number)集").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if !seasons.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 8) {
                                    ForEach(seasons) { s in
                                        Button(s.name ?? "第\(s.season_number)季") {
                                            guard selectedSeason != s.season_number else { return }
                                            selectedSeason = s.season_number
                                            selectedEpisode = nil
                                            episodes = []; episodesLoaded = false
                                            Task { await loadEpisodes() }
                                        }
                                        .font(.subheadline.weight(selectedSeason == s.season_number ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(selectedSeason == s.season_number ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                                        .foregroundStyle(selectedSeason == s.season_number ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                        }
                        if episodes.isEmpty {
                            if episodesLoaded {
                                Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                // 集数骨架与真实集行同高，内容到齐原位替换
                                VStack(spacing: 10) {
                                    ForEach(0..<3, id: \.self) { _ in SkeletonBlock(height: 74, radius: Theme.Radius.l) }
                                }
                            }
                        }
                        if !episodes.isEmpty {
                            ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(episodes) { ep in
                                        Button { selectEpisode(ep) } label: {
                                            VStack(alignment: .leading, spacing: 8) {
                                                PosterImage(urlString: ep.stillURL,
                                                            fallbackURLStrings: [item.backdrop_path.map {
                                                                "https://image.tmdb.org/t/p/w300" + ($0.hasPrefix("/") ? $0 : "/" + $0)
                                                            }, item.posterURL].compactMap { $0 },
                                                            fallbackEpisode: ep.episode_number,
                                                            primaryReason: ep.stillURL == nil ? "无单集剧照" : nil)
                                                    .frame(width: 168, height: 94)
                                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                                    .overlay(alignment: .bottomLeading) {
                                                        Text("\(ep.episode_number)")
                                                            .font(.caption2.bold()).foregroundStyle(.white)
                                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                                            .background(.black.opacity(0.55), in: Capsule())
                                                            .padding(6)
                                                    }
                                                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                                        .stroke(selectedEpisode?.id == ep.id ? Theme.accent : .clear, lineWidth: 3))
                                                Text(ep.name ?? "第\(ep.episode_number)集")
                                                    .font(.subheadline.weight(.medium)).lineLimit(1)
                                                    .foregroundStyle(selectedEpisode?.id == ep.id ? Theme.accent : .primary)
                                                Text([ep.air_date, ep.runtime.map { "\($0) 分钟" }]
                                                    .compactMap { $0 }.joined(separator: " · "))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                                if let overview = ep.overview, !overview.isEmpty {
                                                    Text(overview).font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(2).multilineTextAlignment(.leading)
                                                }
                                            }
                                            .frame(width: 168, alignment: .leading)
                                        }
                                        .buttonStyle(PressableButtonStyle())
                                        .id(ep.id)
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                            .onAppear {
                                if let sel = selectedEpisode {
                                    proxy.scrollTo(sel.id, anchor: .center)
                                }
                            }
                            .onChange(of: selectedEpisode?.id) { _, newId in
                                guard let newId else { return }
                                withAnimation { proxy.scrollTo(newId, anchor: .center) }
                            }
                            }
                        }
                    }
                    HStack {
                        Text("资源").font(.title3.bold())
                        if matching { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("已搜 \(searchedModules)/\(enabledModuleCount) 个模块")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !embyDiag.isEmpty {
                        Text(embyDiag).font(.caption).foregroundStyle(.secondary)
                    }
                    if matching && matches.isEmpty && embyMatches.isEmpty && !episodesLoading {
                        EpisodeGridSkeleton()
                    }
                    if store.modules.isEmpty {
                        Text("媒体库还没有模块，先去添加").font(.subheadline).foregroundStyle(.secondary)
                    } else if matches.isEmpty && embyMatches.isEmpty && !matching {
                        HStack(spacing: 12) {
                            Text("没有模块匹配到《\(item.displayTitle)》")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("重试匹配") {
                                matchGen += 1; searchedModules = 0; matching = true
                                Task {
                                    async let a: Void = matchEmby()
                                    async let b: Void = matchModules()
                                    _ = await (a, b)
                                }
                            }
                            .font(.subheadline.bold())
                        }
                    }
                    resourceSection
                    castSection
                    stillsSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
        }
        .background(DetailBackdrop(urlString: item.backdrop_path.map { "https://image.tmdb.org/t/p/w780" + $0 } ?? item.posterURL))
        .ignoresSafeArea(edges: .top)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar) // 沉浸头图导航毛玻璃（退修）
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .task {
            // 进页即匹配（Emby 与模块并行），点集只定位不再重搜
            async let c: Void = loadExtras()
            if item.isTV { await loadSeasons() }
            _ = await c
            async let a: Void = matchEmby()
            async let b: Void = matchModules()
            _ = await (a, b)
        }
    }


    private func selectEpisode(_ ep: TMDBEpisodeInfo) {
        guard selectedEpisode?.id != ep.id else { return }
        // 点集只过滤已匹配资源，不清空不全量重搜（旧版每点一集重搜全部模块，慢且闪空）
        selectedEpisode = ep
        expandedResourceGroups = []
        UserDefaults.standard.set(ep.episode_number,
                                  forKey: "tmdb.selectedEp.\(item.tmdbId).\(selectedSeason)")
    }

    // 大播放键目标：选集时按集号在全部匹配里找，对不上不回退第 1 集错位播放
    private var firstPlayable: (JSModule, DetailResult.Source, DetailResult.Episode, DetailResult, Item)? {
        if episodesLoading { return nil }
        // 同集多清晰度全量候选，播放行默认最高画质变体（线路名+集名分桶，画质优先）
        var best: (rank: Int, format: Int, size: Double, value: (JSModule, DetailResult.Source, DetailResult.Episode, DetailResult, Item))?
        for match in matches {
            for source in match.1.sources {
                let eps: [DetailResult.Episode]
                if let sel = selectedEpisode {
                    eps = EpisodeMatcher.matchAll(source.episodes, number: sel.episode_number)
                } else if item.isTV {
                    eps = Array(source.episodes.prefix(1))
                } else {
                    eps = source.episodes   // 电影多版本全量候选选最高画质
                }
                for ep in eps {
                    let rank = QualityBucket.rank(QualityBucket.bucket(source.name + " " + ep.name))
                    let format = QualityBucket.formatRank(source.name + " " + ep.name)
                    let size = QualityBucket.parseSize(ep.name)
                    if best == nil || rank < best!.rank
                        || (rank == best!.rank && format < best!.format)
                        || (rank == best!.rank && format == best!.format && size > best!.size) {
                        best = (rank, format, size, (match.0, source, ep, match.1, match.2))
                    }
                }
            }
        }
        return best?.value
    }

    // 续播/上次选中集号：本页记住的优先，其次历史记录同名条目集名解析/集序
    private var resumeEpisodeNumber: Int? {
        let saved = UserDefaults.standard.integer(forKey: "tmdb.selectedEp.\(item.tmdbId).\(selectedSeason)")
        if saved > 0 { return saved }
        guard let entry = HistoryStore.shared.entries.first(where: { $0.title == item.displayTitle }),
              let key = entry.progressKey else { return nil }
        let parts = key.split(separator: "|").map(String.init)
        guard let last = parts.last else { return nil }
        if let n = DanmakuTitle.episodeNumber(in: last) { return n }
        if (key.hasPrefix("emby|") || key.hasPrefix("cat|")), let idx = Int(last) {
            return idx + 1
        }
        return nil
    }

    private var ratingRow: some View {
        DetailRatingRow(primaryLabel: "TMDB", primaryValue: item.vote_average,
                        primarySuffix: item.vote_count.map { " · \($0) 票" } ?? "")
    }

    // 选集后的资源按画质分组（4K/1080P/720P/其他），每组横滚全量可见，不截断
    private struct ResourceEntry: Identifiable {
        var id: String
        var module: JSModule
        var detail: DetailResult
        var item: Item
        var source: DetailResult.Source
        var episode: DetailResult.Episode
        var bucket: String
    }
    private var resourceEntries: [ResourceEntry] {
        if episodesLoading { return [] }
        var out: [ResourceEntry] = []
        var seen = Set<String>()
        for match in matches {
            for source in match.1.sources {
                let eps: [DetailResult.Episode]
                if let sel = selectedEpisode {
                    // 复数对位：同集多清晰度变体全量进资源区，各按自己名称分画质桶；
                    // 集数不足/对不上跳过该线路，不展开全部集数错位刷屏
                    eps = EpisodeMatcher.matchAll(source.episodes, number: sel.episode_number)
                } else {
                    eps = source.episodes
                }
                for ep in eps {
                    // 带 match 条目 id+详情 id+集名：同模块多条目/同集多变体 id 不撞；
                    // 去重只去完全相同条目（同线路同 id 同名），不同清晰度保留
                    let entryId = "\(match.0.id)|\(match.2.id)|\(match.1.id)|\(source.id)|\(ep.id)|\(ep.name)"
                    guard seen.insert(entryId).inserted else { continue }
                    out.append(ResourceEntry(
                        id: entryId,
                        module: match.0, detail: match.1, item: match.2,
                        source: source, episode: ep,
                        bucket: QualityBucket.bucket(source.name + " " + ep.name)))
                }
            }
        }
        // 全量变体收集，分组择优在 resourceSection 按档位组内做；
        // 电视剧未选集时 out 是全部集数，section 不分组截断
        return out
    }
    private var resourceSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if episodesLoading {
                // 切季加载期只骨架：旧季资源不展开、全部集数不刷屏，集数到齐按选中集过滤
                EpisodeGridSkeleton()
            } else if !embyMatches.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Emby · \(embyMatches.count)").font(.headline)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(Array(embyMatches.enumerated()), id: \.offset) { pair in
                                let em = pair.element
                                NavigationLink {
                                    EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
                                } label: {
                                    // 与三板块资源卡同一套 156×88 小卡（旧
                                    // 小卡，不再高度不限）
                                    ResourceLineCard(
                                        option: ResourceLineOption(
                                            id: "\(em.0.id)|\(em.1.Id)",
                                            title: em.0.name,
                                            path: em.1.Name,
                                            source: "Emby",
                                            desc: em.1.Name,
                                            badgeText: em.1.Name),
                                        selected: pair.offset == 0,
                                        icon: "server.rack")
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .detailHorizontalBleed()
                }
            }
            // 同壳不同策·模块精选：网盘大组→档位子组全量分组，每子组默认
            // 精选最优 3，查看全部展开该组全量；电视剧未选集为全量不截断
            let pickedStrategy = selectedEpisode != nil || !item.isTV
            QualityTabBar(selected: $qualityTab,
                          counts: Dictionary(grouping: resourceEntries, by: \.bucket)
                              .mapValues(\.count))
            let tabEntries = qualityTab == "全部" ? resourceEntries
                : resourceEntries.filter { $0.bucket == qualityTab }
            let driveGroups: [(major: String, subs: [(sub: String, entries: [ResourceEntry])])] =
                pickedStrategy
                ? DriveGroup.groupTwoLevel(tabEntries,
                      line: { $0.source.name },
                      bucket: { $0.bucket },
                      size: { QualityBucket.parseSize($0.episode.name) },
                      formatRank: { QualityBucket.formatRank($0.source.name + " " + $0.episode.name) })
                : [(major: "全部", subs: [(sub: "全部", entries: tabEntries)])]
            ForEach(driveGroups, id: \.major) { drive in
                let driveTotal = drive.subs.reduce(0) { $0 + $1.entries.count }
                let driveShown = pickedStrategy
                    ? drive.subs.reduce(0) { sum, subGroup in
                        sum + (expandedResourceGroups.contains("\(drive.major)|\(subGroup.sub)")
                               ? subGroup.entries.count : min(3, subGroup.entries.count))
                      }
                    : driveTotal
                VStack(alignment: .leading, spacing: 10) {
                    ResourceGroupHeader(
                        title: drive.major,
                        strategy: pickedStrategy ? "精选" : "全量",
                        shown: driveShown, total: driveTotal)
                    ForEach(drive.subs, id: \.sub) { subGroup in
                        if !subGroup.entries.isEmpty {
                            let groupKey = "\(drive.major)|\(subGroup.sub)"
                            let expanded = expandedResourceGroups.contains(groupKey)
                            let shownEntries = (pickedStrategy && !expanded)
                                ? QualityBucket.pickTop3(subGroup.entries,
                                      bucket: { $0.bucket },
                                      size: { QualityBucket.parseSize($0.episode.name) },
                                      formatRank: { QualityBucket.formatRank($0.source.name + " " + $0.episode.name) })
                                : subGroup.entries
                            // 组头去重：单子组且子组名=大组名（如百度/百度）
                            // 只留大组一行；多子组保留子组头区分档位池
                            let showSubHeader = drive.major != "全部"
                                && !DriveGroup.isRedundantSub(major: drive.major, sub: subGroup.sub, subCount: drive.subs.count)
                            VStack(alignment: .leading, spacing: 8) {
                                if showSubHeader || (pickedStrategy && subGroup.entries.count > 3) {
                                HStack(spacing: 8) {
                                    if showSubHeader {
                                        ResourceGroupHeader(
                                            title: subGroup.sub,
                                            strategy: pickedStrategy ? "精选" : "全量",
                                            shown: shownEntries.count,
                                            total: subGroup.entries.count,
                                            font: .subheadline.bold())
                                    }
                                    if pickedStrategy && subGroup.entries.count > 3 {
                                        ShowAllResourcesButton(
                                            total: subGroup.entries.count,
                                            expanded: expanded) {
                                            if expanded {
                                                expandedResourceGroups.remove(groupKey)
                                            } else {
                                                expandedResourceGroups.insert(groupKey)
                                            }
                                        }
                                    }
                                }
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(spacing: 10) {
                                        ForEach(shownEntries) { entry in
                                            let option = ResourceLineOption(
                                                id: entry.id, title: entry.source.name,
                                                path: ResourceLineOption.displayPath(
                                                    entry.episode.id,
                                                    fallback: "\(entry.bucket) · \(entry.episode.name)"),
                                                source: entry.module.name,
                                                desc: "\(entry.bucket) · \(entry.episode.name)",
                                                badgeText: entry.source.name + " " + entry.episode.name)
                                            Button {
                                                selectedResourceId = entry.id
                                                let all = subGroup.entries
                                                lineSheet = ResourceLineSheetData(
                                                    title: entry.module.name,
                                                    options: all.map { e in
                                                        ResourceLineOption(
                                                            id: e.id, title: e.source.name,
                                                            path: ResourceLineOption.displayPath(
                                                                e.episode.id,
                                                                fallback: "\(e.bucket) · \(e.episode.name)"),
                                                            source: e.module.name,
                                                            desc: "\(e.bucket) · \(e.episode.name)",
                                                            badgeText: e.source.name + " " + e.episode.name)
                                                    },
                                                    selectedId: entry.id,
                                                    onSelect: { selectedResourceId = $0.id },
                                                    destination: { opt in
                                                        let hit = all.first { $0.id == opt.id } ?? entry
                                                        return AnyView(PlayerPage(
                                                            module: hit.module, detail: hit.detail,
                                                            source: hit.source, episode: hit.episode,
                                                            sourceItem: hit.item))
                                                    })
                                            } label: {
                                                ResourceLineCard(
                                                    option: option,
                                                    selected: (selectedResourceId ?? shownEntries.first?.id) == entry.id)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                        }
                                    }
                                    .padding(.trailing, 4)
                                }
                                .detailHorizontalBleed()
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $lineSheet) { ResourceLineListSheet(data: $0) }
    }
    private var castSection: some View {
        Group {
            if !cast.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(cast) { member in
                                NavigationLink { PersonView(name: member.name, personId: member.id) } label: {
                                    VStack(spacing: 8) {
                                        ZStack {
                                            Circle().fill(Color.gray.opacity(0.15)).frame(width: 76, height: 76)
                                            if let path = member.profile_path {
                                                PosterImage(urlString: "https://image.tmdb.org/t/p/w185" + path)
                                                    .frame(width: 76, height: 76)
                                                    .clipShape(Circle())
                                            } else {
                                                Image(systemName: "person.fill")
                                                    .font(.title2).foregroundStyle(.gray.opacity(0.5))
                                            }
                                        }
                                        Text(member.name).font(.caption).foregroundStyle(.primary)
                                            .lineLimit(2).frame(width: 84)
                                        if let ch = member.character, !ch.isEmpty {
                                            Text(ch).font(.caption2).foregroundStyle(.secondary)
                                                .lineLimit(1).frame(width: 84)
                                        }
                                    }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var stillsSection: some View {
        Group {
            let urls = stills.isEmpty ? episodes.compactMap { $0.stillURL } : stills
            if !urls.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                                PosterImage(urlString: url)
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private func loadExtras() async {
        let kind = item.isTV ? "tv" : "movie"
        async let credits: TMDBCreditsResponse? = tmdbGet("\(kind)/\(item.tmdbId)/credits")
        async let images: TMDBImagesResponse? = tmdbGet("\(kind)/\(item.tmdbId)/images")
        let c = await credits
        cast = (c?.cast ?? []).sorted { ($0.order ?? 999) < ($1.order ?? 999) }
        let im = await images
        stills = (im?.backdrops ?? []).compactMap { $0.file_path }
            .map { "https://image.tmdb.org/t/p/w780" + $0 }
    }

    private func tmdbGet<T: Decodable>(_ path: String) async -> T? {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func loadSeasons() async {
        let d: TMDBTVDetail? = await tmdbGet("tv/\(item.tmdbId)")
        seasons = (d?.seasons ?? []).filter { $0.season_number > 0 }
        selectedSeason = seasons.first?.season_number ?? 1
        await loadEpisodes()
    }
    private func loadEpisodes() async {
        seasonGen += 1
        let gen = seasonGen
        episodesLoaded = false
        let d: TMDBSeasonDetail? = await tmdbGet("tv/\(item.tmdbId)/season/\(selectedSeason)")
        guard gen == seasonGen else { return }
        episodes = d?.episodes ?? []
        episodesLoaded = true
        // 默认选中续播/上次集，无则第 1 集：未选集时资源只显该集，不展开全部集数刷屏
        if selectedEpisode == nil || !episodes.contains(where: { $0.id == selectedEpisode?.id }) {
            selectedEpisode = resumeEpisodeNumber.flatMap { n in
                episodes.first { $0.episode_number == n }
            } ?? episodes.first
        }
    }

    private func matchEmby() async {
        let gen = matchGen
        guard UserDefaults.standard.object(forKey: "match.emby") as? Bool ?? true else { return }
        var found = 0, total = 0
        for server in embyStore.servers {
            let client = EmbyClient(server: server)
            // TMDB ID 精确匹配优先（Emby 刮削带 ProviderIds.Tmdb）
            var items = ((try? await client.byTmdbId(item.tmdbId)) ?? []).filter { ($0.type == "Series") == item.isTV }
            total += items.count
            if items.isEmpty {
                let searched = (try? await client.search(item.displayTitle)) ?? []
                total += searched.count
                let target = normalize(item.displayTitle)
                items = searched.filter {
                    let n = normalize($0.Name)
                    return n == target || n.hasPrefix(target) || target.hasPrefix(n)
                }
                if !item.year.isEmpty {
                    items = items.filter { $0.ProductionYear == nil || abs(($0.ProductionYear ?? 0) - (Int(item.year) ?? 0)) <= 1 }
                }
            }
            guard gen == matchGen else { return }
            for it in items where !embyMatches.contains(where: { $0.0.id == server.id && $0.1.Id == it.Id }) {
                embyMatches.append((server, it)); found += 1
            }
        }
        if gen == matchGen { embyDiag = "Emby 搜到 \(total) 条，对上 \(found) 条" }
    }

    private var metaLine: String {
        var parts: [String] = []
        if !item.year.isEmpty { parts.append(item.year) }
        if let v = item.vote_average, v > 0 { parts.append(String(format: "★ %.1f", v)) }
        return parts.joined(separator: " · ")
    }

    private func normalize(_ t: String) -> String {
        // 去标点/季后缀差异：Emby 名常带「第X季/Season X/:副标题」与 TMDB 名不一致致匹配不到
        var s = t.lowercased()
        for sep in ["：", ":", "·", "-", "—", "(", "（"] {
            if let r = s.range(of: sep) { s = String(s[..<r.lowerBound]) }
        }
        return s.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private func matchModules() async {
        let enabled = store.modules.filter {
            UserDefaults.standard.object(forKey: "match.module.\($0.id)") as? Bool ?? true
        }
        enabledModuleCount = enabled.count
        guard !enabled.isEmpty else { matching = false; return }
        let gen = matchGen
        matching = true
        let title = item.displayTitle
        let year = item.year
        await withTaskGroup(of: (JSModule, DetailResult, Item)?.self) { group in
            for module in enabled {
                group.addTask {
                    let host = JSModuleHost(module: module)
                    guard let r: ListResult = try? await host.call(
                        "search", params: ["keyword": title, "page": 1, "extra": [:]])
                    else { return nil }
                    let exact = r.items.filter { self.normalize($0.title) == self.normalize(title) }
                    // 前缀命中须紧跟季/集/版等后缀标记，防续集同名前缀误认领
                    let loose = r.items.filter { it in
                        let nt = self.normalize(it.title), nq = self.normalize(title)
                        guard nt.hasPrefix(nq), nt.count > nq.count else { return false }
                        let rest = String(nt.dropFirst(nq.count))
                        return rest.hasPrefix("第") || rest.hasPrefix(":") || rest.hasPrefix("：")
                            || rest.hasPrefix("(") || rest.hasPrefix("（") || rest.hasPrefix(" ")
                    }
                    // 候选逐个试：精确优先，年份对不上试下一条，不整模块放弃
                    for hit in exact + loose {
                        var params: [String: Any] = ["itemId": hit.id, "extra": [:]]
                        params["ref"] = hit.ref?.foundation ?? [:]
                        guard let detail: DetailResult = try? await host.call("detail", params: params),
                              !detail.sources.isEmpty else { continue }
                        if !year.isEmpty, let dy = detail.year, !dy.isEmpty,
                           let a = Int(year.prefix(4)), let b = Int(dy.prefix(4)), abs(a - b) > 1 {
                            continue
                        }
                        return (module, detail, hit)
                    }
                    return nil
                }
            }
            for await result in group {
                guard gen == matchGen else { continue }
                searchedModules += 1
                if let result, !matches.contains(where: { $0.0.id == result.0.id && $0.2.id == result.2.id }) {
                    matches.append(result)
                }
            }
        }
        if gen == matchGen { matching = false }
    }
}

// MARK: - 待看
final class WatchlistStore: ObservableObject {
    static let shared = WatchlistStore()
    @Published var titles: [String] = []
    // TMDB 条目整存，待看页可点进详情；旧版只存标题字符串点不动
    @Published var items: [TMDBItem] = []
    struct ModuleEntry: Codable, Identifiable {
        var moduleId: String
        var item: Item
        var id: String { moduleId + "|" + item.id }
    }
    @Published var moduleEntries: [ModuleEntry] = []
    init() {
        titles = UserDefaults.standard.stringArray(forKey: SettingsKey.watchlist) ?? []
        if let data = UserDefaults.standard.data(forKey: "watchlist.items.v1"),
           let decoded = try? JSONDecoder().decode([TMDBItem].self, from: data) {
            // P0-7 旧数据迁移：按复合键 movie:/tv: 去重保首条（同号电影/剧集
            // 都保留），media_type 缺失的按 title/name 推断补全后回写；
            // 解码失败不回写、不覆盖原数据
            let migrated = decoded.map { $0.canonicalized }.dedupedById()
            items = migrated
            if migrated != decoded { saveItems() }
        }
        if let data = UserDefaults.standard.data(forKey: "watchlist.module.v1"),
           let decoded = try? JSONDecoder().decode([ModuleEntry].self, from: data) {
            moduleEntries = decoded
        }
    }
    // 标题不作身份（P0-7）：contains 只查旧版纯标题待看本身，
    // TMDB 条目一律走 containsItem 复合键，同名不同年互不影响
    func contains(_ t: String) -> Bool { titles.contains(t) }
    func containsItem(_ item: TMDBItem) -> Bool {
        items.contains { $0.id == item.id }
    }
    func toggle(_ t: String) {
        if titles.contains(t) { titles.removeAll { $0 == t } } else { titles.insert(t, at: 0) }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func toggleItem(_ item: TMDBItem) {
        // 只按复合键增删；不再顺手删同名旧标题条目（同名可能是另一部，
        // 删了即丢，旧标题行留待用户在待看页手动删）
        if containsItem(item) {
            items.removeAll { $0.id == item.id }
        } else {
            items.insert(item.canonicalized, at: 0)
        }
        saveItems()
    }
    private func saveItems() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
        }
    }
    func remove(at offsets: IndexSet) {
        titles.remove(atOffsets: offsets)
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func containsModule(moduleId: String, item: Item) -> Bool {
        moduleEntries.contains { $0.moduleId == moduleId && $0.item.id == item.id }
    }
    func toggleModule(moduleId: String, item: Item) {
        if containsModule(moduleId: moduleId, item: item) {
            moduleEntries.removeAll { $0.moduleId == moduleId && $0.item.id == item.id }
        } else {
            moduleEntries.insert(ModuleEntry(moduleId: moduleId, item: item), at: 0)
        }
        // 同 toggleItem：标题不作身份，不顺手删同名旧标题条目
        saveModuleEntries()
    }
    func removeModuleEntries(at offsets: IndexSet) {
        moduleEntries.remove(atOffsets: offsets)
        saveModuleEntries()
    }
    private func saveModuleEntries() {
        if let data = try? JSONEncoder().encode(moduleEntries) {
            UserDefaults.standard.set(data, forKey: "watchlist.module.v1")
        }
    }
    func removeItems(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        saveItems()
    }
    /// 待看页批量删除（P1-14）：tag 前缀分三路 tmdb|/module|/title|
    func removeSelected(tags: Set<String>) {
        guard !tags.isEmpty else { return }
        items.removeAll { tags.contains("tmdb|" + $0.id) }
        moduleEntries.removeAll { tags.contains("module|" + $0.id) }
        titles.removeAll { tags.contains("title|" + $0) }
        saveItems()
        saveModuleEntries()
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    /// 备份导入合并（DataBackup）：三路并集去重，不清现有。
    func merge(titles newTitles: [String], items newItems: [TMDBItem],
               moduleEntries newEntries: [ModuleEntry]) {
        for t in newTitles where !titles.contains(t) { titles.append(t) }
        let knownItems = Set(items.map { $0.id })
        items += newItems.map { $0.canonicalized }.filter { !knownItems.contains($0.id) }
        let knownEntries = Set(moduleEntries.map { $0.id })
        moduleEntries += newEntries.filter { !knownEntries.contains($0.id) }
        saveItems()
        saveModuleEntries()
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
}

struct WatchlistView: View {
    @ObservedObject var watchlist = WatchlistStore.shared
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @State private var selection: Set<String> = []
    @State private var editMode: EditMode = .inactive
    @State private var confirmBatchDelete = false
    private var allTags: Set<String> {
        Set(watchlist.items.map { "tmdb|" + $0.id }
            + watchlist.moduleEntries.map { "module|" + $0.id }
            + watchlist.titles.map { "title|" + $0 })
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if watchlist.titles.isEmpty && watchlist.items.isEmpty && watchlist.moduleEntries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 44))
                            .foregroundStyle(Theme.accent)
                        Text("待看是空的").font(.title3.bold())
                        Text("在首页详情里点「加入待看」").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    List(selection: $selection) {
                        ForEach(watchlist.items) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: item.posterURL)
                                        .frame(width: 44, height: 62)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.displayTitle).font(.headline).lineLimit(2)
                                        Text(item.year).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .tag("tmdb|" + item.id)
                            .listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.removeItems(at: $0) }
                        ForEach(watchlist.moduleEntries) { entry in
                            if entry.moduleId.hasPrefix("emby|"),
                               let server = embyStore.servers.first(where: { "emby|" + $0.id == entry.moduleId }) {
                                // Emby 收藏：moduleId 存 emby|serverId，点回 Emby 详情；
                                // 海报地址现拼不落盘（不存带 token 的 URL）
                                NavigationLink {
                                    EmbyDetailView(server: server,
                                                   item: EmbyItem(Id: entry.item.id, Name: entry.item.title,
                                                                  type: { if case .string(let t)? = entry.item.ref { return t }; return nil }()))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: "\(EmbyClient(server: server).normalizedBase)/Items/\(entry.item.id)/Images/Primary?maxWidth=200")
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(server.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else if entry.moduleId.hasPrefix("cat|"),
                               let parsed = CatSite.fromHistory(moduleId: entry.moduleId, currentBase: "") {
                                // 猫源收藏：moduleId 存 cat 历史格式，点回猫源详情
                                NavigationLink {
                                    CatDetailView(base: parsed.base, site: parsed.site,
                                                  item: CatItem(vod_id: entry.item.id, vod_name: entry.item.title,
                                                                vod_pic: entry.item.poster, vod_remarks: nil,
                                                                vod_year: nil, vod_content: nil,
                                                                vod_play_from: nil, vod_play_url: nil))
                                } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, baseURL: parsed.base)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(parsed.site.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else if let module = store.modules.first(where: { $0.id == entry.moduleId }) {
                                NavigationLink { DetailView(module: module, item: entry.item) } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, module: module)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(module.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .tag("module|" + entry.id)
                                .listRowBackground(Color.clear)
                            } else {
                                Text(entry.item.title)
                                    .tag("module|" + entry.id)
                                    .listRowBackground(Color.clear)
                            }
                        }
                        .onDelete { watchlist.removeModuleEntries(at: $0) }
                        ForEach(watchlist.titles, id: \.self) { t in
                            Text(t).tag("title|" + t).listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.remove(at: $0) }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("待看")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !allTags.isEmpty { EditButton() }
                }
                if editMode == .active {
                    ToolbarItem(placement: .bottomBar) {
                        HStack {
                            Button(selection == allTags && !allTags.isEmpty ? "取消全选" : "全选") {
                                selection = selection == allTags ? [] : allTags
                            }
                            Spacer()
                            Button(role: .destructive) { confirmBatchDelete = true } label: {
                                Text("删除所选（\(selection.count)）")
                            }
                            .disabled(selection.isEmpty)
                        }
                    }
                }
            }
            .confirmationDialog("删除所选 \(selection.count) 条待看？",
                                isPresented: $confirmBatchDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    watchlist.removeSelected(tags: selection); selection = []
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

// MARK: - 设置
struct EnvValueRow: View {
    let envKey: String
    @State private var value = ""
    var body: some View {
        HStack {
            Text(envKey).font(.subheadline)
            SecureField("值（遮罩）", text: $value)
                .multilineTextAlignment(.trailing)
                .onAppear { value = CredentialStore.get("env.custom.\(envKey)") ?? "" }
                .onChange(of: value) { CredentialStore.set("env.custom.\(envKey)", $0) }
        }
    }
}

struct MatchToggleRow: View {
    let title: String
    let key: String
    @State private var on = true
    var body: some View {
        Toggle(title, isOn: $on)
            .onAppear { on = UserDefaults.standard.object(forKey: key) as? Bool ?? true }
            .onChange(of: on) { UserDefaults.standard.set($0, forKey: key) }
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: ModuleStore
    private var matchModulesList: [JSModule] { store.modules }
    private var customEnvKeys: [String] {
        Array(Set(store.modules.flatMap { $0.envPaths ?? [] }
            .filter { $0.hasPrefix("custom.") }
            .map { String($0.dropFirst(7)) })).sorted()
    }
    private func creditRow(_ name: String, _ desc: String, _ link: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(name)
                Spacer()
                if let link { Text(link).font(.footnote).foregroundStyle(.secondary) }
            }
            Text(desc).font(.footnote).foregroundStyle(.secondary)
        }
    }
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @AppStorage(SettingsKey.defaultRate) private var defaultRate = 1.0
    @AppStorage(SettingsKey.aspectFill) private var aspectFill = false
    @AppStorage(SettingsKey.rememberProgress) private var rememberProgress = true
    @AppStorage(SettingsKey.autoRotate) private var autoRotate = true
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 60.0
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage(SettingsKey.defaultKernel) private var defaultKernel = "auto"
    @AppStorage(SettingsKey.remuxMaxBitrate) private var remuxMaxBitrate = 0.0
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDR = true
    @AppStorage(SettingsKey.nextEpisodePreload) private var nextEpisodePreload = true
    @AppStorage(SettingsKey.autoSkip) private var autoSkip = true
    @State private var cacheSizes: [String: Int64] = [:]
    private func fmtBytes(_ n: Int64?) -> String {
        guard let n else { return "统计中…" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
    private func refreshCacheSizes() {
        Task.detached(priority: .utility) {
            let sizes: [String: Int64] = [
                "poster": PosterImage.diskUsageBytes(),
                "hamo": HamoFile.usageBytes(),
                "url": Int64(URLCache.shared.currentDiskUsage + URLCache.shared.currentMemoryUsage),
                "preload": PreloadCache.usageBytes(),
            ]
            await MainActor.run { cacheSizes = sizes }
        }
    }
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage(SettingsKey.danmakuBase) private var danmakuBase = ""
    @AppStorage("danmakuSize") private var danmakuSize = 14.0
    @AppStorage("danmakuOpacity") private var danmakuOpacity = 0.85 // 与 DanmakuController.defaultOpacity 一致（旧默认 1.0 太实）
    @State private var danmakuProbeResult: String?
    @State private var danmakuProbing = false
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("controlHide") private var controlHide = 5

    @State private var settingsQuery = ""
    private func matchSection(_ keywords: String) -> Bool {
        settingsQuery.isEmpty || keywords.localizedCaseInsensitiveContains(settingsQuery)
    }
    var body: some View {
        NavigationStack {
            Form {
                if matchSection("播放 倍速 内核 缓冲 旋转 进度 画质 HDR") {
                Section("播放") {
                    Picker("默认播放倍速", selection: $defaultRate) {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                            Text(r == 1.0 ? "1×" : String(format: "%g×", r)).tag(r)
                        }
                    }
                    Picker("默认画面模式", selection: $aspectFill) {
                        Text("适应").tag(false)
                        Text("填充").tag(true)
                    }
                    Picker("默认内核", selection: $defaultKernel) {
                        Text("自动（推荐）").tag("auto")
                        Text("Aether").tag("aether")
                        Text("FSPlayer").tag("fsplayer")
                        Text("重封装 RemuxKit").tag("remux")
                        Text("AVPlayer").tag("avplayer")
                    }
                    Text("默认内核作用于猫源与 Hamo 模块起始播放；Emby 首集 FSPlayer 起始，同剧已验证能播或手动选的内核在后续集优先，播放失败自动降档不变。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("记忆播放进度", isOn: $rememberProgress)
                    Toggle("播放时自动旋转屏幕", isOn: $autoRotate)
                    HStack {
                        Text("播放缓冲")
                        Spacer()
                        Text("\(Int(bufferSeconds)) 秒").foregroundStyle(.secondary)
                    }
                    Slider(value: $bufferSeconds, in: 5...120, step: 5)
                    Text("缓冲秒数作用于 Aether（按分片时长换算段数；远程 HLS 系统路设转发缓冲）与 AVPlayer；FSPlayer 试接字节上限（未证实生效）；重封装不读此设置。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("HDR 处理", selection: $hdrToSDR) {
                        Text("转 SDR").tag(true)
                        Text("原样").tag(false)
                    }
                    Text("HDR10 默认转 SDR、杜比视界保留原样。FSPlayer 已接正规色调映射（关 HDR 直出）；Aether/AVPlayer 为系统映射。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("下一集预加载", isOn: $nextEpisodePreload)
                    Text("剩余 3 分钟或到片尾标记附近时后台预备下一集（模块/Emby/猫源），切集更快起播；低电量/严重发热不预载。非 HLS 直链探不到时长时不预载。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("自动跳过片头片尾", isOn: $autoSkip)
                    Text("按剧标记后进度条显示小针。开：自动跳过；关：进入片头/片尾区间弹「跳过」按钮，点叉本集不再提示。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("重封装码率上限", selection: $remuxMaxBitrate) {
                        Text("不限（最高画质）").tag(0.0)
                        Text("省流 ≤4 Mbps").tag(4.0)
                        Text("均衡 ≤10 Mbps").tag(10.0)
                        Text("高清 ≤25 Mbps").tag(25.0)
                    }
                    Text("只作用于重封装选档：取不超上限的最高档，全超则取最低档。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("播放控制 快进 快退 手势 锁定 音量 亮度") {
                Section("播放控制") {
                    Toggle("显示快捷按钮", isOn: $showShortcuts)
                    Stepper("快进/快退 \(seekSeconds) 秒", value: $seekSeconds, in: 5...60, step: 5)
                    Stepper("控制栏自动隐藏 \(controlHide) 秒", value: $controlHide, in: 2...15)
                    Toggle("自动画中画", isOn: $autoPiP)
                    Text("自动画中画作用于 Aether / FSPlayer / AVPlayer / 重封装四内核；改动下次进播放页生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("弹幕 字号 透明度 密度 基址") {
                Section("弹幕") {
                    Toggle("弹幕开关", isOn: $danmakuOn)
                    TextField("danmu_api 基址（留空走猫源）", text: $danmakuBase)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        danmakuProbing = true; danmakuProbeResult = nil
                        Task {
                            let bases = DanmakuSearch.userBases()
                            if bases.isEmpty {
                                danmakuProbeResult = "未填基址：将走猫源弹幕设置（/website/danmu/setting）"
                            } else {
                                var lines: [String] = []
                                for b in bases { lines.append(await DanmakuSearch.probe(base: b)) }
                                danmakuProbeResult = lines.joined(separator: "\n")
                            }
                            danmakuProbing = false
                        }
                    } label: {
                        HStack {
                            if danmakuProbing { ProgressView() }
                            Text(danmakuProbing ? "测试中…" : "测试弹幕基址连通")
                        }
                    }
                    .disabled(danmakuProbing)
                    if let danmakuProbeResult {
                        Text(danmakuProbeResult).font(.footnote).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("字号")
                        Spacer()
                        Text("\(Int(danmakuSize))").foregroundStyle(.secondary)
                    }
                    Slider(value: $danmakuSize, in: 10...24, step: 1)
                    HStack {
                        Text("不透明度")
                        Spacer()
                        Text("\(Int(danmakuOpacity * 100))%").foregroundStyle(.secondary)
                    }
                    Slider(value: $danmakuOpacity, in: 0.3...1.0, step: 0.05)
                    Text("填了基址只用手填的（不装猫源也能自动匹配，可填多个逗号分隔）；留空走猫源弹幕设置。更多显示设置（密度/速度/区域/描边）在播放页弹幕面板。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
                if matchSection("缓存 清理 图片 预加载") {
                Section("缓存") {
                    // 分项显示/清理（P1-7）：数字可核，不再一键名不副实
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("图片缓存（内存+磁盘）")
                            Text("磁盘 \(fmtBytes(cacheSizes["poster"]))，上限 200MB / 30 天过期")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清内存") {
                            PosterImage.clearMemoryCaches(); refreshCacheSizes()
                        }
                        Button("清理", role: .destructive) {
                            PosterImage.clearCaches(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("模块文件缓存（$file）")
                            Text("\(fmtBytes(cacheSizes["hamo"]))，上限 2GB")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            HamoFile.clearAll(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("网络缓存（URLCache）")
                            Text(fmtBytes(cacheSizes["url"]))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            URLCache.shared.removeAllCachedResponses(); refreshCacheSizes()
                        }
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("预加载缓存")
                            Text(fmtBytes(cacheSizes["preload"]))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("清理", role: .destructive) {
                            PreloadCache.clearAll(); refreshCacheSizes()
                        }
                    }
                    Button(role: .destructive) {
                        PosterImage.clearCaches()
                        HamoFile.clearAll()
                        PreloadCache.clearAll()
                        URLCache.shared.removeAllCachedResponses()
                        refreshCacheSizes()
                        NotificationCenter.default.post(name: Notification.Name("MerlinToast"),
                                                        object: "缓存已清理")
                    } label: {
                        Label("全部清理", systemImage: "trash")
                    }
                }
                }
                if matchSection("首页编排 分区 排序") {
                Section("首页编排") {
                    NavigationLink("分区排序与显隐") { HomeLayoutView() }
                }
                }
                if matchSection("环境变量 env") {
                Section("环境变量") {
                    ForEach(customEnvKeys, id: \.self) { k in
                        EnvValueRow(envKey: k)
                    }
                    if customEnvKeys.isEmpty {
                        Text("没有模块声明 custom.* 环境变量").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                }
                if matchSection("自动匹配 弹幕匹配") {
                Section("自动匹配") {
                    MatchToggleRow(title: "Emby", key: "match.emby")
                    ForEach(matchModulesList) { m in
                        MatchToggleRow(title: m.name, key: "match.module.\(m.id)")
                    }
                }
                }
                if matchSection("TMDB key 刮削") {
                Section("TMDB") {
                    SecureField("TMDB API Key", text: $tmdbKey)
                        .onChange(of: tmdbKey) { CredentialStore.set(SettingsKey.tmdbKey, $0) }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                }
                if matchSection("网盘 百度 夸克 115 登录") {
                Section("网盘") {
                    NavigationLink("网盘账号（UC/迅雷/夸克/百度/阿里/115/123/天翼）") { NetdiskView() }
                }
                }
                BackupSettingsSection(modules: store.modules)
                if matchSection("关于 版本") {
                Section("关于") {
                    HStack { Text("版本"); Spacer(); Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").foregroundStyle(.secondary) }
                    HStack { Text("内核"); Spacer(); Text("自动路由（Aether/FSPlayer/重封装/AVPlayer，按流形态与失败降档）").foregroundStyle(.secondary) }
                }
                }
                if matchSection("鸣谢 开源") {
                Section("鸣谢") {
                    creditRow("AetherEngine", "播放内核", "github.com/superuser404notfound/AetherEngine")
                    creditRow("RemuxKit", "自编译重封装（拆流换 fMP4 硬解）", nil)
                    creditRow("Hamo", "JS 模块协议参考（apiVersion 3）", nil)
                    creditRow("TMDB", "影视元数据", "themoviedb.org")
                    creditRow("Emby", "媒体服务器接口", "emby.media")
                    Text("本应用为个人自用工具，模块与媒体内容由用户自行添加。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
            .searchable(text: $settingsQuery, prompt: "搜索设置")
            .onAppear { refreshCacheSizes() }
        }
    }
}

// MARK: - Emby 视图
struct EmbyCard: View {
    let server: EmbyServer
    var body: some View {
        SourceRowCard(title: server.name, subtitle: "Emby · \(server.username)") {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .fill(Theme.embyGradient)
                Image(systemName: "server.rack").font(.title2).foregroundStyle(.white)
            }
        }
    }
}

struct AddEmbyView: View {
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @State private var urlText = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("http://地址:8096", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("密码", text: $password)
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Button {
                    Task { await add() }
                } label: {
                    HStack {
                        if busy { ProgressView() }
                        Text(busy ? "登录中…" : "登录并添加")
                    }
                }
                .disabled(busy || urlText.isEmpty || username.isEmpty)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("添加 Emby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func add() async {
        busy = true; error = nil
        do {
            let server = try await EmbyClient.login(baseURL: urlText, username: username, password: password)
            embyStore.add(server)
            dismiss()
        } catch { self.error = error.localizedDescription }
        busy = false
    }
}

struct EmbyHomeView: View {
    let server: EmbyServer
    @State private var sections: [(EmbyItem, [EmbyItem])] = []
    @State private var loading = false
    @State private var error: String?
    @State private var loadGen = 0
    @State private var showArrange = false
    // 三区编排（片12走查缺口）：分区顺序/显隐按服务器持久化，
    // 旧版继续观看/最新/收藏+各库固定序不可调
    @AppStorage("emby.sectionOrder") private var orderRaw = ""
    @AppStorage("emby.sectionHidden") private var hiddenRaw = ""
    private var client: EmbyClient { EmbyClient(server: server) }
    private var orderKey: String { server.id + ":" }
    private var arrangedIds: [String] {
        orderRaw.split(separator: ";").first { $0.hasPrefix(orderKey) }
            .map { String($0.dropFirst(orderKey.count)).split(separator: ",").map(String.init) } ?? []
    }
    private var hiddenIds: Set<String> {
        Set(hiddenRaw.split(separator: ";").first { $0.hasPrefix(orderKey) }
            .map { String($0.dropFirst(orderKey.count)).split(separator: ",").map(String.init) } ?? [])
    }
    private func saveArrange(order: [String], hidden: Set<String>) {
        func merge(_ raw: String, _ ids: [String]) -> String {
            var parts = raw.split(separator: ";").map(String.init)
                .filter { !$0.hasPrefix(orderKey) }
            parts.append(orderKey + ids.joined(separator: ","))
            return parts.joined(separator: ";")
        }
        orderRaw = merge(orderRaw, order)
        hiddenRaw = merge(hiddenRaw, Array(hidden))
    }
    private var displayedSections: [(EmbyItem, [EmbyItem])] {
        let order = arrangedIds
        let sorted = sections.sorted { a, b in
            let ia = order.firstIndex(of: a.0.Id) ?? Int.max
            let ib = order.firstIndex(of: b.0.Id) ?? Int.max
            return ia < ib
        }
        return sorted.filter { !hiddenIds.contains($0.0.Id) }
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sections.isEmpty {
                ProgressView().controlSize(.large)
            } else if let error, sections.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(displayedSections, id: \.0.Id) { section in
                            VStack(alignment: .leading, spacing: 10) {
                                NavigationLink {
                                    EmbyGridView(server: server, section: section.0, initial: section.1)
                                } label: {
                                    HStack {
                                        Text(section.0.Name).font(.title3.bold())
                                        Image(systemName: "chevron.right").font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16)
                                }
                                .buttonStyle(.plain)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(section.1) { item in
                                            // 不用 NavigationLink(value:)：同一条目在继续观看/最新/收藏/媒体库
                                            // 多分区重复出现时 value identity 撞车，push 后立刻弹回上一页
                                            NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Color.clear.aspectRatio(0.72, contentMode: .fit)
                                                        .frame(width: 104)
                                                        .overlay { PosterImage(urlString: client.imageURL(item: item)) }
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                    Text(item.Name).font(.footnote.weight(.medium))
                                                        .lineLimit(2).frame(width: 118, alignment: .leading)
                                                    if let y = item.ProductionYear {
                                                        Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(server.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showArrange = true } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }.accessibilityLabel("编排分区")
            }
        }
        .sheet(isPresented: $showArrange) { arrangeSheet }
        .task { if sections.isEmpty { await load() } }
    }

    private var arrangeSheet: some View {
        NavigationStack {
            List {
                ForEach(displayedSections.map { $0.0.Id }
                        + sections.map { $0.0.Id }.filter { hiddenIds.contains($0) },
                        id: \.self) { sid in
                    if let sec = sections.first(where: { $0.0.Id == sid }) {
                        HStack {
                            Text(sec.0.Name)
                            Spacer()
                            Button {
                                moveSection(sid, -1)
                            } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless)
                            Button {
                                moveSection(sid, 1)
                            } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless)
                            Button(hiddenIds.contains(sid) ? "显示" : "隐藏") {
                                var h = hiddenIds
                                if h.contains(sid) { h.remove(sid) } else { h.insert(sid) }
                                saveArrange(order: currentOrderIds, hidden: h)
                            }.font(.caption.bold())
                        }
                    }
                }
            }
            .navigationTitle("编排分区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showArrange = false }
                }
            }
        }
    }
    private var currentOrderIds: [String] {
        let known = arrangedIds.filter { id in sections.contains { $0.0.Id == id } }
        return known + sections.map { $0.0.Id }.filter { !known.contains($0) }
    }
    private func moveSection(_ sid: String, _ delta: Int) {
        var ids = currentOrderIds
        guard let i = ids.firstIndex(of: sid) else { return }
        let j = i + delta
        guard ids.indices.contains(j) else { return }
        ids.swapAt(i, j)
        saveArrange(order: ids, hidden: hiddenIds)
    }
    private func load() async {
        loadGen += 1; let gen = loadGen
        loading = true; error = nil
        do {
            var result: [(EmbyItem, [EmbyItem])] = []
            if let resume = try? await client.resume(), !resume.isEmpty {
                result.append((EmbyItem(Id: "__resume", Name: "继续观看", type: "Section"), resume))
            }
            guard gen == loadGen else { return }
            if let latest = try? await client.latest(), !latest.isEmpty {
                result.append((EmbyItem(Id: "__latest", Name: "最新添加", type: "Section"), latest))
            }
            guard gen == loadGen else { return }
            if let favs = try? await client.favorites(), !favs.isEmpty {
                result.append((EmbyItem(Id: "__fav", Name: "收藏", type: "Section"), favs))
            }
            guard gen == loadGen else { return }
            let views = try await client.views()
            guard gen == loadGen else { return }
            for view in views {
                let items = (try? await client.items(parentId: view.Id, limit: 30)) ?? []
                guard gen == loadGen else { return }
                if !items.isEmpty { result.append((view, items)) }
            }
            guard gen == loadGen else { return }
            sections = result.map { section in
                var seen = Set<String>()
                return (section.0, section.1.filter { seen.insert($0.Id).inserted })
            }
            if result.isEmpty { error = "没有找到媒体" }
        } catch {
            guard gen == loadGen else { return }
            self.error = error.localizedDescription
        }
        if gen == loadGen { loading = false }
    }
}

struct EmbyGridView: View {
    let server: EmbyServer
    let section: EmbyItem
    let initial: [EmbyItem]
    @State private var items: [EmbyItem] = []
    @State private var loading = false
    @State private var hasMore = true
    @State private var filterText = ""
    @State private var typeFilter = "全部"
    private var client: EmbyClient { EmbyClient(server: server) }
    // 库内筛选（片12走查缺口）：已加载条目按名/年份/类型即时过滤，
    // 类型 chips 只列本库实际有的类型，不摆空选项
    private var typeOptions: [String] {
        ["全部"] + Array(Set(items.compactMap { $0.type })).sorted()
    }
    private var filtered: [EmbyItem] {
        items.filter { item in
            (typeFilter == "全部" || item.type == typeFilter)
            && (filterText.isEmpty
                || item.Name.localizedCaseInsensitiveContains(filterText)
                || (item.ProductionYear.map { String($0).contains(filterText) } ?? false))
        }
    }
    var body: some View {
        ScrollView {
            if typeOptions.count > 2 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(typeOptions, id: \.self) { t in
                            Button(t) { typeFilter = t }
                                .font(.caption.bold())
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(typeFilter == t ? Theme.accent : Theme.card,
                                            in: Capsule())
                                .foregroundStyle(typeFilter == t ? .white : .primary)
                        }
                    }.padding(.horizontal, 16)
                }.padding(.top, 10)
            }
            if filtered.isEmpty && !items.isEmpty {
                Text("本库已加载 \(items.count) 条中无匹配，加载更多后范围扩大")
                    .font(.footnote).foregroundStyle(.secondary).padding(24)
            }
            // 卡密度：104→88 一行多一列（片12：卡密度低）
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 10)], spacing: 14) {
                ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, item in
                    NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: client.imageURL(item: item))
                                .aspectRatio(0.72, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            Text(item.Name).font(.footnote.weight(.medium)).lineLimit(2)
                            if let y = item.ProductionYear {
                                Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .onAppear { if filterText.isEmpty && typeFilter == "全部"
                                    && idx >= items.count - 9 { Task { await loadMore() } } }
                }
            }
            .padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
            else if hasMore {
                Button("加载更多") { Task { await loadMore() } }.padding(.bottom, 20)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(section.Name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filterText, prompt: "库内筛选：片名 / 年份")
        .task { if items.isEmpty { items = initial } }
    }
    private func loadMore() async {
        // 旧版 __ 开头分区（继续观看/最新添加/收藏）直接 return，只剩首页拉的那一页
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let more: [EmbyItem]
            switch section.Id {
            case "__resume":
                more = try await client.resume(startIndex: items.count, limit: 60)
            case "__fav":
                more = try await client.favorites(startIndex: items.count, limit: 60)
            case "__latest":
                more = try await client.latest(limit: items.count + 60)
            default:
                // 首页只拉 30 条，下一页必须从已有条数续拉，写死 page*60 会漏掉 31-60 条
                more = try await client.items(parentId: section.Id, startIndex: items.count, limit: 60)
            }
            let fresh = more.filter { m in !items.contains { $0.Id == m.Id } }
            items += fresh
            if fresh.isEmpty { hasMore = false }
        } catch {
            // 失败保留 hasMore，页脚按钮可重试，不误判到底
        }
    }
}

struct EmbyDetailView: View {
    let server: EmbyServer
    let item: EmbyItem
    var focusSeason: Int? = nil
    var focusEpisode: Int? = nil
    @State private var episodes: [EmbyItem] = []
    @State private var loading = true
    @State private var selectedSeason: Int? = nil
    @State private var selectedEpisodeId: String? = nil
    // 同集多版本（MediaSources）全量展示不截断（范围更正：归池留三
    // 只模块 Hamo / TMDB 匹配资源）；仅按画质/大小排序，播放默认第一
    @State private var variants: [EmbyMediaSource] = []
    @State private var variantsForId: String? = nil
    @State private var fetchedSeasonNumbers: [Int] = []
    @State private var favoriteOverride: Bool? = nil
    @State private var lineSheet: ResourceLineSheetData?
    @State private var selectedVariantId: String?
    @State private var variantsError: String? = nil
    @State private var qualityTab = "全部"
    @ObservedObject private var watchlist = WatchlistStore.shared
    private var client: EmbyClient { EmbyClient(server: server) }
    // 真实分辨率分档：有宽高字段按宽高判（裁切片高不足但宽达标仍算该档），
    // 文件名写 4K 实为 1080 的不再靠标签抢档；无宽高才回退标签分桶
    // 单一真源在 EmbyMediaSource.qualityRank：排序/Tab/筛选/卡面/切集共用
    private func variantRank(_ v: EmbyMediaSource) -> Int { v.qualityRank }
    /// 主播放钮认用户选中的版本，未选才默认排序第一（旧版选中只影响卡面）
    private var chosenVariant: EmbyMediaSource? {
        sortedVariants.first { $0.id == selectedVariantId } ?? sortedVariants.first
    }
    private var sortedVariants: [EmbyMediaSource] {
        variants.enumerated().sorted {
            let ra = variantRank($0.element), rb = variantRank($1.element)
            if ra != rb { return ra < rb }
            let fa = QualityBucket.formatRank($0.element.bucketText)
            let fb = QualityBucket.formatRank($1.element.bucketText)
            if fa != fb { return fa < fb }
            // 同档比码率/大小：两者都有码率比码率、都有大小比大小，
            // 不拿码率数值与文件字节数混比（sortSize 混比会让有大小的一方恒胜）
            let ba = $0.element.bitrate ?? 0, bb = $1.element.bitrate ?? 0
            if ba > 0, bb > 0, ba != bb { return ba > bb }
            let sa = $0.element.size ?? 0, sb = $1.element.size ?? 0
            if sa > 0, sb > 0, sa != sb { return sa > sb }
            return $0.offset < $1.offset
        }.map(\.element)
    }
    private var isSeries: Bool { item.type == "Series" || item.type == "Episode" }
    private var seasonNumbers: [Int] {
        let fromEpisodes = Array(Set(episodes.compactMap { $0.ParentIndexNumber })).sorted()
        if !fromEpisodes.isEmpty { return fromEpisodes }
        if !fetchedSeasonNumbers.isEmpty { return fetchedSeasonNumbers }
        // 单季/集无季号时也显选季行（第 1 季），不整段消失
        return isSeries ? [focusSeason ?? 1] : []
    }
    private var seasonEpisodes: [EmbyItem] {
        guard let selectedSeason else { return episodes }
        let filtered = episodes.filter { $0.ParentIndexNumber == selectedSeason }
        // 集全无季号（单季形态）过滤必空，退全量不误显暂无集数
        if filtered.isEmpty, episodes.allSatisfy({ $0.ParentIndexNumber == nil }) {
            return episodes
        }
        return filtered
    }
    // 收藏：本地待看 + Emby 服务端收藏双写，初始态认服务端 UserData
    private var favoriteModuleId: String { "emby|\(server.id)" }
    private var favoriteItemId: String { item.SeriesId ?? item.Id }
    private var favoriteItem: Item {
        var it = Item(id: favoriteItemId, title: item.SeriesName ?? item.Name)
        it.ref = .string(isSeries ? "Series" : (item.type ?? "Movie"))
        return it
    }
    private var isFavorite: Bool {
        favoriteOverride ?? item.UserData?.IsFavorite
            ?? watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem)
    }
    private func toggleFavorite() {
        let target = !isFavorite
        favoriteOverride = target
        if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) != target {
            watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
        }
        Task {
            do {
                try await client.setFavorite(itemId: favoriteItemId, favorite: target)
            } catch {
                // 服务端失败回滚双边，不留假收藏态
                await MainActor.run {
                    favoriteOverride = !target
                    if watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem) == target {
                        watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
                    }
                }
            }
        }
    }
    private var selectedEpisode: EmbyItem? {
        episodes.first { $0.Id == selectedEpisodeId } ?? seasonEpisodes.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 段1 头图+标题+元信息；演员/剧照无数据整段隐藏不占位
                DetailHeroHeader(title: item.Name, meta: embyMetaLine) {
                    PosterImage(urlString: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item))
                }
                VStack(alignment: .leading, spacing: 20) {
                    // 段2 播放行 + 收藏钮（四详情同壳）
                    HStack(spacing: 12) {
                        Group {
                            if isSeries {
                                if let ep = selectedEpisode {
                                    playLink(ep: ep, label: "播放\(episodeLabel(ep))")
                                } else {
                                    Label(loading ? "加载集数中…" : "暂无集数", systemImage: "play.fill")
                                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16)
                                        .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                                        .foregroundStyle(.white)
                                }
                            } else {
                                playLink(ep: item, label: "播放")
                            }
                        }
                        Button { toggleFavorite() } label: {
                            Image(systemName: isFavorite ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 54, height: 54)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("收藏")
                    }
                    // 段3 简介
                    if let overview = item.Overview, !overview.isEmpty {
                        ExpandableText(text: overview)
                    }
                    // 段4 评分行（四详情同壳）
                    DetailRatingRow(primaryLabel: "Emby 评分", primaryValue: item.CommunityRating)
                    if isSeries {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if let ep = selectedEpisode {
                                Text("已选\(episodeLabel(ep))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        // 段5 选季：单季也显
                        if !seasonNumbers.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 8) {
                                    ForEach(seasonNumbers, id: \.self) { n in
                                        Button("第\(n)季") {
                                            guard (selectedSeason ?? seasonNumbers.first) != n else { return }
                                            selectedSeason = n
                                            selectedEpisodeId = episodes.first { $0.ParentIndexNumber == n }?.Id
                                        }
                                        .font(.subheadline.weight((selectedSeason ?? seasonNumbers.first) == n ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background((selectedSeason ?? seasonNumbers.first) == n ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.card), in: Capsule())
                                        .foregroundStyle((selectedSeason ?? seasonNumbers.first) == n ? .white : .primary)
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                        }
                        // 段6 集数横滚，选中滚入视野
                        if loading && episodes.isEmpty {
                            EpisodeGridSkeleton()
                        } else if seasonEpisodes.isEmpty {
                            Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(seasonEpisodes) { ep in
                                            Button { selectedEpisodeId = ep.Id } label: {
                                                VStack(alignment: .leading, spacing: 8) {
                                                    PosterImage(urlString: client.imageURL(item: ep),
                                                                fallbackURLStrings: [client.imageURL(item: item, type: "Backdrop"),
                                                                                     client.imageURL(item: item)].compactMap { $0 },
                                                                fallbackEpisode: ep.IndexNumber)
                                                        .frame(width: 168, height: 94)
                                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                                        .overlay(alignment: .bottomLeading) {
                                                            Text(episodeLabel(ep))
                                                                .font(.caption2.bold()).foregroundStyle(.white)
                                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                                .background(.black.opacity(0.55), in: Capsule())
                                                                .padding(6)
                                                        }
                                                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                                            .stroke(selectedEpisode?.Id == ep.Id ? Theme.accent : .clear, lineWidth: 3))
                                                    Text(ep.Name).font(.subheadline.weight(.medium)).lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                        .foregroundStyle(selectedEpisode?.Id == ep.Id ? Theme.accent : .primary)
                                                    if let overview = ep.Overview, !overview.isEmpty {
                                                        Text(overview).font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(2).multilineTextAlignment(.leading)
                                                    }
                                                }
                                                .frame(width: 168, alignment: .leading)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                            .id(ep.Id)
                                        }
                                    }
                                    .padding(.trailing, 4)
                                }
                                .detailHorizontalBleed()
                                .onAppear {
                                    if let id = selectedEpisode?.Id {
                                        proxy.scrollTo(id, anchor: .center)
                                    }
                                }
                                .onChange(of: selectedEpisodeId) { _, newId in
                                    guard let newId else { return }
                                    withAnimation { proxy.scrollTo(newId, anchor: .center) }
                                }
                            }
                        }
                    }
                    // 段7 资源：Emby 同集多版本全量横滚不截断，画质排序
                    // 画质从高到低横滚；版本未拉到/拉取失败退单卡默认版本
                    if let ep = isSeries ? selectedEpisode : item {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("资源").font(.title3.bold())
                            ResourceGroupHeader(
                                title: server.name, strategy: "全量",
                                shown: variantsForId == ep.Id && !sortedVariants.isEmpty ? sortedVariants.count : 1,
                                total: variantsForId == ep.Id && !sortedVariants.isEmpty ? sortedVariants.count : 1,
                                font: .subheadline.bold())
                            if variantsForId == ep.Id, !sortedVariants.isEmpty {
                                QualityTabBar(selected: $qualityTab,
                                              counts: Dictionary(grouping: sortedVariants,
                                                                 by: { $0.qualityBucket })
                                                  .mapValues(\.count))
                            }
                            if let variantsError {
                                HStack(spacing: 10) {
                                    Text("版本列表拉取失败：\(variantsError)")
                                        .font(.caption).foregroundStyle(.orange)
                                        .lineLimit(2)
                                    Button("重试") {
                                        Task { await loadVariants(epId: ep.Id, force: true) }
                                    }
                                    .font(.caption.bold())
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 10) {
                                    if variantsForId == ep.Id && !sortedVariants.isEmpty {
                                        ForEach(sortedVariants.filter { qualityTab == "全部" || $0.qualityBucket == qualityTab }) { variant in
                                            playCardLink(ep: ep, variant: variant)
                                        }
                                    } else {
                                        playCardLink(ep: ep)
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                        }
                        .task(id: ep.Id) { await loadVariants(epId: ep.Id) }
                        .sheet(item: $lineSheet) { ResourceLineListSheet(data: $0) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
        }
        .background(DetailBackdrop(urlString: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item)))
        .ignoresSafeArea(edges: .top)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar) // 沉浸头图导航毛玻璃（退修）
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .task { await loadEpisodes() }
    }

    private var embyMetaLine: String {
        var parts: [String] = []
        if let y = item.ProductionYear { parts.append(String(y)) }
        if isSeries, !episodes.isEmpty { parts.append("共\(episodes.count)集") }
        if let r = item.CommunityRating, r > 0 { parts.append(String(format: "★ %.1f", r)) }
        parts.append(server.name)
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func playLink(ep: EmbyItem, label: String) -> some View {
        // 播放行默认排序第一（画质最高码率最优版本），版本未拉到走默认取流
        NavigationLink {
            playerPage(ep: ep, mediaSourceId: variantsForId == ep.Id ? chosenVariant?.id : nil)
        } label: {
            Label(label, systemImage: "play.fill")
                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(Color.white, in: Capsule())
                .foregroundStyle(.black)
        }
        .buttonStyle(PressableButtonStyle())
    }

    @ViewBuilder
    private func playCardLink(ep: EmbyItem, variant: EmbyMediaSource? = nil) -> some View {
        let option = ResourceLineOption(
            id: variant?.id ?? "default",
            title: variant?.label ?? ep.Name,
            path: variant.map { "\($0.qualityBucket) · \(ep.Name)" }
                ?? episodeLabel(ep),
            source: server.name,
            desc: variant.map {
                $0.detailText
            } ?? episodeLabel(ep),
            badgeText: variant?.bucketText ?? ep.Name)
        Button {
            selectedVariantId = option.id
            let all = sortedVariants
            lineSheet = ResourceLineSheetData(
                title: server.name,
                options: all.isEmpty ? [option] : all.map { v in
                    ResourceLineOption(
                        id: v.id, title: v.label,
                        path: "\(v.qualityBucket) · \(ep.Name)",
                        source: server.name,
                        desc: v.detailText,
                        badgeText: v.bucketText)
                },
                selectedId: option.id,
                onSelect: { selectedVariantId = $0.id },
                destination: { opt in
                    AnyView(playerPage(ep: ep,
                                       mediaSourceId: opt.id == "default" ? nil : opt.id))
                })
        } label: {
            ResourceLineCard(option: option,
                             selected: (selectedVariantId ?? sortedVariants.first?.id
                                        ?? "default") == option.id)
        }
        .buttonStyle(PressableButtonStyle())
    }

    private func loadVariants(epId: String, force: Bool = false) async {
        if !force, variantsForId == epId, !variants.isEmpty { return }
        do {
            let list = try await client.mediaSources(itemId: epId)
            // 切集竞态：回来时选中集已变不串版本
            guard (isSeries ? selectedEpisode : item)?.Id == epId else { return }
            variants = list
            variantsForId = epId
            variantsError = nil
            // 切集清旧集选中版本，不拿上一集 mediaSourceId 播这一集
            if let selectedVariantId, !list.contains(where: { $0.id == selectedVariantId }) {
                self.selectedVariantId = nil
            }
        } catch {
            // 失败可见+可重试（旧版 try? 吞错退单卡无诊断）；不置 variantsForId，
            // 资源区明示默认版本，错误行在上方
            guard (isSeries ? selectedEpisode : item)?.Id == epId else { return }
            variantsError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func playerPage(ep: EmbyItem, mediaSourceId: String? = nil) -> some View {
        // 首集选定档位（选中版本或排序第一）带给切集/下一集/预载同档择优
        let preferredRank = variantsForId == ep.Id
            ? (sortedVariants.first { $0.id == mediaSourceId } ?? chosenVariant)?.qualityRank
            : nil
        if isSeries {
            DirectPlayerPage(title: "\(item.Name) · \(ep.Name)",
                             urlString: client.streamURL(itemId: ep.Id),
                             episodeTitles: episodes.map { "\(item.Name) · \($0.Name)" },
                             episodeURLs: episodes.map { client.streamURL(itemId: $0.Id) },
                             startEpisode: episodes.firstIndex(of: ep) ?? 0,
                             headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.SeriesId ?? item.Id)",
                             historyId: "emby|\(server.id)|\(item.SeriesId ?? item.Id)", historyTitle: item.SeriesName ?? item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.SeriesId ?? item.Id, historyItemRef: .string("Series"),
                             resolveEpisodeURL: { idx in
                                 guard episodes.indices.contains(idx) else { return nil }
                                 // 带同档策略、失败抛诊断上屏（旧版 try? 吞诊断回退同形态 streamURL 再 404）
                                 let r = try await client.playbackURL(
                                     itemId: episodes[idx].Id, preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod)
                             },
                             embyServer: server,
                             embyItemId: { idx in episodes.indices.contains(idx) ? episodes[idx].Id : nil },
                             serverResumeSeconds: Dictionary(uniqueKeysWithValues:
                                 episodes.enumerated().compactMap { i, e in
                                     e.serverResumeSeconds > 0 ? (i, e.serverResumeSeconds) : nil }),
                             serverDurationSeconds: Dictionary(uniqueKeysWithValues:
                                 episodes.enumerated().compactMap { i, e in
                                     e.runtimeSeconds > 0 ? (i, e.runtimeSeconds) : nil }),
                             resolveInitialURL: {
                                 let r = try await client.playbackURL(
                                     itemId: ep.Id, mediaSourceId: mediaSourceId,
                                     preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod)
                             })
        } else {
            DirectPlayerPage(title: item.Name, urlString: client.streamURL(itemId: item.Id), headers: client.playbackHeaders, startKernel: "fsplayer", progressKey: "emby|\(server.id)|\(item.Id)",
                             historyId: "emby|\(server.id)|\(item.Id)", historyTitle: item.Name,
                             historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                             historyItemId: item.Id, historyItemRef: .string(item.type ?? "Movie"),
                             embyServer: server, embyItemId: { _ in item.Id },
                             serverResumeSeconds: item.serverResumeSeconds > 0
                                 ? [0: item.serverResumeSeconds] : [:],
                             serverDurationSeconds: item.runtimeSeconds > 0
                                 ? [0: item.runtimeSeconds] : [:],
                             resolveInitialURL: {
                                 let r = try await client.playbackURL(
                                     itemId: item.Id, mediaSourceId: mediaSourceId,
                                     preferredRank: preferredRank)
                                 return DirectResolvedURL(url: r.url, playSessionId: r.playSessionId,
                                                          mediaSourceId: r.mediaSourceId,
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod)
                             })
        }
    }

    private func episodeLabel(_ ep: EmbyItem) -> String {
        if let s = ep.ParentIndexNumber, let e = ep.IndexNumber { return "S\(s)E\(e)" }
        return ep.Name
    }

    private func loadEpisodes() async {
        let seriesId = item.type == "Episode" ? item.SeriesId : item.Id
        guard isSeries, let seriesId else { loading = false; return }
        loading = true
        if let seasons = try? await client.seasons(seriesId: seriesId) {
            fetchedSeasonNumbers = seasons.compactMap { $0.IndexNumber }.sorted()
            var all: [EmbyItem] = []
            for season in seasons {
                all += (try? await client.episodes(seriesId: seriesId, seasonId: season.Id)) ?? []
            }
            episodes = all
        }
        // SeriesId 缺失/季集拉取失败但手里这集可播（服务端继续观看直达集）：
        // 不显暂无集数，退单集列表
        if episodes.isEmpty, item.type == "Episode" { episodes = [item] }
        loading = false
        // 默认选中：焦点集 > 本机最近观看集 > 服务端续播集 > 本机最远集 > 首集
        if let focusSeason, let focusEpisode,
           let hit = episodes.first(where: { $0.ParentIndexNumber == focusSeason && $0.IndexNumber == focusEpisode }) {
            selectedSeason = focusSeason
            selectedEpisodeId = hit.Id
        } else if let resume = resumeEpisode {
            selectedSeason = resume.ParentIndexNumber ?? seasonNumbers.first
            selectedEpisodeId = resume.Id
        } else {
            selectedSeason = seasonNumbers.first
            selectedEpisodeId = seasonEpisodes.first?.Id ?? episodes.first?.Id
        }
    }

    private var resumeEpisode: EmbyItem? {
        // 1) 本机最近观看集（历史条目 progressKey 带集序；旧版取最大集序，
        //    回看旧集后进详情仍跳最远集）
        let progressPrefix = "emby|\(server.id)|\(item.SeriesId ?? item.Id)|"
        if let entry = HistoryStore.shared.entries.first(where: {
            ($0.progressKey ?? "").hasPrefix(progressPrefix)
        }), let key = entry.progressKey,
           let idx = Int(key.dropFirst(progressPrefix.count)),
           episodes.indices.contains(idx) {
            return episodes[idx]
        }
        // 2) 服务端续播集（清本机/换设备后靠它）：直达集本身优先，
        //    否则未播完且有位置的集里 LastPlayedDate 最新者
        if item.type == "Episode", item.serverResumeSeconds > 0,
           let hit = episodes.first(where: { $0.Id == item.Id }) {
            return hit
        }
        let serverCandidates = episodes.filter { $0.serverResumeSeconds > 0 }
        if let hit = serverCandidates.max(by: {
            ($0.UserData?.LastPlayedDate ?? "") < ($1.UserData?.LastPlayedDate ?? "")
        }) { return hit }
        // 3) 本机最远集兜底
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let candidates = dict.keys.filter { $0.hasPrefix(progressPrefix) }
            .compactMap { Int($0.dropFirst(progressPrefix.count)) }
        guard let idx = candidates.max(), episodes.indices.contains(idx) else { return nil }
        return episodes[idx]
    }
}

// MARK: - 直连播放页（Emby 等）
/// 取流结果：URL+会话/版本（Emby 回写对账）+选中候选诊断
struct DirectResolvedURL {
    var url: String
    var playSessionId: String? = nil
    var mediaSourceId: String? = nil
    var diag: String = ""
    // 切集/预载新集自带请求头（猫源 play 回的 headers）：nil=沿用宿主 headers，
    // 非 nil 整体替换，防预载命中后拿旧集 headers 播新集链被防盗链拒
    var headers: [String: String]? = nil
    // 新集清晰度档位（猫源 play 回的 variants）：切集/预载命中后展示新集档位，
    // 不再切一集清晰度菜单就消失（旧版只回单 url、variantsStale 后无档可选）
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var playMethod: String? = nil   // Emby PlayMethod 真值随取流透传（R5）
}
struct DirectPlayerPage: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kernel: String? = nil
    let title: String
    let urlString: String
    // 选集/清晰度/下一集（Emby 集列表、猫源集列表传入；无数据不显示对应按钮）
    var episodeTitles: [String] = []
    var episodeURLs: [String] = []
    var startEpisode: Int = 0
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    var startVariant: Int = 0
    var headers: [String: String] = [:]
    var danmakuURL: String? = nil
    var externalSubtitles: [AetherExternalSubtitle] = []
    var startKernel: String = "aether"
    var progressKey: String = ""
    // 历史记录身份（猫源/Emby 传入）：记录的 progressKey 与保存 key 同为 progressKey|集序，切集同步更新
    var historyId: String? = nil
    var historyTitle: String? = nil
    var historyPoster: String? = nil
    var historyModuleId: String? = nil
    var historyItemId: String? = nil
    var historyItemRef: JSONValue? = nil
    var resolveEpisodeURL: ((Int) async throws -> DirectResolvedURL?)? = nil
    // Emby 进度回写身份（P1-4）：非 Emby 入口不传则不上报
    var embyServer: EmbyServer? = nil
    var embyItemId: ((Int) -> String?)? = nil
    // 服务端续播位置/时长（集序→秒，Emby 下传）：续播取 max(本机,服务端)，
    // 播完清进度靠时长判（非 HLS 探不到时长时唯一来源）
    var serverResumeSeconds: [Int: Double] = [:]
    var serverDurationSeconds: [Int: Double] = [:]
    @State private var embyPlaySessionId: String? = nil
    @State private var embyMediaSourceId: String?
    @State private var embyPlayMethod: String? = nil
    @State private var embyStartedEp: Int? = nil
    @State private var resolveError: String? = nil
    @State private var resolvingEpisode = false  // 切集取流中：旧 URL 不以新集号重建
    @State private var resolveErrorEp: Int? = nil
    @State private var initialRetryGeneration = 0
    @State private var lastEmbyReport: Date = .distantPast
    // 下一集预加载（直连页 Emby/猫源，与 App 模块路同口径）：HLS 时长探测+
    // 剩余≤180s/≥90%/片尾针前60s 触发，只预 resolve 不下字节，5 分钟 TTL
    @State private var directDuration: Double? = nil
    @State private var directDurationURL: String? = nil
    @State private var directDurationFailedAt: Date? = nil
    @State private var preloadedEp: Int? = nil
    @State private var preloadedURL: String? = nil
    @State private var preloadedSession: String? = nil
    @State private var preloadedMediaSource: String? = nil
    @State private var preloadedHeaders: [String: String]? = nil
    @State private var preloadedVariantLabels: [String] = []
    @State private var preloadedVariantURLs: [String] = []
    @State private var resolvedVariantLabels: [String] = []
    @State private var resolvedVariantURLs: [String] = []
    // 切集后新集 headers 覆盖宿主初始 headers（猫源每集 play 可回不同防盗链头）
    @State private var resolvedHeaders: [String: String]? = nil
    private var activeHeaders: [String: String] { resolvedHeaders ?? headers }
    @State private var preloadedAt: Date? = nil
    @State private var preloadTask: Task<Void, Never>? = nil
    @State private var preloadAttemptEp: Int? = nil
    @State private var preloadAttemptAt: Date? = nil
    // 初始集异步取流（Emby PlaybackInfo）：解析完才进播放器，失败显诊断并兜底 urlString
    var resolveInitialURL: (() async throws -> DirectResolvedURL)? = nil
    @State private var initialResolved = false
    @State private var initialDiag = ""
    @State private var epIndex: Int? = nil
    @State private var variantIndex: Int? = nil
    @State private var currentURL: String? = nil
    // 弹幕时钟：Aether onTime / Native·Remux onTime 回调共用，宿主 overlay 一份
    @State private var aetherTime: Double = 0
    @State private var danmakuPlaying = true
    @State private var playbackRate: Double = UserDefaults.standard.object(forKey: "settings.defaultRate") as? Double ?? 1
    @StateObject private var danmaku = DanmakuController()
    @State private var showDanmakuPanel = false
    @State private var exitingPlayer = false
    @Namespace private var directShrinkNS
    // 退出动画（Rex）：画面缩回+淡出后再退页，方向同步转回不闪黑
    private func closeDirect() {
        guard !exitingPlayer else { return }
        withAnimation(Theme.Motion.base) { exitingPlayer = true }
        // 方向等缩回淡出完成、与退页同帧再转：动画起点就 exitPlayer
        // 会在淡出中途整屏旋转＝方向乱转（Rex 退出方向不乱转）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            OrientationResolver.exitPlayer()
            dismiss()
        }
    }
    @State private var currentTitle: String? = nil
    // 切集后 variantLabels/variantURLs 仍是上一集的（resolve 只回单 url），标记失效不再展示/可选
    @State private var variantsStale = false
    // 自动路由预探结果（按 URL 记）：怪流预探直达 FS；Emby 直达 FS 不预探
    @State private var autoFSURL: String? = nil
    // 自动回退状态位（按 URL 记）：FS/重封装已失败过的 URL 不再自动进，防互踢成环
    @State private var fsFailedURL: String? = nil
    @State private var remuxFailedURL: String? = nil
    @State private var probeDoneURL: String? = nil
    // AV 直连失败自动降 Aether 只降一次（按 URL 记，防环）
    @State private var nativeFallbackURL: String? = nil
    // 内核粘性记账：manual 只认菜单手动选（kernel 也会被自动降档赋值，不能拿 kernel!=nil 当手动）；
    // recordedGoodKey 防暂停/恢复反复写 UserDefaults
    @State private var manualKernelSelected = false
    @State private var stickinessSuppressed = false
    @State private var probeGeneration = 0
    @State private var resolveGeneration = 0
    @State private var probeDolbyURL: String? = nil
    @State private var probeHDRURL: String? = nil  // 流内 PQ 实锤身份（与怪流 autoFSURL 分开，失败回 Aether）
    @State private var hdrNameRefutedURL: String? = nil  // 名称标 HDR 但流内实锤 SDR：纠回，名称只临时起始
    @State private var lastGoodSampleTime: Double? = nil
    @State private var lastGoodSampleWall: Date? = nil
    @State private var recordedGoodKey: String? = nil
    @State private var goodBaselineKey: String? = nil
    @State private var goodBaselineTime: Double = 0
    @State private var goodBaselineWall: Date? = nil
    // 直连页只有 Emby/猫源点播，isLive 不靠标题猜（含「直播」二字的片名会误判）。
    // isLiveInput 目前无调用方传 true（Emby/猫源三处均默认 false），保留入参供将来直播直连，
    // 下方 onTime/startAt 已按 !isLive 守卫与 App 路一致，接线时不需再改进度逻辑。
    var isLiveInput = false
    // 卡顿记忆线路身份：progressKey（Emby 服务器+剧 / 猫源站源）+画质桶
    private var stallLine: String {
        StallMemory.lineKey(progressKey.isEmpty ? title : progressKey,
                            QualityBucket.bucket((variantLabels.indices.contains(variantIndex ?? startVariant)
                                ? variantLabels[variantIndex ?? startVariant] : "") + " " + title))
    }
    // 同剧内核粘性 key：progressKey（Emby 服务器+剧 / 猫源站源），空则标题
    private var stickinessLine: String { progressKey.isEmpty ? title : progressKey }
    // 起始内核优先序：粘性偏好（手动或已验证成功）> Emby 写死 FS 起始
    // > 卡顿记忆 > 设置默认 > startKernel。首集可 FS 起始，用户切 AE 成功后
    // 同季后续集 AE 起始，不再被写死 FS/预探顶回
    private var formatName: String {
        // 剥剧名只留集名段+档位：剧名含 HDR/杜比字样不是格式标记，
        // 旧版 activeTitle 全拼会误路由（HDR 名称缺口，与 App 路同口径）
        let epPart = activeTitle.hasPrefix(showName)
            ? String(activeTitle.dropFirst(showName.count)) : activeTitle
        return epPart + " " + (activeVariantLabels.indices.contains(variantIndex ?? startVariant)
            ? activeVariantLabels[variantIndex ?? startVariant] : "")
    }
    private var effectiveStartKernel: String {
        if let sticky = KernelStickiness.preferred(line: stickinessLine), sticky.manual {
            return sticky.kernel
        }
        if !isLive && QualityBucket.isDolbyVisionName(formatName) { return "aether" }
        if !isLive && QualityBucket.hdrRouteFSEnabled
            && QualityBucket.isHDR10Name(formatName)
            && hdrNameRefutedURL != activeURL
            && fsFailedURL != activeURL { return "fsplayer" }
        if let sticky = KernelStickiness.preferred(line: stickinessLine) { return sticky.kernel }
        // Emby 直达 FS（用户拍板不再猜取流形态）：卡顿记忆不压过 FS 起始，手动切走仍可
        if startKernel == "fsplayer" { return "fsplayer" }
        // 设置默认内核（P1-5）：auto=Aether 起始+预探路由，其余直达所选内核
        let userDefault = UserDefaults.standard.string(forKey: SettingsKey.defaultKernel) ?? "auto"
        let base = userDefault == "auto" ? startKernel : userDefault
        // 卡顿记忆只跳坏内核：原本选定没坏过不换（只坏 AV/remux
        // 不得把默认顶成 FS），选定坏过才回退替代路。
        if let stall = StallMemory.preferredKernel(line: stallLine, selected: base) {
            return stall
        }
        return base
    }
    private var autoRouteEligible: Bool {
        // 手动粘性才挡预探；自动粘性不挡 HDR10/杜比/怪流实锤路由
        KernelStickiness.preferred(line: stickinessLine)?.manual != true
            && !manualKernelSelected
            && (kernel == "auto" || kernel == nil)
    }
    private var useRemux: Bool {
        // 本 URL 重封装已失败过不再自动进（P0-1）；手动菜单再选 remux 时
        // 各 setter 清 remuxFailedURL，手动重试仍可进
        (kernel ?? effectiveStartKernel) == "remux" && remuxFailedURL != activeURL
    }
    // 当前实际在播内核（成功记粘性用）：auto 归一 aether
    private var actualKernel: String {
        if useRemux { return "remux" }
        if useFS { return "fsplayer" }
        let k = kernel ?? effectiveStartKernel
        return (k == "aether" || k == "auto") ? "aether" : "avplayer"
    }
    // HDR10 名称标记（标题/当前清晰度档）直达 FS 转 SDR；杜比不进 FS，
    // 设置关不路由，手动/粘性由 autoRouteEligible 守卫，FS 失败不回踢
    private var hdrRoutedFS: Bool {
        !isLive && autoRouteEligible && QualityBucket.hdrRouteFSEnabled
            && QualityBucket.isHDR10Name(formatName)
            && hdrNameRefutedURL != activeURL
            && fsFailedURL != activeURL
    }
    private var dolbyRoutedAether: Bool {
        !isLive && autoRouteEligible
            && (QualityBucket.isDolbyVisionName(formatName) || probeDolbyURL == activeURL)
    }
    private var useFS: Bool {
        !dolbyRoutedAether
            && ((kernel ?? effectiveStartKernel) == "fsplayer" || hdrRoutedFS
            || (!isLive && autoRouteEligible && autoFSURL != nil && autoFSURL == activeURL
                && fsFailedURL != activeURL))
    }
    private var probePending: Bool {
        // 直播不挡预探（FLV 直播本就不路由重封装）
        !isLive && autoRouteEligible && !hdrRoutedFS && !dolbyRoutedAether
            && (effectiveStartKernel == "aether" || effectiveStartKernel == "auto")
            && validURL != nil && probeDoneURL != activeURL
    }
    private var activeURL: String { currentURL ?? urlString }
    private var activeVariantLabels: [String] {
        !resolvedVariantLabels.isEmpty ? resolvedVariantLabels
            : (variantsStale ? [] : variantLabels)
    }
    private var activeVariantURLs: [String] {
        !resolvedVariantURLs.isEmpty ? resolvedVariantURLs
            : (variantsStale ? [] : variantURLs)
    }
    // resolve 回的新集档位落位：标签/地址等长非空才认，选中下标对齐当前 url
    private func applyResolvedVariants(labels: [String], urls: [String], url: String) {
        guard !labels.isEmpty, labels.count == urls.count else { return }
        resolvedVariantLabels = labels
        resolvedVariantURLs = urls
        variantsStale = false
        variantIndex = urls.firstIndex(of: url)
    }
    // 只认 http/https 绝对地址，垃圾串不进播放器黑屏
    private var validURL: URL? {
        guard let u = URL(string: activeURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    private var activeTitle: String {
        // 切集后 currentTitle 只剩集名：拼回剧名，顶栏不丢剧名（首集同格式）
        guard let cur = currentTitle, !cur.isEmpty else { return title }
        return cur.contains(showName) ? cur : "\(showName) · \(cur)"
    }
    private var curEp: Int { epIndex ?? startEpisode }
    private var isLive: Bool { isLiveInput }
    // 剧名（去「· 集名」后缀）：片头/片尾标记 key 口径与 App 路一致
    private var showName: String {
        title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
    }
    // 集号优先集名解析（第X集/EPX），解析不到用集序；废弃标题末数字组猜集
    private var danmakuEpisode: Int {
        DanmakuTitle.episodeNumber(in: activeTitle) ?? (curEp + 1)
    }
    private var danmakuKey: String {
        // 带 progressKey+集序唯一键：同名同集号不同剧/线路切过去必须重跑，不串弹幕
        "\(progressKey)|\(curEp)|\(showName)|\(danmakuEpisode)|\(curEp == startEpisode ? (danmakuURL ?? "") : "")"
    }
    private var danmakuInfoText: String {
        danmaku.isOn ? "开（\(danmaku.items.count) 条）" : "关"
    }
    // Aether 续播起点：直播不续播；点播取 max(记住进度, 本剧片头标记)
    private var aetherStartAt: Double {
        guard !isLive else { return 0 }
        let remember = UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
        let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
        let local = remember ? Double(dict[key] ?? 0) : 0
        // 服务端续播接通：清本机/换设备后仍从服务端位置续（旧版只认本机）
        let saved = max(local, serverResumeSeconds[curEp] ?? 0)
        let autoSkip = UserDefaults.standard.object(forKey: "settings.autoSkip") as? Bool ?? true
        return autoSkip ? max(saved, Double(UserDefaults.standard.integer(forKey: "skipIntro." + showName))) : saved
    }
    private func manualKernelChosen(_ k: String) {
        autoFSURL = nil
        probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        if k == "auto" {
            KernelStickiness.clear(line: stickinessLine)
            manualKernelSelected = false
            stickinessSuppressed = true
            probeDoneURL = nil
            probeGeneration += 1
        } else {
            manualKernelSelected = true
            stickinessSuppressed = false
            if !isLive {
                KernelStickiness.recordGood(line: stickinessLine, kernel: k, manual: true)
            }
        }
        kernel = k
    }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 缩回锚点：详情式 16:9 海报区，退出时播放层 matchedGeometry
            // 缩回此处再退页（push 页跨页 matched 不成立，页内锚点同 App 路）
            VStack(spacing: 0) {
                Color.black.aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { PosterImage(urlString: historyPoster).opacity(0.55) }
                    .clipped()
                    .matchedGeometryEffect(id: "direct-shrink", in: directShrinkNS,
                                           isSource: exitingPlayer)
                Spacer()
            }
            .opacity(exitingPlayer ? 1 : 0)
            if let resolveError {
                resolveErrorOverlay(resolveError)
            } else if resolvingEpisode {
                PlayerLoadingView(title: activeTitle, stage: "切集取流中…",
                                  timeout: 15, onCancel: { closeDirect() })
            } else if resolveInitialURL != nil && !initialResolved {
                PlayerLoadingView(title: activeTitle, stage: initialDiag.isEmpty ? "向服务器取流…" : initialDiag,
                                  timeout: 15, onCancel: { closeDirect() })
            } else if let url = validURL {
                kernelBranch(url: url)
            } else {
                invalidURLOverlay
            }
            // 弹幕宿主层：三内核共用一份渲染+面板，切内核不丢不重下
            if validURL != nil, resolveError == nil, initialResolved || resolveInitialURL == nil {
                DanmakuOverlay(controller: danmaku, currentTime: aetherTime, isPlaying: danmakuPlaying, playbackRate: playbackRate)
                    .ignoresSafeArea()
            }
            if showDanmakuPanel {
                DanmakuPanel(controller: danmaku) { showDanmakuPanel = false }
            }
        }
        .matchedGeometryEffect(id: "direct-shrink", in: directShrinkNS,
                               isSource: !exitingPlayer)
        .clipShape(RoundedRectangle(cornerRadius: exitingPlayer ? 16 : 0))
        .animation(Theme.Motion.drawer, value: showDanmakuPanel)
        // 方向宿主层：挂直连页外层，切集/切内核只换内层视图不触发方向退出
        .playerOrientation(isLive: isLive)
        .navigationTitle(activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { recordHistory(ep: curEp) }
        // 换 URL（切集 resolve 回包/切清晰度/重取链）清预探残留，旧集 autoFS 不串新集
        .onChange(of: activeURL) { _ in autoFSURL = nil }
        .onDisappear {
            preloadTask?.cancel(); preloadTask = nil
            // 未成功取流/位置 0 不报 stopped，防清服务端续播
            if embyStartedEp == curEp, aetherTime > 0 {
                embyReport(.stopped, paused: true)
            }
        }
        .task(id: initialRetryGeneration) {
            guard let resolveInitialURL, !initialResolved else {
                // 无异步取流入口（猫源直链）进页即报 started（Emby 恒有取流入口）
                if resolveInitialURL == nil { reportStartedIfNeeded(ep: curEp) }
                return
            }
            do {
                let r = try await resolveInitialURL()
                currentURL = r.url
                embyPlaySessionId = r.playSessionId
                embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                if let h = r.headers { resolvedHeaders = h }
                if !r.diag.isEmpty {
                    initialDiag = r.diag
                    // R5：成功诊断可见（旧版只在加载页一闪、进播放即消失）：
                    // toast 2.5s + 日志留痕，真机截图/日志可对候选形态
                    NSLog("[Emby] resolved %@", r.diag)
                    NotificationCenter.default.post(
                        name: Notification.Name("MerlinToast"),
                        object: "Emby 取流：\(r.diag)")
                }
                initialResolved = true
                // 取流成功才报 started（旧版取流前就报，404 退页再报 0 位置 stopped）
                reportStartedIfNeeded(ep: curEp)
            } catch {
                resolveError = error.localizedDescription
                resolveErrorEp = curEp
            }
        }
        .task(id: danmakuKey) {
            // 自带弹幕只认首集那份：切集 resolveEpisodeURL 不回弹幕，旧 URL 是上一集的，
            // 切集后 provided 置 nil 走自动匹配（旧版切集串弹幕/恒 0 条）
            danmaku.prepare(title: showName,
                            episodeIndex: danmakuEpisode - 1,
                            isLive: isLive,
                            providedURL: curEp == startEpisode ? danmakuURL : nil,
                            identity: "\(progressKey)|\(curEp)")
        }
        .task(id: activeURL + (autoRouteEligible ? "|probe|\(probeGeneration)" : "")) {
            guard !isLive, autoRouteEligible, let url = validURL else { return }
            // 按进入时的原始串记账：activeURL 与 url.absoluteString 编码形态可能不同，
            // 旧版拿两者互比会把结果丢掉、probePending 永不解除
            let target = activeURL
            let gen = probeGeneration
            let hdrs = activeHeaders
            let r = await StreamProbe.probe(url: url, headers: hdrs, isLive: isLive)
            guard activeURL == target, probeDoneURL != target,
                  gen == probeGeneration, activeHeaders == hdrs, autoRouteEligible else { return }
            if let size = r.videoSize {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
            NSLog("[HDR] probe basis=%@ conclusive=%@ hdr=%@ dolby=%@ nameHDR=%@",
                  r.hdrBasis, r.hdrConclusive ? "yes" : "no",
                  r.isHDR10 ? "yes" : "no", r.isDolbyVision ? "yes" : "no",
                  QualityBucket.isHDR10Name(formatName) ? "yes" : "no")
            if r.hdrConclusive, !r.isHDR10, !r.isDolbyVision {
                hdrNameRefutedURL = target
            }
            if r.isDolbyVision {
                probeDolbyURL = target
            } else if r.isHDR10 && !r.useRemux
                        && QualityBucket.hdrRouteFSEnabled {
                probeHDRURL = target
                autoFSURL = target
            } else if r.useRemux {
                autoFSURL = target
            }
            probeDoneURL = target
        }
    }

    // run347 停线拆分：body 391 行整链 type-check 超时风险（run340 同类），
    // 以下分支为原 body 内联代码纯搬移，逻辑零改动，各层单独 type-check。
    @ViewBuilder private func resolveErrorOverlay(_ errorText: String) -> some View {
                // 取流全失败诊断常驻上屏可截图，不自动兜底同形态直链再 404 一遍
                // （旧版诊断显 1.2 秒后兜底 streamURL 同形态，定点信息一闪而过）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("取流失败").font(.headline).foregroundStyle(.white)
                    ScrollView {
                        Text(errorText).font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.85))
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                    .padding(.horizontal, 32)
                    HStack(spacing: 12) {
                        Button("重试取流") { retryResolve() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        if !initialResolved {
                            // 明示兜底：用户主动选才试同形态直链，不静默自动兜底
                            Button("兜底直链试播") {
                                resolveError = nil
                                initialResolved = true
                                // R1：兜底试播也报 started，否则 progress/stopped
                                // 全被 embyStartedEp guard 挡，服务端续播永不更新
                                reportStartedIfNeeded(ep: curEp)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                        Button("返回") { closeDirect() }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                }
    }

    @ViewBuilder private var invalidURLOverlay: some View {
                // 无效 URL 错误态：有退出路，不黑屏困死（导航栏已隐藏）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放地址无效").font(.headline).foregroundStyle(.white)
                    Text(activeURL).font(.caption).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(3).multilineTextAlignment(.center).padding(.horizontal, 32)
                    Button("返回") { closeDirect() }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                }
    }

    @ViewBuilder private func kernelBranch(url: URL) -> some View {
        if probePending {
                    PlayerLoadingView(title: activeTitle, stage: "探测流形态…", timeout: 8,
                                      onCancel: { closeDirect() },
                                      extraActionLabel: "跳过探测直接播",
                                      onExtraAction: { probeDoneURL = activeURL })
        } else if useRemux {
            remuxBranch(url: url)
        } else if useFS {
            fsBranch(url: url)
        } else if dolbyRoutedAether || (kernel ?? effectiveStartKernel) == "aether" || (kernel ?? effectiveStartKernel) == "auto" {
            aetherBranch(url: url)
        } else {
            nativeBranch(url: url)
        }
    }

    @ViewBuilder private func remuxBranch(url: URL) -> some View {
                    RemuxPlayerView(url: url, headers: activeHeaders, title: activeTitle,
                                    danmakuInfoText: danmakuInfoText,
                                    onOpenDanmakuPanel: { showDanmakuPanel = true },
                                    onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) },
                                    onRateChange: { playbackRate = $0 },
                                    autoRouted: fsFailedURL == activeURL, isLive: isLive,
                                    onClose: { closeDirect() },
                                    onKernelChange: { k in
                                        StallMemory.clear(line: stallLine, ifBadKernel: k)
                                        if k == "fsplayer" { fsFailedURL = nil }
                                        if k == "remux" { remuxFailedURL = nil }
                                        manualKernelChosen(k)
                                    },
                                    onFallback: {
                                        remuxFailedURL = activeURL
                                        StallMemory.record(line: stallLine, badKernel: "remux")
                                        KernelStickiness.recordBad(line: stickinessLine, kernel: "remux")
                                        manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                                        // 自动链 Aether→FS→重封装→AV：FS 已失败过不再回 Aether 互踢
                                        kernel = fsFailedURL == activeURL ? "avplayer" : "aether"
                                    },
                                    // P1-播13 签名过期 403/410：有取流回调才
                                    // 重新取链，无回调走错误页明示过期
                                    onExpiredLink: (resolveEpisodeURL != nil
                                        || (resolveInitialURL != nil && curEp == startEpisode))
                                        ? { reResolveCurrentLink() } : nil,
                                    progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                    episodeNames: episodeTitles, currentEpisode: curEp,
                                    onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                    variantLabels: activeVariantLabels,
                                    currentVariant: variantIndex ?? startVariant,
                                    onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                        variantIndex = idx
                                        directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                        goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                                        if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                    } : nil,
                                    onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil)
                        .id(activeURL + "|remux|\(curEp)")
                        .ignoresSafeArea()
    }

    @ViewBuilder private func fsBranch(url: URL) -> some View {
                    makeFSPlayerTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: episodeTitles, currentEpisode: curEp,
                        onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                        isLive: isLive, currentKernel: "fsplayer",
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        externalSubtitles: externalSubtitles.map {
                            FSExternalSubtitle(url: $0.url, label: $0.label, headers: $0.headers)
                        },
                        onKernel: { k in
                            StallMemory.clear(line: stallLine, ifBadKernel: k)
                            if k == "fsplayer" { fsFailedURL = nil }
                            if k == "remux" { remuxFailedURL = nil }
                            manualKernelChosen(k)
                        },
                        onTime: { handlePlayerTime($0) },
                        onPlayingChange: { handlePlayingChange($0) },
                        onRateChange: { playbackRate = $0 },
                        onVideoSize: { size in
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        },
                        startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        },
                        onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        },
                        onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        },
                        skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        onFailure: fsFailedURL == activeURL ? nil : { reason in
                            // 先捕获 HDR 身份再写失败位（写完 hdrRoutedFS 恒 false）
                            let wasHDR = hdrRoutedFS || probeHDRURL == activeURL
                            let dest = (wasHDR || remuxFailedURL == activeURL)
                                ? "aether" : "remux"
                            fsFailedURL = activeURL
                            StallMemory.record(line: stallLine, badKernel: "fsplayer")
                            KernelStickiness.recordBad(line: stickinessLine, kernel: "fsplayer")
                            manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                            NSLog("[HDR] FS fail ep=%d hdrRouted=%@ reason=%@ -> %@",
                                  curEp, wasHDR ? "yes" : "no", reason, dest)
                            kernel = dest
                        },
                        progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)")
                        .id(activeURL + "|fsplayer|\(curEp)")
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea()
    }

    @ViewBuilder private func aetherBranch(url: URL) -> some View {
                    makeAetherTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: episodeTitles, currentEpisode: curEp,
                        onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                        isLive: isLive, currentKernel: kernel ?? effectiveStartKernel,
                        danmakuOn: danmaku.isOn, danmakuCount: danmaku.items.count,
                        onToggleDanmaku: { danmaku.isOn = $0 },
                        onOpenDanmakuPanel: { showDanmakuPanel = true },
                        externalSubtitles: externalSubtitles,
                        onKernel: { k in
                            if k == "remux" || k == "fsplayer" {
                                StallMemory.record(line: stallLine, badKernel: "aether")
                                if k == "fsplayer" { fsFailedURL = nil }
                                if k == "remux" { remuxFailedURL = nil }
                            } else { StallMemory.clear(line: stallLine, ifBadKernel: k) }
                            manualKernelChosen(k)
                        },
                        onAutoFailure: {
                            // Aether 黑屏/失败自动切 FS；FS 已失败过的 URL 改降重封装防环，
                            // 重封装也失败过则落 AV，不回已失败内核互踢
                            StallMemory.record(line: stallLine, badKernel: "aether")
                            KernelStickiness.recordBad(line: stickinessLine, kernel: "aether")
                            manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                            kernel = fsFailedURL != activeURL ? "fsplayer"
                                : (remuxFailedURL != activeURL ? "remux" : "avplayer")
                        },
                        autoBlackScreenSwitch: autoRouteEligible && !dolbyRoutedAether && fsFailedURL != activeURL,
                        onRateChange: { playbackRate = $0 },
                        onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) }, onVideoSize: { size in
                            OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
                        }, startAt: aetherStartAt,
                        onMarkIntro: { [show = showName] t in
                            UserDefaults.standard.set(Int(t), forKey: "skipIntro." + show)
                        }, onMarkOutro: { [show = showName] remain in
                            UserDefaults.standard.set(Int(remain), forKey: "skipOutro." + show)
                        }, onResetSkip: { [show = showName] in
                            UserDefaults.standard.removeObject(forKey: "skipIntro." + show)
                            UserDefaults.standard.removeObject(forKey: "skipOutro." + show)
                        }, skipOutro: isLive ? 0 : Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName)),
                        progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)")
                        .id(activeURL + "|aether|" + (kernel ?? effectiveStartKernel) + "|\(curEp)")
                        // Aether 页接管：停旧 Native 小窗，防跨内核双播
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea()
    }

    @ViewBuilder private func nativeBranch(url: URL) -> some View {
                MerlinPlayerView(url: url, headers: activeHeaders,
                                 title: activeTitle,
                                 danmakuInfoText: danmakuInfoText,
                                 onOpenDanmakuPanel: { showDanmakuPanel = true },
                                 onTime: { handlePlayerTime($0) }, onPlayingChange: { handlePlayingChange($0) },
                                 onRateChange: { playbackRate = $0 },
                                 kernel: Binding(get: { kernel ?? effectiveStartKernel }, set: { k in
                                     StallMemory.clear(line: stallLine, ifBadKernel: k)
                                     if k == "fsplayer" { fsFailedURL = nil }
                                     if k == "remux" { remuxFailedURL = nil }
                                     manualKernelChosen(k)
                                 }),
                                 progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                 onPlaybackFailure: {
                                     // AV 直连失败自动降 Aether 一次，不只剩错误文字困死
                                     guard nativeFallbackURL != activeURL else { return }
                                     nativeFallbackURL = activeURL
                                     StallMemory.record(line: stallLine, badKernel: "avplayer")
                                     KernelStickiness.recordBad(line: stickinessLine, kernel: "avplayer")
                                        manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                                     // 链尾 AV 也失败且 FS/重封装都失败过：停错误页手动选，不回 Aether 互踢
                                     if !(fsFailedURL == activeURL && remuxFailedURL == activeURL) {
                                         kernel = "aether"
                                     }
                                 },
                                 episodeNames: episodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: activeVariantLabels,
                                 currentVariant: variantIndex ?? startVariant,
                                 onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                     variantIndex = idx
                                     directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                     goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                     probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                                     if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                 } : nil,
                                 onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                                 isLive: isLive,
                                 // 直连页无分离音轨，AV 失败手动出口与自动降档同路：切 Aether
                                 fallbackLabel: "切 Aether 播放",
                                 onErrorFallback: {
                                     StallMemory.clear(line: stallLine, ifBadKernel: "aether")
                                     manualKernelSelected = true
                                     KernelStickiness.recordGood(line: stickinessLine, kernel: "aether", manual: true)
                                     kernel = "aether"
                                 },
                                 onCloseHost: { closeDirect() })
                    .id(activeURL + (kernel ?? effectiveStartKernel) + "|\(curEp)")
                    .ignoresSafeArea()
    }
    // Emby 回写：开始/周期(10s)/暂停变化/切集与退页停止（P1-4）
    func embyReport(_ event: EmbyClient.PlaybackEvent, ep: Int? = nil,
                    position: Double? = nil, paused: Bool? = nil) {
        let targetEp = ep ?? curEp
        // progress/stopped 只认已成功取流报过 started 的集；位置 0 的
        // stopped 不报（防服务端清续播）
        if event != .started {
            guard embyStartedEp == targetEp else { return }
            if event == .stopped, (position ?? aetherTime) <= 0 { return }
        }
        guard let embyServer, let itemId = embyItemId?(targetEp) else { return }
        EmbyClient(server: embyServer).reportPlayback(
            itemId: itemId, positionSeconds: position ?? aetherTime,
            isPaused: paused ?? !danmakuPlaying, event: event,
            playSessionId: embyPlaySessionId, mediaSourceId: embyMediaSourceId,
            playMethod: embyPlayMethod ?? "DirectStream")
        lastEmbyReport = Date()
    }
    func reportStartedIfNeeded(ep: Int) {
        guard embyServer != nil, embyStartedEp != ep else { return }
        embyStartedEp = ep
        embyReport(.started, ep: ep, position: aetherStartAt, paused: false)
    }
    func retryResolve() {
        let ep = resolveErrorEp ?? curEp
        resolveError = nil
        resolveErrorEp = nil
        if !initialResolved, ep == startEpisode {
            initialRetryGeneration += 1
        } else if ep == curEp, resolveEpisodeURL != nil {
            selectEpisode(ep)
        } else {
            reResolveCurrentLink()
        }
    }
    // 四内核 onTime 共用：弹幕时钟+本机进度+Emby 周期回写一处收口（P1-5 一致性小刀）
    func handlePlayerTime(_ t: Double) {
        if resolvingEpisode { return }  // 切集取流中旧集回调不写新集时钟/进度
        guard abs(t - aetherTime) >= 1 else { return }
        aetherTime = t
        // 成功起播 2 秒门槛（与 App 路同口径）：位置真推进 ≥2 秒且墙钟
        // ≥1.5 秒才记粘性；旧版 playing 一变 true 立即记，起播即失败的
        // 内核也被钉成偏好、seek 跳跃也算成功
        if danmakuPlaying, !isLive, !stickinessSuppressed {
            let k = actualKernel
            let key = activeURL + "|" + k + "|\(curEp)"
            let now = Date()
            if let lt = lastGoodSampleTime, let lw = lastGoodSampleWall {
                let wall = now.timeIntervalSince(lw)
                if t < lt || t - lt > max(3, wall * 3.5 + 1) {
                    goodBaselineKey = nil; recordedGoodKey = nil
                }
            }
            lastGoodSampleTime = t; lastGoodSampleWall = now
            if goodBaselineKey != key {
                goodBaselineKey = key
                goodBaselineTime = t
                goodBaselineWall = Date()
            } else if recordedGoodKey != key, t - goodBaselineTime >= 2,
                      (goodBaselineWall.map { Date().timeIntervalSince($0) >= 1.5 } ?? false) {
                recordedGoodKey = key
                KernelStickiness.recordGood(line: stickinessLine, kernel: k,
                                            manual: manualKernelSelected && kernel == k)
                // 自动清粘性：同 App 路，成功实证清本内核卡顿坏记忆
                StallMemory.clear(line: stallLine, ifBadKernel: k)
            }
        }
        if !isLive {
            let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
            // 播完清进度（旧版 FS/Aether 播完仍挂继续观看、续播点在片尾）：
            // 时长认服务端 RunTimeTicks 或 HLS 探测，距尾 ≤10 秒清
            let knownDuration = serverDurationSeconds[curEp] ?? directDuration ?? 0
            if knownDuration > 60, t >= knownDuration - 10 {
                ProgressStore.remove(key: key)
            } else if t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                ProgressStore.save(key: key, seconds: Int(t))
            }
        }
        maybePreloadDirect(time: t)
        if embyServer != nil && Date().timeIntervalSince(lastEmbyReport) >= 10 {
            embyReport(.progress, position: t, paused: false)
        }
    }
    func handlePlayingChange(_ playing: Bool) {
        danmakuPlaying = playing
        if !playing { lastGoodSampleTime = nil; lastGoodSampleWall = nil }
        // 成功记粘性改走 handlePlayerTime 的 2 秒推进门槛，不在此立即记
        embyReport(.progress, paused: !playing)
    }
    // 与进度保存同 key：progressKey|集序，继续观看「看到 mm:ss」才查得到
    func recordHistory(ep: Int) {
        guard let historyId, !progressKey.isEmpty else { return }
        HistoryStore.shared.record(id: historyId, title: historyTitle ?? title,
                                   poster: historyPoster, progressKey: "\(progressKey)|\(ep)",
                                   moduleId: historyModuleId, itemId: historyItemId, itemRef: historyItemRef)
    }
}

// MARK: - 网页嗅探
final class WebSniffer: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String?, Never>?
    private var timer: Timer?

    func sniff(url: URL, headers: [String: String]) async -> String? {
        await withCheckedContinuation { cont in
            continuation = cont
            DispatchQueue.main.async { [weak self] in
                guard let self else { cont.resume(returning: nil); return }
                let config = WKWebViewConfiguration()
                let script = WKUserScript(source: """
                (function(){
                  window.__found = [];
                  function push(u){ try{
                    if(!u) return;
                    u = new URL(String(u), location.href).href;
                    if(!/\\.(m3u8|mp4|flv|mpd)(\\?|$)/i.test(u)) return;
                    if(window.__found.some(function(f){return f.u===u;})) return;
                    window.__found.push({u:u, t:Date.now()});
                  }catch(e){} }
                  var of = window.fetch;
                  window.fetch = function(){ try{ push(arguments[0] && arguments[0].url || arguments[0]); }catch(e){} return of.apply(this, arguments); };
                  var oo = XMLHttpRequest.prototype.open;
                  XMLHttpRequest.prototype.open = function(m, u){ push(u); return oo.apply(this, arguments); };
                  setInterval(function(){
                    document.querySelectorAll('video,source').forEach(function(v){ push(v.src || v.currentSrc); });
                    try{ performance.getEntriesByType('resource').forEach(function(r){ push(r.name); }); }catch(e){}
                  }, 500);
                })();
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false)
                config.userContentController.addUserScript(script)
                let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
                wv.navigationDelegate = self
                self.webView = wv
                var req = URLRequest(url: url)
                headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
                wv.load(req)
                var ticks = 0
                self.timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                    guard let self else { t.invalidate(); return }
                    ticks += 1
                    // m3u8 优先：先有非 m3u8 时多等约 1 秒看有没有 m3u8
                    let js = """
                    (function(){
                      var f = window.__found || [];
                      if (!f.length) return '';
                      var m = f.filter(function(x){ return /\\.m3u8(\\?|$)/i.test(x.u); });
                      if (m.length) return m[0].u;
                      if (Date.now() - f[0].t > 1000) return f[0].u;
                      return '';
                    })()
                    """
                    self.webView?.evaluateJavaScript(js) { value, _ in
                        if let s = value as? String, !s.isEmpty {
                            self.finish(s)
                        } else if ticks >= 25 {
                            self.finish(nil)
                        }
                    }
                }
            }
        }
    }

    private func finish(_ result: String?) {
        timer?.invalidate(); timer = nil
        webView?.stopLoading(); webView = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}


extension DirectPlayerPage {
    // P1-播13 过期链重新取流：同集现铸新 URL，不切集不清弹幕时钟；
    // 取不到保持旧链，Remux 侧同 URL 只触发一次后走错误页明示。
    func reResolveCurrentLink() {
        let ep = curEp
        resolveGeneration += 1
        let gen = resolveGeneration
        if let resolveEpisodeURL {
            Task { @MainActor in
                do {
                    if let r = try await resolveEpisodeURL(ep), curEp == ep, gen == resolveGeneration {
                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                        currentURL = r.url
                        embyPlaySessionId = r.playSessionId
                        embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                        if let h = r.headers { resolvedHeaders = h }
                        applyResolvedVariants(labels: r.variantLabels, urls: r.variantURLs, url: r.url)
                    }
                } catch {
                    // 重取链失败诊断上屏（旧版静默保持过期链）
                    guard curEp == ep, gen == resolveGeneration else { return }
                    resolveError = error.localizedDescription
                    resolveErrorEp = ep
                }
            }
        } else if let resolveInitialURL, ep == startEpisode {
            Task { @MainActor in
                do {
                    let r = try await resolveInitialURL()
                    guard curEp == ep, gen == resolveGeneration else { return }
                    probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
                    currentURL = r.url
                    embyPlaySessionId = r.playSessionId
                    embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                    if let h = r.headers { resolvedHeaders = h }
                } catch {
                    guard curEp == ep, gen == resolveGeneration else { return }
                    resolveError = error.localizedDescription
                    resolveErrorEp = ep
                }
            }
        }
    }

    // 预加载门：开关默认开、低电量/严重发热不预载、直播/无下一集不预载
    func maybePreloadDirect(time t: Double) {
        let enabled = UserDefaults.standard.object(forKey: SettingsKey.nextEpisodePreload) as? Bool ?? true
        let info = ProcessInfo.processInfo
        let powerBlocked = info.isLowPowerModeEnabled
            || info.thermalState == .serious || info.thermalState == .critical
            || PreloadNetworkGate.blocksPreload
        guard enabled, !powerBlocked, !isLive, danmakuPlaying,
              curEp + 1 < episodeTitles.count else { return }
        if directDuration == nil {
            // 服务端时长优先：Emby 非 HLS 直链探不到 EXTINF，旧版永不预载
            if let serverDur = serverDurationSeconds[curEp], serverDur > 60 {
                directDuration = serverDur
            } else {
                startDirectDurationProbe()
                return
            }
        }
        guard let duration = directDuration, duration > 60 else { return }
        let outroMark = Double(UserDefaults.standard.integer(forKey: "skipOutro." + showName))
        let outroTrigger = outroMark > 0 && outroMark < duration - 30
            ? duration - outroMark - 60 : Double.greatestFiniteMagnitude
        guard duration - t <= 180 || t / duration >= 0.9 || t >= outroTrigger else { return }
        let next = curEp + 1
        if preloadedEp == next, preloadedURL != nil,
           let at = preloadedAt, Date().timeIntervalSince(at) <= 300 { return }
        if preloadTask != nil, preloadAttemptEp == next { return }
        if preloadAttemptEp == next, let at = preloadAttemptAt,
           Date().timeIntervalSince(at) < 240 { return }
        if preloadAttemptEp != next { preloadTask?.cancel() }
        preloadAttemptEp = next
        let attemptAt = Date()
        preloadAttemptAt = attemptAt
        let fromEp = curEp
        preloadTask = Task { @MainActor in
            defer {
                if preloadAttemptEp == next, preloadAttemptAt == attemptAt { preloadTask = nil }
            }
            var resolved: String? = nil
            var resolvedSession: String? = nil
            var resolvedMediaSource: String? = nil
            var resolvedHdrs: [String: String]? = nil
            var resolvedLabels: [String] = []
            var resolvedURLs: [String] = []
            if let resolveEpisodeURL {
                // 预载失败静默（不打断正片），切集时现取并诊断上屏
                if let r = try? await resolveEpisodeURL(next) {
                    resolved = r.url
                    resolvedSession = r.playSessionId
                    resolvedMediaSource = r.mediaSourceId
                    resolvedHdrs = r.headers
                    resolvedLabels = r.variantLabels
                    resolvedURLs = r.variantURLs
                }
            } else if episodeURLs.indices.contains(next), !episodeURLs[next].isEmpty {
                resolved = episodeURLs[next]
                // 已知直链只预探路由暖缓存，不下字节
                if let u = URL(string: episodeURLs[next]) {
                    _ = await StreamProbe.probe(url: u, headers: headers, isLive: false)
                }
            }
            guard !Task.isCancelled, curEp == fromEp,
                  preloadAttemptAt == attemptAt else { return }
            guard let resolved, !resolved.isEmpty else {
                // 预 resolve 失败不锁死本集：60 秒后可重试（旧 240 秒=放弃）
                NSLog("[Preload] direct ep=%d failed retryIn=60s", next)
                preloadAttemptAt = Date().addingTimeInterval(-180)
                return
            }
            NSLog("[Preload] direct ep=%d resolved in %.1fs via=%@", next,
                  Date().timeIntervalSince(attemptAt),
                  resolveEpisodeURL != nil ? "resolveEpisodeURL" : "knownURL")
            preloadedEp = next
            preloadedURL = resolved
            preloadedSession = resolvedSession
            preloadedMediaSource = resolvedMediaSource
            preloadedHeaders = resolvedHdrs
            preloadedVariantLabels = resolvedLabels
            preloadedVariantURLs = resolvedURLs
            preloadedAt = Date()
        }
    }
    func startDirectDurationProbe() {
        guard directDurationURL != activeURL,
              (directDurationFailedAt.map { Date().timeIntervalSince($0) >= 60 } ?? true),
              let url = validURL else { return }
        directDurationURL = activeURL
        let target = activeURL
        let hdrs = activeHeaders
        Task { @MainActor in
            var dur = await Self.fetchHLSDuration(url: url, headers: hdrs)
            if dur == nil {
                // 非 HLS 直链（网盘 MP4/MKV）无 EXTINF：AVAsset 探容器时长兜底，
                // 否则 directDuration 永 nil、预加载整链不触发（猫源 FAIL 死点）
                let asset = hdrs.isEmpty ? AVURLAsset(url: url)
                    : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": hdrs])
                if let d = try? await asset.load(.duration) {
                    let sec = CMTimeGetSeconds(d)
                    if sec.isFinite, sec > 60 { dur = sec }
                }
            }
            guard activeURL == target else { return }
            if let dur {
                directDuration = dur
                directDurationFailedAt = nil
                NSLog("[Preload] direct duration=%.0fs ep=%d", dur, curEp)
            } else {
                directDurationURL = nil
                directDurationFailedAt = Date()
                NSLog("[Preload] direct duration probe failed ep=%d retryIn=60s", curEp)
            }
        }
    }
    static func fetchHLSDuration(url: URL, headers: [String: String]) async -> Double? {
        await StreamProbe.hlsDuration(url: url, headers: headers)
    }

    func selectEpisode(_ idx: Int) {
        guard episodeTitles.indices.contains(idx) else { return }
        // 预载命中（5 分钟内）直接用预 resolve 的链，不再现铸等待
        NSLog("[Preload] direct select ep=%d hit=%@", idx,
              preloadedEp == idx && preloadedURL != nil
                ? ((preloadedAt.map { Date().timeIntervalSince($0) <= 300 } ?? false)
                    ? "yes" : "expired") : "no")
        let cachedPreload: String? = (preloadedEp == idx
            && (preloadedAt.map { Date().timeIntervalSince($0) <= 300 } ?? false))
            ? preloadedURL : nil
        let cachedSession = cachedPreload != nil ? preloadedSession : nil
        let cachedMediaSource = cachedPreload != nil ? preloadedMediaSource : nil
        let cachedHeaders = cachedPreload != nil ? preloadedHeaders : nil
        let cachedLabels = cachedPreload != nil ? preloadedVariantLabels : []
        let cachedURLs = cachedPreload != nil ? preloadedVariantURLs : []
        preloadTask?.cancel(); preloadTask = nil
        preloadedEp = nil; preloadedURL = nil; preloadedAt = nil
        preloadedSession = nil; preloadedMediaSource = nil; preloadedHeaders = nil
        preloadedVariantLabels = []; preloadedVariantURLs = []
        resolvedVariantLabels = []; resolvedVariantURLs = []
        resolveError = nil; resolveErrorEp = nil
        directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
        // 切集前给旧集报 stopped（此刻 aetherTime 还是旧集位置，归零后报 0 会清服务端续播）
        if idx != curEp { embyReport(.stopped, ep: curEp, paused: true) }
        resolveGeneration += 1
        let gen = resolveGeneration
        if !manualKernelSelected { kernel = nil }
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        probeDoneURL = nil; probeGeneration += 1; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        epIndex = idx
        autoFSURL = nil
        aetherTime = 0   // 弹幕时钟随切集归零，旧集时刻不串新集窗口
        recordHistory(ep: idx)
        currentTitle = episodeTitles[idx]
        // 清晰度串台修复：旧集档位作废（标签/下标都不沿用），新集档位等 resolve 回填
        variantIndex = nil
        variantsStale = true
        // 切集清旧会话，取流成功再报新集 started；同集重试同样清，
        // 否则新 session 不报 started、旧 session 不报 stopped（R2）
        embyStartedEp = nil
        embyPlaySessionId = nil; embyMediaSourceId = nil
        if let cachedPreload, !cachedPreload.isEmpty {
            currentURL = cachedPreload
            embyPlaySessionId = cachedSession
            embyMediaSourceId = cachedMediaSource
            // 新集无头也要清旧集头：nil 保留旧值会拿旧集 headers 播新集链
            resolvedHeaders = cachedHeaders
            applyResolvedVariants(labels: cachedLabels, urls: cachedURLs, url: cachedPreload)
            reportStartedIfNeeded(ep: idx)
        } else if let resolveEpisodeURL {
            resolvingEpisode = true
            Task { @MainActor in
                defer { if gen == resolveGeneration { resolvingEpisode = false } }
                do {
                    if let r = try await resolveEpisodeURL(idx),
                       epIndex == idx, gen == resolveGeneration {
                        currentURL = r.url
                        embyPlaySessionId = r.playSessionId
                        embyMediaSourceId = r.mediaSourceId
                        embyPlayMethod = r.playMethod ?? embyPlayMethod
                        resolvedHeaders = r.headers // nil 清旧集头，同预载命中路
                        applyResolvedVariants(labels: r.variantLabels, urls: r.variantURLs, url: r.url)
                        reportStartedIfNeeded(ep: idx)
                    } else if epIndex == idx, gen == resolveGeneration {
                        currentURL = nil // R2：失败不残留旧集 URL 冒充新集
                        resolveError = "取流无结果"
                        resolveErrorEp = idx
                    }
                } catch {
                    // 失败诊断常驻，不回退 episodeURLs 同形态 streamURL 再 404
                    guard epIndex == idx, gen == resolveGeneration else { return }
                    currentURL = nil // R2：同上，错误页后不留旧链
                    resolveError = error.localizedDescription
                    resolveErrorEp = idx
                }
            }
        } else if episodeURLs.indices.contains(idx), !episodeURLs[idx].isEmpty {
            currentURL = episodeURLs[idx]
            reportStartedIfNeeded(ep: idx)
        }
    }
}

// MARK: - 播放器（原生 AVPlayer：规矩流直开 / 重封装本地 HLS 呈现）
struct MerlinPlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    let title: String
    // 弹幕状态/面板在宿主 DanmakuController，本页只剩入口回调+信息快照+时钟上报
    var danmakuInfoText: String = "关"
    var onOpenDanmakuPanel: (() -> Void)? = nil
    var onTime: ((Double) -> Void)? = nil
    var onPlayingChange: ((Bool) -> Void)? = nil
    var onRateChange: ((Double) -> Void)? = nil
    // 真实暂停态（timeControlStatus==paused 同步值），与 onPlayingChange
    // 区分：waiting 等数据时 onPlayingChange=false 但并未暂停。
    // Remux 看门狗靠它认手动暂停（P1-播2），waiting 不许抑制看门狗。
    var onPausedChange: ((Bool) -> Void)? = nil
    @Binding var kernel: String
    var progressKey: String = ""
    var onPlaybackFailure: (() -> Void)? = nil
    // Rex 面板数据（选集/清晰度/下一集），无数据时对应按钮不出现
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var isLive = false
    // 重封装真实时长/产出完成态：EVENT 清单时长是产出量，不能拿它判播完/清进度
    var remuxState: (() -> (duration: Double, finished: Bool))? = nil
    // 显性提示（如分离音轨未合流无声），不许静默
    var notice: String? = nil
    // 错误页主出口文案+动作由宿主按实际回退路由下传，不许写死「切 Aether」：
    // 分离音轨切 Aether 会被强制重封装路由顶回（假出口），须切重封装合流；
    // 重封装内层失败须走宿主 onFallback（无声 AV/Aether），文案与动作必须一致。
    // fallbackLabel 传 nil 则只剩「关闭」出口；onErrorFallback 为 nil 时默认切 Aether
    var fallbackLabel: String? = "切 Aether 播放"
    var onErrorFallback: (() -> Void)? = nil
    // 宿主退出动画回调：有则关闭走宿主缩回淡出，无则本页 dismiss
    var onCloseHost: (() -> Void)? = nil
    // 重封装重建/干扰恢复时宿主下传的续播位置（>5 优先于进度记录，BUG-21）
    var resumeAt: Double = 0
    @Environment(\.scenePhase) private var scenePhase
    @State private var skippedIntro = false
    @AppStorage("settings.autoSkip") private var autoSkip = true
    @AppStorage("settings.nextEpisodePreload") private var preloadNext = true
    @State private var skippedOutro = false
    @State private var autoNextFired = false
    @State private var sawMidPlayback = false
    @State private var stallSeconds = 0
    @State private var lastStallCheckTime = -1
    @State private var stallFired = false
    @StateObject private var coordinator = NativePlayerCoordinator()
    @State private var seekHint: String?
    @State private var dragStartTime: Int?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var skipTask: Task<Void, Never>?
    @State private var manualOrientationOverride = false
    @State private var nativeExiting = false
    @State private var showControls = true
    @State private var videoRotation = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var panel: String?
    @State private var episodeRange = -2  // 选集区间，-2 未初始化定位当前集
    @State private var speedOpen = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // 方向由宿主层（全屏 cover / 直连页外层）统一挂：本视图按集 .id
        // 重建，切集消失/出现不得触发方向退出转竖（退修：切集方向宿主层）
        playerContent
            .scaleEffect(nativeExiting ? 0.94 : 1)
            .opacity(nativeExiting ? 0 : 1)
            // 不要灵动岛波纹：清掉 Now Playing 信息，只留画中画小窗
            .task {
                while !Task.isCancelled {
                    if MPNowPlayingInfoCenter.default().nowPlayingInfo != nil {
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
    }

    private var playerContent: some View {
        ZStack {
            GeometryReader { geo in
                NativePlayerLayerView(coordinator: coordinator)
                    .id(url.absoluteString)
                    .frame(width: videoRotation % 180 == 0 ? geo.size.width : geo.size.height,
                           height: videoRotation % 180 == 0 ? geo.size.height : geo.size.width)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            // 手势只挂画面层（与 Aether 页同口径）：旧版挂整个 ZStack，
            // 双击/单击 exclusive 手势与控制层按钮抢点按，点了没反应。
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded {
                if coordinator.isPaused { coordinator.play() } else { coordinator.pause() }
                scheduleHide()
            }.exclusively(before: TapGesture().onEnded {
                if panel != nil { closePanel(); return }
                if showControls { speedOpen = false }
                withAnimation(Theme.Motion.base) { showControls.toggle() }
                if showControls { scheduleHide() } else { hideTask?.cancel() }
            }))
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        // 进度条/底栏区域让行：外层横滑不在底部 150pt 内抢 seek（双 seek/底栏误 seek）
                        if value.startLocation.y > UIScreen.main.bounds.height - 150 { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if abs(dx) > abs(dy) {
                            if isLive { return }
                            if dragStartTime == nil { dragStartTime = coordinator.currentTime }
                            let delta = Int(dx / 10)
                            // 提示落点与 seek 钳制同口径（已产出范围），不提示假落点
                            var target = max(0, (dragStartTime ?? 0) + delta)
                            let end = coordinator.seekableEnd
                            if end > 0 { target = min(target, max(0, Int(end) - 1)) }
                            seekHint = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")"
                        } else if value.startLocation.x < UIScreen.main.bounds.width / 2 {
                            if dragStartTime == nil { dragStartBrightness = UIScreen.main.brightness; dragStartTime = -1 }
                            UIScreen.main.brightness = min(1, max(0, dragStartBrightness - dy / 300))
                            seekHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                        } else {
                            if dragStartTime == nil { dragStartVolume = coordinator.volume; dragStartTime = -1 }
                            coordinator.volume = min(1, max(0, dragStartVolume - Float(dy) / 300))
                            seekHint = "音量 \(Int(coordinator.volume * 100))%"
                        }
                    }
                    .onEnded { value in
                        if value.startLocation.y > UIScreen.main.bounds.height - 150 {
                            dragStartTime = nil
                            return
                        }
                        if abs(value.translation.width) > abs(value.translation.height),
                           let start = dragStartTime, start >= 0 {
                            coordinator.seek(time: TimeInterval(max(0, start + Int(value.translation.width / 10))))
                        }
                        dragStartTime = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
                    }
            )
            // 首帧前加载提示：knownDuration 使 totalTime 起播前就非 0，
            // 旧条件 totalTime==0 致提示消失、黑屏无反馈；改看首帧信号
            if coordinator.errorText == nil && coordinator.currentTime == 0
                && coordinator.naturalSize == .zero {
                // 加载态与 Aether 同文案：直播「直播加载中」、点播菊花
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(isLive ? "直播加载中" : "连接源站 · 缓冲中…")
                        .font(.footnote).foregroundStyle(.white.opacity(0.9))
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if let err = coordinator.errorText {
                // 错误页必须压过控制层：旧版在控制层下层，中央播放键/底栏 pill
                // 压住错误页按钮，点了没反应像 UI 全死。控制层同时隐藏（见下）。
                ZStack {
                    Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 10) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放失败").font(.headline).foregroundStyle(.white)
                    Text(err).font(.footnote).foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    HStack(spacing: 14) {
                        // 重试真重建（同 URL 强制重载+续原位置），不是只清错误文字
                        Button("重试") { coordinator.retryPlayback() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                        if let fallbackLabel {
                            Button(fallbackLabel) {
                                if let onErrorFallback { onErrorFallback() }
                                else { kernel = "aether" }
                            }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Button("关闭") { closePlayer() }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                }
                .zIndex(2)
            }
            if let notice {
                VStack {
                    Text(notice).font(.caption.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 64)
                .allowsHitTesting(false)
            }
            if showControls && coordinator.errorText == nil {
                RexOverlay(coordinator: coordinator,
                           title: title, kernel: $kernel,
                           onClose: { closePlayer() },
                           onFullscreen: { toggleOrientation() },
                           onRotate: { videoRotation = (videoRotation + 90) % 360 },
                           onInteract: { scheduleHide() },
                           onPanel: { kind in
                               // 弹幕面板收宿主一份，与 Aether 页同规格
                               if kind == "danmaku" { onOpenDanmakuPanel?() }
                               else { withAnimation(Theme.Motion.drawer) { panel = kind } }
                           },
                           hasEpisodes: !episodeNames.isEmpty,
                           hasVariants: variantLabels.count > 1,
                           variantLabel: variantLabels.indices.contains(currentVariant)
                               ? variantLabels[currentVariant] : "清晰度",
                           onNext: onNext,
                           isLive: isLive,
                           onSpeedChange: { speedOpen = $0; if !$0 { scheduleHide() } })
                    .buttonStyle(PressableButtonStyle())
            }
            if let panel {
                panelView(panel)
            }
            if let seekHint {
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: seekHint.hasPrefix("亮度") ? "sun.max.fill"
                              : seekHint.hasPrefix("音量") ? "speaker.wave.2.fill" : "forward.fill")
                        Text(seekHint).font(.headline.monospacedDigit())
                    }
                    if let pct = hintPercent(seekHint) {
                        Capsule().fill(.white.opacity(0.3))
                            .frame(width: 120, height: 4)
                            .overlay(alignment: .leading) {
                                Capsule().fill(.white).frame(width: 120 * pct, height: 4)
                            }
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                .foregroundStyle(.white)
                .offset(y: -110)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(Theme.Motion.base, value: showControls)
        .animation(Theme.Motion.drawer, value: panel)
        .animation(Theme.Motion.fast, value: seekHint)
        .onChange(of: coordinator.currentTime) { t in onTime?(Double(t)) }
        .onChange(of: coordinator.rate) { r in onRateChange?(Double(r)) }
        .onChange(of: coordinator.isPaused) { paused in
            onPlayingChange?(!paused)
            onPausedChange?(paused)
        }
        .onChange(of: coordinator.isWaiting) { waiting in
            if waiting { onPlayingChange?(false) }
            else if !coordinator.isPaused { onPlayingChange?(true) }
        }
        .onAppear {
            scheduleHide()
            // P2-8 倍速跨内核统一：默认倍速优先，旧 aether.rate 兜底
            coordinator.rate = Float(UserDefaults.standard.object(forKey: SettingsKey.defaultRate) as? Double
                ?? UserDefaults.standard.object(forKey: "aether.rate") as? Double ?? 1.0)
            coordinator.nowPlayingTitle = title // P2-3 锁屏信息标题
            coordinator.aspectFill = UserDefaults.standard.bool(forKey: SettingsKey.aspectFill)
            coordinator.onFailure = onPlaybackFailure
            // P1-播4：进度身份下传 coordinator。退页进小窗后本视图消失、
            // skipTask 被取消，靠 coordinator 自己的周期观察器落盘。
            coordinator.progressKey = progressKey
            coordinator.progressIsLive = isLive
            let startAt: Double = {
                if !isLive, resumeAt > 5 { return resumeAt }
                guard !isLive, !progressKey.isEmpty,
                      UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true,
                      let dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int],
                      let t = dict[progressKey], t > 5 else { return 0 }
                return Double(t)
            }()
            coordinator.load(url: url, headers: headers, startAt: startAt,
                             bufferSeconds: UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 60,
                             isLive: isLive,
                             knownDuration: remuxState?().duration ?? 0)
            skipTask?.cancel()
            skipTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let cur = coordinator.currentTime
                    let total = coordinator.totalTime
                    if !isLive, !progressKey.isEmpty, cur > 5, cur % 5 == 0,
                       UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                        ProgressStore.save(key: progressKey, seconds: cur)
                    }
                    let remux = remuxState?()
                    // demuxer 时长晚到/重建后变化：同步给 coordinator 刷总时长显示
                    if let remuxDuration = remux?.duration, remuxDuration > 0,
                       coordinator.knownDuration != remuxDuration {
                        coordinator.knownDuration = remuxDuration
                    }
                    let remuxUnfinished = remux != nil && !(remux?.finished ?? true)
                    let effectiveTotal = max(total, Int(remux?.duration ?? 0))
                    // 只按本剧标记自动跳，不用全局默认秒数（用户定版）
                    let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                    let skipIntro = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                    let skipOutro = UserDefaults.standard.integer(forKey: "skipOutro." + showKey)
                    // 跳片头目标未产出时不消费标记：等产出追上再跳，
                    // 旧版 seek 钳边缘+标记已清，片头永远跳不过去
                    if autoSkip && skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro
                        && coordinator.canSeek(to: TimeInterval(skipIntro)) {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if autoSkip && skipOutro > 0 && !skippedOutro && effectiveTotal > 0
                        && !remuxUnfinished && cur >= effectiveTotal - skipOutro {
                        skippedOutro = true
                        coordinator.seek(time: TimeInterval(effectiveTotal))
                    }
                    // 自动下一集：播到片尾触发一次；
                    // 须先真实播过中段，防续播落在片尾/时长误报一进页就跳集；直播 total=0 不触发
                    if total > 30 && cur > 5 && cur < total - 5 { sawMidPlayback = true }
                    // 卡死看门狗：播放中进度不推进触发失败回退（原生档此前只有 item.failed）；
                    // 起播卡在 0 给 30 秒（慢网探测），已起播冻结 15 秒
                    // waiting（贴直播边缘/断流等数据）也算卡死：旧版只认 !isPaused，
                    // AVPlayer waiting 时 isPaused 可能为 true，看门狗永不触发。
                    // 小窗活跃/App 非活跃不判卡死：后台进度信号不可靠，误判切内核会杀
                    // 小窗且重封装后台拉不到流 open_input 失败；期间清零，回前台重新计时。
                    let suppressStall = coordinator.isPictureInPictureActive
                        || coordinator.isInterruptionSuppressed
                        || UIApplication.shared.applicationState != .active
                    if !suppressStall && (!coordinator.isPaused || coordinator.isWaiting) {
                        if cur == lastStallCheckTime { stallSeconds += 1 } else { stallSeconds = 0 }
                        lastStallCheckTime = cur
                        let stallLimit = isLive ? 8 : (cur == 0 ? 30 : 15)
                        if stallSeconds >= stallLimit && !stallFired && coordinator.errorText == nil {
                            stallFired = true
                            coordinator.errorText = "播放卡住"
                            onPlaybackFailure?()
                        }
                    } else {
                        stallSeconds = 0
                        lastStallCheckTime = cur
                    }
                    if sawMidPlayback && !autoNextFired && !remuxUnfinished
                        && effectiveTotal > 30 && cur >= effectiveTotal - 1,
                       let onNext {
                        autoNextFired = true
                        onNext()
                    }
                }
            }
            // 尺寸已就绪（续播/重封装本地流）立刻判方向；未就绪等 onChange，不再 100ms 轮询，
            // 慢源超过旧版 10 秒轮询上限也能转。手动切过不覆盖。
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: coordinator.naturalSize, isLive: isLive)
            }
        }
        .onChange(of: scenePhase) { phase in
            // BUG-21：切后台/锁屏快照，回前台按意图续播原位置（与通知同口径幂等）
            switch phase {
            case .background, .inactive:
                coordinator.handleScenePhaseBackground()
            case .active:
                coordinator.handleScenePhaseActive()
            @unknown default:
                break
            }
        }
        .onChange(of: coordinator.naturalSize) { size in
            if !manualOrientationOverride {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
        }
        .onDisappear {
            skipTask?.cancel(); skipTask = nil
            hideTask?.cancel(); hideTask = nil
            if !isLive, !progressKey.isEmpty,
               UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                let cur = coordinator.currentTime, total = coordinator.totalTime
                let remuxDone = remuxState.map { $0().finished } ?? true
                if remuxDone && total > 0 && cur >= total - 10 { ProgressStore.remove(key: progressKey) }
                else if cur > 5 { ProgressStore.save(key: progressKey, seconds: cur) }
            }
            coordinator.teardown()
            // 方向退出由 playerOrientation 代次守卫统一处理：切集旧视图消失不误转竖屏。
        }
    }

    private func closePanel() {
        withAnimation(Theme.Motion.drawer) { panel = nil }
        scheduleHide()
    }

    // 控制栏自动隐藏（秒数读设置 controlHide，旧版是死开关）
    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            if !Task.isCancelled && panel == nil && !speedOpen && !coordinator.isPaused {
                withAnimation(Theme.Motion.base) { showControls = false }
            }
        }
    }

    // 退出：先停播、转回竖屏，等旋转动画再关页，旧版同帧叠加＝跳一下
    private func closePlayer() {
        manualOrientationOverride = true
        coordinator.pause()
        if let onCloseHost { onCloseHost(); return }
        // 无宿主兜底同口径：先缩回淡出，方向与退页同帧（旧版先转竖
        // 再等 0.4 秒关页＝退出旁路，监工 FAIL）
        guard !nativeExiting else { return }
        withAnimation(Theme.Motion.base) { nativeExiting = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            OrientationResolver.exitPlayer()
            dismiss()
        }
    }

    @ViewBuilder
    private func panelView(_ kind: String) -> some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
                .onTapGesture { closePanel() }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(panelTitle(kind)).font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { closePanel() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        switch kind {
                        case "episodes":
                            EpisodeRangeBar(total: episodeNames.count, current: currentEpisode,
                                            rangeIndex: $episodeRange)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                                ForEach(Array(episodeNames.enumerated())
                                            .filter { EpisodeRange.slice(total: episodeNames.count,
                                                                         rangeIndex: episodeRange)
                                                .contains($0.offset) },
                                        id: \.offset) { idx, name in
                                    Button(name) {
                                        closePanel()
                                        onSelectEpisode?(idx)
                                    }
                                    .font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(idx == currentEpisode
                                                ? AnyShapeStyle(Theme.accent)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    .foregroundStyle(.white)
                                }
                            }
                        case "variants":
                            ForEach(Array(variantLabels.enumerated()), id: \.offset) { idx, label in
                                Button {
                                    closePanel()
                                    onSelectVariant?(idx)
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if idx == currentVariant {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(idx == currentVariant ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "kernel":
                            ForEach([("auto", "自动"), ("aether", "Aether"), ("fsplayer", "FSPlayer"), ("remux", "重封装"), ("avplayer", "AVPlayer")], id: \.0) { value, label in
                                Button {
                                    closePanel()
                                    kernel = value
                                } label: {
                                    HStack {
                                        Text(label).foregroundStyle(.white)
                                        Spacer()
                                        if kernel == value {
                                            Image(systemName: "checkmark").foregroundStyle(.white)
                                        }
                                    }
                                    .padding(12)
                                    .background(kernel == value ? Theme.accent : Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                }
                            }
                        case "skip":
                            let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                            Button("片头（记当前帧）") {
                                UserDefaults.standard.set(coordinator.currentTime, forKey: "skipIntro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Button("片尾（记当前帧）") {
                                let remain = max(0, coordinator.totalTime - coordinator.currentTime)
                                UserDefaults.standard.set(remain, forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            Toggle("自动跳过（关则显示跳过按钮）", isOn: $autoSkip).foregroundStyle(.white)
                            Toggle("下一集预加载", isOn: $preloadNext).foregroundStyle(.white)
                            Text("标记后进度条显示小针；自动跳开直接跳，关则区间内弹跳过按钮。")
                                .font(.caption).foregroundStyle(.white.opacity(0.65))
                            Button("重置") {
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + showKey)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                        case "info":
                            infoPanel
                        default: // tracks
                            TracksPanel(coordinator: coordinator, isRemux: kernel == "remux")
                        }
                    }
                }
            }
            .padding(18)
            .frame(width: min(320, UIScreen.main.bounds.width - 48))
            .frame(maxHeight: .infinity)
            .background(.regularMaterial) // 面板层统一 regular，与弹幕面板同材质
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private func hintPercent(_ hint: String) -> CGFloat? {
        guard hint.hasSuffix("%"),
              let n = Int(hint.filter { $0.isNumber }) else { return nil }
        return min(1, max(0, CGFloat(n) / 100))
    }

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            infoRow("标题", title)
            infoRow("内核", kernel == "auto" ? "自动" : kernel == "aether" ? "Aether" : kernel == "fsplayer" ? "FSPlayer" : kernel == "remux" ? "重封装" : kernel == "avplayer" ? "AVPlayer" : (kernel.isEmpty ? "内核" : kernel))
            if variantLabels.count > 1 {
                infoRow("清晰度", variantLabels.indices.contains(currentVariant) ? variantLabels[currentVariant] : "-")
            }
            if !episodeNames.isEmpty {
                infoRow("选集", "\(currentEpisode + 1) / \(episodeNames.count)")
            }
            infoRow("弹幕", danmakuInfoText)
            infoRow("形态", isLive ? "直播" : "点播")
        }
    }

    private func infoRow(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                .frame(width: 56, alignment: .leading)
            Text(value).font(.subheadline).foregroundStyle(.white)
            Spacer()
        }
        .padding(12)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "danmaku": return "弹幕"
        case "info": return "播放信息"
        case "kernel": return "内核"
        case "skip": return "跳过片头 / 片尾"
        default: return "字幕 / 音轨"
        }
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func toggleOrientation() {
        manualOrientationOverride = true
        OrientationResolver.toggleFullscreen()
    }
}

// 字幕 / 音轨面板（AVMediaSelectionGroup）
struct TracksPanel: View {
    @ObservedObject var coordinator: NativePlayerCoordinator
    // FEAT-06/07 重封装边界：MRDemuxer 只取第一条过门音频、不映射字幕流，
    // 本地清单只有单音轨无字幕轨，面板明说不假装可选（多轨请切 Aether）。
    var isRemux: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            let legible = coordinator.selectionGroup(.legible)?.options ?? []
            if legible.isEmpty {
                Text("无字幕轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Button {
                coordinator.select(option: nil, characteristic: .legible)
            } label: {
                trackRow("关闭字幕", selected: coordinator.selectedOption(.legible) == nil)
            }
            ForEach(Array(legible.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .legible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.legible)?.isEqual(option) == true)
                }
            }
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, 8)
            let audios = coordinator.selectionGroup(.audible)?.options ?? []
            if audios.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            ForEach(Array(audios.enumerated()), id: \.offset) { _, option in
                Button {
                    coordinator.select(option: option, characteristic: .audible)
                } label: {
                    trackRow(option.displayName,
                             selected: coordinator.selectedOption(.audible)?.isEqual(option) == true)
                }
            }
            if isRemux {
                Text("重封装只合流第一条音轨、不带字幕；多音轨/字幕请切 Aether 内核。")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 8)
            }
            // 选中态刷新靠 coordinator.select 里的 objectWillChange,不用透明 Text 撑
        }
    }
    private func trackRow(_ name: String, selected: Bool) -> some View {
        HStack {
            Text(name).foregroundStyle(.white).lineLimit(1)
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.white) }
        }
        .padding(12)
        .background(selected ? Theme.accent : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.m))
    }
}

// 方向单一判据：期望方向（已请求、可能还在旋转动画中）优先，未锁方向时看真实场景方向。
// Aether/原生共用；begin/end 带代次，切集/切内核时旧视图消失不得把新播放页转回竖屏。
enum OrientationResolver {
    private static var generation = 0
    private static var currentGeneration = 0
    private static var desiredLandscape: Bool? = nil
    // 用户手动切过方向后自动旋转不再覆盖（进新播放页重置）
    private(set) static var manualOverride = false
    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
    static var isLandscape: Bool {
        desiredLandscape ?? scene?.interfaceOrientation.isLandscape ?? false
    }
    @discardableResult
    static func beginPlayer(isLive: Bool) -> Int {
        generation += 1
        currentGeneration = generation
        manualOverride = false
        // 直播锁竖屏并立即请求转回；点播解锁靠转手机/全屏按钮/Aether 无尺寸 API 不猜方向。
        // 切集/切内核新视图接管时若此前已横屏，保留横屏请求不转竖再转回
        if !isLive, desiredLandscape == true {
            apply(.landscape)
        } else {
            apply(isLive ? .portrait : .allButUpsideDown, request: isLive)
        }
        return generation
    }
    static func endPlayer(_ token: Int) {
        guard token != 0, token == currentGeneration else { return }
        // 切集 .id 换视图时旧视图可能先消失、新视图后出现：立即 exitPlayer
        // 会先转竖、新页 begin 又不请求方向，横屏切集转竖。延迟 0.4s，
        // 期间新 beginPlayer 递增代次即作废本次退出；真退出播放页照常转竖。
        // 1.2s 盖慢网 resolve/probe 中间态（旧 0.4s 盖不住仍横→竖→横）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard token == currentGeneration else { return }
            exitPlayer()
        }
    }
    static func exitPlayer() {
        generation += 1
        currentGeneration = generation
        manualOverride = false
        apply(.portrait)
    }
    static func toggleFullscreen() {
        manualOverride = true
        apply(isLandscape ? .portrait : .landscape)
    }
    static func autoRotate(videoSize: CGSize) {
        guard !manualOverride, videoSize.width > 0, videoSize.height > 0 else { return }
        apply(videoSize.width > videoSize.height ? .landscape : .portrait)
    }
    // 三路共用入口：直播不转、设置关不转、手动切过不覆盖
    static func autoRotateIfEnabled(videoSize: CGSize, isLive: Bool) {
        guard !isLive,
              UserDefaults.standard.object(forKey: SettingsKey.autoRotate) as? Bool ?? true
        else { return }
        autoRotate(videoSize: videoSize)
    }
    private static func apply(_ mask: UIInterfaceOrientationMask, request: Bool = true) {
        AppDelegate.orientationLock = mask
        desiredLandscape = mask == .landscape ? true : mask == .portrait ? false : nil
        guard request, let scene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct PlayerOrientationModifier: ViewModifier {
    let isLive: Bool
    var enabled = true
    @State private var token = 0
    func body(content: Content) -> some View {
        content
            .onAppear {
                if enabled { token = OrientationResolver.beginPlayer(isLive: isLive) }
            }
            .onChange(of: isLive) { live in
                if enabled { token = OrientationResolver.beginPlayer(isLive: live) }
            }
            .onDisappear {
                if enabled { OrientationResolver.endPlayer(token) }
            }
    }
}

extension View {
    func playerOrientation(isLive: Bool, enabled: Bool = true) -> some View {
        modifier(PlayerOrientationModifier(isLive: isLive, enabled: enabled))
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

// MARK: - 添加猫源（内嵌 Node）
struct AddCatView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @ObservedObject var node = CatNode.shared
    @State private var urlText = CatNode.md5URL
    @State private var showConfig = false
    var body: some View {
        NavigationStack {
            Form {
                Section("猫源脚本 MD5 地址") {
                    TextField("index.js.md5 地址", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("App 内下载脚本并在本机运行（内嵌 Node），不用外部服务。更新脚本后须重启 App 生效。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("状态") {
                    Text(node.status)
                    Button("导入并启动") {
                        Task {
                            await node.importAndStart(md5Address: urlText.trimmingCharacters(in: .whitespacesAndNewlines))
                            if node.running { catBase = CatNode.base }
                        }
                    }
                    .disabled(node.importing)
                    if node.running {
                        Button("配置（网盘/弹幕）") { showConfig = true }
                    }
                }
            }
            .navigationTitle("猫源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showConfig) {
                NavigationStack {
                    CatConfigWebView()
                        .navigationTitle("猫源配置")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showConfig = false }
                            }
                        }
                }
            }
        }
    }
}

struct CatConfigWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        if let url = URL(string: CatNode.base + "/website") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 全局搜索（TMDB + Emby + 猫源各站 + Hamo 模块四路，P1-2）
struct GlobalSearchView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @State private var keyword = ""
    @State private var submittedKeyword = ""
    @State private var searching = false
    @State private var searched = 0
    @State private var totalSources = 0
    @State private var failedSources: [String] = []
    @State private var searchGen = 0
    @State private var searchTask: Task<Void, Never>? = nil
    // 结果按任务下标存，渲染按来源固定顺序，不随完成先后跳动
    @State private var tmdbResults: [TMDBItem] = []
    @State private var embyResults: [(EmbyServer, [EmbyItem])] = []
    @State private var catResults: [(CatSite, [CatItem])] = []
    @State private var results: [(JSModule, [Item])] = []
    private var hasAnyResult: Bool {
        !tmdbResults.isEmpty || !embyResults.isEmpty || !catResults.isEmpty || !results.isEmpty
    }
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if searching {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("已搜 \(searched)/\(totalSources) 个来源")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("取消") { cancelSearch() }.font(.caption.bold())
                            }
                        }
                        if !failedSources.isEmpty && !searching {
                            HStack(spacing: 10) {
                                Text("\(failedSources.count) 个来源失败/超时：\(failedSources.prefix(6).joined(separator: "、"))\(failedSources.count > 6 ? "…" : "")")
                                    .font(.caption).foregroundStyle(.orange)
                                Spacer()
                                Button("重试") { startSearch() }.font(.caption.bold())
                            }
                        }
                        if !tmdbResults.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("TMDB").font(.headline)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                    ForEach(tmdbResults) { item in
                                        NavigationLink { TMDBDetailView(item: item) } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                PosterImage(urlString: item.posterURL)
                                                    .aspectRatio(0.72, contentMode: .fit)
                                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                                                Text(item.year).font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        ForEach(embyResults, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Emby · \(pair.0.name)").font(.headline)
                                ForEach(pair.1) { item in
                                    NavigationLink { EmbyDetailView(server: pair.0, item: item) } label: {
                                        Text(item.Name).foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                        ForEach(catResults, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 10) {
                                Text("猫源 · \(pair.0.name)").font(.headline)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                    ForEach(pair.1) { item in
                                        NavigationLink {
                                            CatDetailView(base: catBase, site: pair.0, item: item)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 6) {
                                                PosterImage(urlString: item.vod_pic, baseURL: catBase)
                                                    .aspectRatio(0.72, contentMode: .fit)
                                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                                Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                            }
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        ForEach(results, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(pair.0.name).font(.headline)
                                    Spacer()
                                    // 全局搜索每模块只拉第一页，更多进模块内搜索分页续拉；
                                    // 带已提交词，改输入框未提交不串词（P1-2）
                                    NavigationLink("更多") {
                                        ModuleHomeView(module: pair.0, initialKeyword: submittedKeyword)
                                    }
                                    .font(.subheadline)
                                }
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], spacing: 14) {
                                    ForEach(pair.1) { item in
                                        NavigationLink { DetailView(module: pair.0, item: item) } label: {
                                            ItemCard(item: item, module: pair.0)
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        if !searching && !hasAnyResult && searched > 0 {
                            Text("没有搜到「\(submittedKeyword)」").foregroundStyle(.secondary)
                        }
                    }.padding(16)
                }
            }
            .navigationTitle("全局搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $keyword, prompt: "搜 TMDB / Emby / 猫源 / 全部模块")
            .onSubmit(of: .search) { startSearch() }
            .onDisappear { cancelSearch() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
    private func cancelSearch() {
        searchGen += 1
        searchTask?.cancel(); searchTask = nil
        searching = false
    }
    private func startSearch() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        searchTask?.cancel()
        searchGen += 1; let gen = searchGen
        submittedKeyword = kw
        guard !kw.isEmpty else {
            searching = false; tmdbResults = []; embyResults = []
            catResults = []; results = []; searched = 0; failedSources = []
            return
        }
        searchTask = Task { await search(kw: kw, gen: gen) }
    }
    private enum Outcome {
        case tmdb([TMDBItem])
        case emby(EmbyServer, [EmbyItem])
        case cat(CatSite, [CatItem])
        case module(JSModule, [Item])
        case failed(String)
    }
    private struct Job {
        let label: String
        let run: @Sendable () async throws -> Outcome
    }
    // 单源超时竞速：超时抛错记失败，不阻塞其余来源（宿主自身 90s 太长）
    private static func withTimeout<T: Sendable>(
        _ seconds: Double, _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw JSError.message("超时")
            }
            guard let first = try await group.next() else { throw JSError.message("超时") }
            group.cancelAll()
            return first
        }
    }
    private func search(kw: String, gen: Int) async {
        searching = true; searched = 0; failedSources = []
        tmdbResults = []; embyResults = []; catResults = []; results = []
        var jobs: [Job] = []
        // TMDB（有 Key 才搜）
        let tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
        if !tmdbKey.isEmpty {
            jobs.append(Job(label: "TMDB") {
                var comps = URLComponents(string: "https://api.themoviedb.org/3/search/multi")!
                comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                                    URLQueryItem(name: "language", value: "zh-CN"),
                                    URLQueryItem(name: "query", value: kw)]
                guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
                let (data, resp) = try await URLSession.shared.data(from: url)
                if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                    throw JSError.message("TMDB HTTP \(http.statusCode)")
                }
                let items = try JSONDecoder().decode(TMDBResponse.self, from: data).results
                    .filter { $0.media_type == "movie" || $0.media_type == "tv" }
                return .tmdb(items)
            })
        }
        for server in embyStore.servers {
            jobs.append(Job(label: "Emby·\(server.name)") {
                .emby(server, try await EmbyClient(server: server).search(kw))
            })
        }
        // 猫源各站：先拉站表（缓存），拉不到记一路失败不拖死其余
        if !catBase.isEmpty {
            let base = catBase
            if let sites = try? await Self.withTimeout(12, { try await CatClient(base: base).sites() }) {
                for site in sites {
                    jobs.append(Job(label: "猫源·\(site.name)") {
                        let r = try await CatClient(base: base)
                            .search(site: site, keyword: kw, page: 1, timeout: 12)
                        return .cat(site, r.list ?? [])
                    })
                }
            } else {
                failedSources.append("猫源站表")
            }
        }
        for module in store.modules {
            jobs.append(Job(label: module.name) {
                let r: ListResult = try await JSModuleHost(module: module).call(
                    "search", params: ["keyword": kw, "page": 1, "extra": [:]])
                return .module(module, r.items)
            })
        }
        guard gen == searchGen, !Task.isCancelled else { return }
        totalSources = jobs.count
        // 并发上限 5 分批，单源超时 12s，结果按任务序稳定回填
        var outcomes: [Int: Outcome] = [:]
        for batchStart in stride(from: 0, to: jobs.count, by: 5) {
            if Task.isCancelled || gen != searchGen { return }
            let batch = Array(jobs.enumerated())[batchStart..<min(batchStart + 5, jobs.count)]
            await withTaskGroup(of: (Int, Outcome).self) { group in
                for (idx, job) in batch {
                    group.addTask {
                        do {
                            return (idx, try await Self.withTimeout(12, job.run))
                        } catch {
                            return (idx, .failed(job.label))
                        }
                    }
                }
                for await (idx, outcome) in group { outcomes[idx] = outcome }
            }
            guard gen == searchGen else { return }
            searched = outcomes.count
            apply(outcomes)
        }
        if gen == searchGen { searching = false }
    }
    private func apply(_ outcomes: [Int: Outcome]) {
        var tmdb: [TMDBItem] = []
        var emby: [(EmbyServer, [EmbyItem])] = []
        var cat: [(CatSite, [CatItem])] = []
        var mods: [(JSModule, [Item])] = []
        var failed = failedSources.filter { $0 == "猫源站表" }
        for idx in outcomes.keys.sorted() {
            switch outcomes[idx]! {
            case .tmdb(let items): tmdb = items
            case .emby(let server, let items): if !items.isEmpty { emby.append((server, items)) }
            case .cat(let site, let items): if !items.isEmpty { cat.append((site, items)) }
            case .module(let module, let items): if !items.isEmpty { mods.append((module, items)) }
            case .failed(let label): failed.append(label)
            }
        }
        tmdbResults = tmdb; embyResults = emby; catResults = cat
        results = mods; failedSources = failed
    }
}

// MARK: - 模块配置（configSchema 表单）
struct ModuleConfigView: View {
    let module: JSModule
    @Environment(\.dismiss) var dismiss
    @State private var values: [String: String] = [:]
    @State private var bools: [String: Bool] = [:]
    private struct Field: Identifiable {
        var key: String; var title: String; var type: String
        var placeholder: String?; var options: [String]
        var defaultValue: String?; var required: Bool
        var id: String { key }
    }
    private var fields: [Field] {
        guard let json = module.configSchemaJSON,
              let arr = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]]
        else { return [] }
        return arr.compactMap { o in
            guard let key = o["key"] as? String else { return nil }
            let opts = (o["options"] as? [Any])?.map { "\($0)" } ?? []
            return Field(key: key, title: (o["title"] as? String) ?? key,
                         type: (o["type"] as? String) ?? "string",
                         placeholder: o["placeholder"] as? String, options: opts,
                         defaultValue: o["default"].flatMap { v -> String? in
                             if let str = v as? String { return str }
                             if let data = try? JSONSerialization.data(withJSONObject: v) {
                                 return String(data: data, encoding: .utf8)
                             }
                             return "\(v)"
                         },
                         required: (o["required"] as? Bool) ?? false)
        }
    }
    /// 逐字段格式校验（P1-11）：旧版 number/json 解析失败静默丢弃、
    /// 保存无条件关闭，用户以为存上了。空值=不写（必填另判）。
    private func fieldError(_ f: Field) -> String? {
        let raw = (values[f.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if f.required, f.type != "boolean", raw.isEmpty {
            return "「\(f.title)」为必填项"
        }
        guard !raw.isEmpty else { return nil }
        switch f.type {
        case "number":
            guard let n = Double(raw), n.isFinite else {
                return "「\(f.title)」须填数字（当前：\(raw)）"
            }
        case "json":
            guard let data = raw.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return "「\(f.title)」不是合法 JSON"
            }
        case "select":
            if !f.options.isEmpty, !f.options.contains(raw) {
                return "「\(f.title)」须从选项中选（当前：\(raw)）"
            }
        case "url":
            guard let u = URL(string: raw), ["http", "https"].contains(u.scheme ?? ""),
                  u.host != nil else {
                return "「\(f.title)」须填 http(s):// 地址"
            }
        default:
            break
        }
        return nil
    }
    private var firstError: String? { fields.lazy.compactMap { fieldError($0) }.first }
    var body: some View {
        NavigationStack {
            Form {
                if fields.isEmpty {
                    Text("该模块没有可配置项").foregroundStyle(.secondary)
                }
                ForEach(fields) { f in
                    Section(f.title) {
                        switch f.type {
                        case "boolean":
                            Toggle(f.title, isOn: Binding(
                                get: { bools[f.key] ?? false },
                                set: { bools[f.key] = $0 }))
                        case "select":
                            Picker(f.title, selection: Binding(
                                get: { values[f.key] ?? f.options.first ?? "" },
                                set: { values[f.key] = $0 })) {
                                ForEach(f.options, id: \.self) { Text($0).tag($0) }
                            }
                        case "secret":
                            SecureField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: { values[f.key] = $0 }))
                        default:
                            TextField(f.placeholder ?? f.title, text: Binding(
                                get: { values[f.key] ?? "" },
                                set: { values[f.key] = $0 }))
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                        if let err = fieldError(f) {
                            Text(err).font(.footnote).foregroundStyle(.red)
                        }
                    }
                }
                if let firstError {
                    Text(firstError).font(.footnote).foregroundStyle(.red)
                }
                Button("保存配置") { if save() { dismiss() } }
                    .disabled(firstError != nil)
            }
            .navigationTitle("\(module.name) 配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { load() }
        }
    }
    private func load() {
        let saved = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
        for f in fields {
            if f.type == "boolean" {
                bools[f.key] = (saved[f.key] as? Bool) ?? (f.defaultValue == "true" || f.defaultValue == "1")
            } else if let v = saved[f.key] {
                if f.type == "json", !(v is String),
                   let data = try? JSONSerialization.data(withJSONObject: v),
                   let str = String(data: data, encoding: .utf8) {
                    values[f.key] = str
                } else {
                    values[f.key] = "\(v)"
                }
            } else if let d = f.defaultValue {
                values[f.key] = d
            }
        }
    }
    /// 校验不过返回 false 不落盘不关闭（双保险，按钮已禁用）。
    @discardableResult
    private func save() -> Bool {
        guard firstError == nil else { return false }
        var out: [String: Any] = [:]
        for f in fields {
            let raw = (values[f.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch f.type {
            case "boolean":
                out[f.key] = bools[f.key] ?? false
            case "number":
                if !raw.isEmpty, let n = Double(raw) { out[f.key] = n }
            case "json":
                if !raw.isEmpty, let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    out[f.key] = obj
                }
            default:
                if !raw.isEmpty { out[f.key] = values[f.key] }
            }
        }
        UserDefaults.standard.set(out, forKey: "moduleConfig.\(module.id)")
        return true
    }
}


struct HomeLayoutView: View {
    static let all = ["电影", "剧集", "动漫", "欧美剧", "热门电影", "热门剧集", "高分电影", "高分剧集",
                      "正在热映", "今日播出", "韩剧", "日剧", "动作电影", "喜剧电影", "爱情电影",
                      "科幻电影", "综艺", "纪录片"]
    @State private var order: [String] = []
    @State private var hidden: Set<String> = []
    var body: some View {
        List {
            ForEach(order, id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { !hidden.contains(name) },
                        set: { on in
                            if on { hidden.remove(name) } else { hidden.insert(name) }
                            UserDefaults.standard.set(Array(hidden), forKey: "home.hiddenSections")
                        }))
                    .labelsHidden()
                }
            }
            .onMove { from, to in
                order.move(fromOffsets: from, toOffset: to)
                UserDefaults.standard.set(order, forKey: "home.sectionOrder")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("首页编排")
        .onAppear {
            let saved = UserDefaults.standard.stringArray(forKey: "home.sectionOrder") ?? []
            order = saved + Self.all.filter { !saved.contains($0) }
            hidden = Set(UserDefaults.standard.stringArray(forKey: "home.hiddenSections") ?? [])
        }
    }
}
