import SwiftUI
import KSPlayer
import WebKit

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
    static let mergeHistory = "settings.mergeHistory"
    static let ffmpegFirst = "settings.ffmpegFirst"
    static let watchlist = "watchlist.v1"
    static let history = "history.v1"
    static let progress = "progress.v1"
}

// MARK: - 根标签栏
struct RootView: View {
    @State private var toast: String?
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
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinToast"))) { note in
            toast = note.object as? String
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { toast = nil }
        }
    }
}

// MARK: - TMDB 首页
struct TMDBItem: Codable, Identifiable, Hashable {
    var id: Int
    var title: String?
    var name: String?
    var poster_path: String?
    var backdrop_path: String?
    var overview: String?
    var vote_average: Double?
    var popularity: Double?
    var release_date: String?
    var first_air_date: String?
    var displayTitle: String { title ?? name ?? "" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var posterURL: String? { poster_path.map { "https://image.tmdb.org/t/p/w500" + $0 } }
}
struct TMDBResponse: Codable { var results: [TMDBItem] }

struct TMDBHomeView: View {
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
    @State private var sections: [(String, [TMDBItem])] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if tmdbKey.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "film.stack").font(.system(size: 52))
                            .foregroundStyle(Theme.gradient)
                        Text("首页需要 TMDB API Key").font(.title3.bold())
                        Text("到「设置」里填入你的 TMDB API Key，\n首页会按电影 / 剧集 / 动漫分区展示热门")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }.padding()
                } else if loading && sections.isEmpty {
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
                            ForEach(sections, id: \.0) { section in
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
                                                            .clipShape(RoundedRectangle(cornerRadius: 12))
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
                        }
                        .padding(.vertical, 16)
                    }
                    .refreshable { await load() }
                }
            }
            .navigationTitle("Merlin 播放器")
            .navigationDestination(for: TMDBItem.self) { item in
                TMDBDetailView(item: item)
            }
            .task(id: tmdbKey) { if !tmdbKey.isEmpty { await load() } }
        }
    }

    // 每个分区必须有自己的 path。旧版只认 3 个名字、其余全落欧美剧，
    // 点进网格一翻页就串台。新增分区时这里必须同步加映射。
    private func sectionPath(_ name: String) -> String {
        switch name {
        case "电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh"
        case "剧集": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh"
        case "动漫": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_genres=16&with_original_language=ja"
        case "欧美剧": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=en"
        case "热门电影": return "movie/popular?"
        case "热门剧集": return "tv/popular?"
        case "高分电影": return "movie/top_rated?"
        case "高分剧集": return "tv/top_rated?"
        case "正在热映": return "movie/now_playing?"
        case "今日播出": return "tv/airing_today?"
        case "韩剧": return "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ko"
        case "日剧": return "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_original_language=ja"
        case "动作电影": return "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=28"
        case "喜剧电影": return "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=35"
        case "爱情电影": return "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=10749"
        case "科幻电影": return "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=878"
        case "综艺": return "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10&with_genres=10764&with_original_language=zh"
        case "纪录片": return "discover/movie?sort_by=primary_release_date.desc&vote_count.gte=10&with_genres=99"
        default: return "discover/tv?sort_by=first_air_date.desc&vote_count.gte=10"
        }
    }

    private func fetch(_ path: String) async throws -> [TMDBItem] {
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + path)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: tmdbKey),
            URLQueryItem(name: "language", value: "zh-CN")]
        guard let url = comps.url else { throw JSError.message("TMDB 地址无效") }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw JSError.message("TMDB 请求失败 HTTP \(http.statusCode)，检查 Key")
        }
        return try JSONDecoder().decode(TMDBResponse.self, from: data).results
    }

    private func load() async {
        loading = true; error = nil
        do {
            async let movies = fetch("discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh")
            async let tv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh")
            async let anime = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_genres=16&with_original_language=ja")
            async let usTv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=en")
            let m = try await movies
            var result: [(String, [TMDBItem])] = [("电影", m), ("剧集", (try? await tv) ?? []),
                        ("动漫", (try? await anime) ?? []), ("欧美剧", (try? await usTv) ?? [])]
            let extra: [(String, String)] = [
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
            await withTaskGroup(of: (String, [TMDBItem]).self) { group in
                for (name, path) in extra {
                    group.addTask { (name, (try? await self.fetch(path)) ?? []) }
                }
                var collected: [String: [TMDBItem]] = [:]
                for await (name, items) in group { collected[name] = items }
                for (name, _) in extra {
                    if let items = collected[name], !items.isEmpty { result.append((name, items)) }
                }
            }
            sections = result.filter { !$0.1.isEmpty }
        } catch { self.error = error.localizedDescription }
        loading = false
    }
}

struct TMDBGridView: View {
    let title: String
    let initial: [TMDBItem]
    let path: String
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
    @State private var items: [TMDBItem] = []
    @State private var page = 1
    @State private var loading = false
    @State private var year = 0
    @State private var genre = 0
    private let genres: [(String, Int)] = [("全部",0),("动作",28),("喜剧",35),("爱情",10749),("科幻",878),("悬疑",9648),("恐怖",27),("剧情",18),("动画",16),("犯罪",80),("战争",10752)]
    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([0,2026,2025,2024,2023,2022,2021,2020,2019,2018], id: \.self) { y in
                        Button(y == 0 ? "全部年份" : "\(y)") { year = y; Task { await reload() } }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(year == y ? Theme.accent : Theme.card, in: Capsule())
                            .foregroundStyle(year == y ? .white : .primary)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(genres, id: \.1) { g in
                        Button(g.0) { genre = g.1; Task { await reload() } }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(genre == g.1 ? Theme.accent : Theme.card, in: Capsule())
                            .foregroundStyle(genre == g.1 ? .white : .primary)
                    }
                }.padding(.horizontal, 16).padding(.bottom, 8)
            }
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 16) {
                ForEach(items) { item in
                    NavigationLink { TMDBDetailView(item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: item.posterURL)
                                .aspectRatio(0.72, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                            Text(item.year).font(.caption2).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                    .onAppear { if item.id == items.last?.id { Task { await loadMore() } } }
                }
            }.padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { if items.isEmpty { items = initial } }
        }
    }
    private func reload() async {
        page = 0; items = []
        await loadMore()
    }
    private func loadMore() async {
        guard !loading else { return }
        loading = true; page += 1
        var fullPath = path
        if year > 0 {
            fullPath += path.contains("movie") ? "&primary_release_year=\(year)" : "&first_air_date_year=\(year)"
        }
        if genre > 0 {
            // 分区 path 里可能已有 with_genres，先剥掉再拼，避免重复参数
            if let r = fullPath.range(of: "&with_genres=") {
                let tail = fullPath[r.upperBound...]
                let rest = tail.firstIndex(of: "&").map { String(tail[$0...]) } ?? ""
                fullPath = String(fullPath[..<r.lowerBound]) + rest
            }
            fullPath += "&with_genres=\(genre)"
        }
        var comps = URLComponents(string: "https://api.themoviedb.org/3/" + fullPath)!
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "api_key", value: tmdbKey),
            URLQueryItem(name: "language", value: "zh-CN"),
            URLQueryItem(name: "page", value: String(page))]
        if let url = comps.url, let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(TMDBResponse.self, from: data) {
            items += decoded.results.filter { r in !items.contains { $0.id == r.id } }
        }
        loading = false
    }
}

struct TMDBDetailView: View {
    let item: TMDBItem
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject var watchlist = WatchlistStore.shared
    @State private var matches: [(JSModule, DetailResult)] = []
    @State private var embyMatches: [(EmbyServer, EmbyItem)] = []
    @State private var matching = false
    @State private var searchedModules = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ZStack(alignment: .bottom) {
                    Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                        .overlay {
                            PosterImage(urlString: item.backdrop_path.map { "https://image.tmdb.org/t/p/w1280" + $0 } ?? item.posterURL)
                        }
                        .clipped()
                    LinearGradient(colors: [.clear, Theme.bg.opacity(0.55), Theme.bg],
                                   startPoint: .top, endPoint: .bottom)
                    VStack(spacing: 10) {
                        Text(item.displayTitle).font(.title2.bold())
                            .multilineTextAlignment(.center).lineLimit(3)
                            .padding(.horizontal, 28)
                        Text(metaLine).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 8)
                }
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        if let first = matches.first,
                           let source = first.1.sources.first,
                           let ep = source.episodes.first {
                            NavigationLink {
                                PlayerPage(module: first.0, detail: first.1, source: source, episode: ep)
                            } label: {
                                Label("播放", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.black, in: RoundedRectangle(cornerRadius: 18))
                                    .foregroundStyle(.white)
                            }
                        } else {
                            Label(matching ? "匹配资源中…" : "暂无资源", systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                                .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: 18))
                                .foregroundStyle(.white)
                        }
                        Button { watchlist.toggleItem(item) } label: {
                            Image(systemName: watchlist.contains(item.displayTitle) ? "bookmark.fill" : "bookmark")
                                .font(.title3)
                                .frame(width: 58, height: 54)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                    }
                    if let overview = item.overview, !overview.isEmpty {
                        Text(overview).font(.subheadline)
                    }
                    HStack {
                        Text("资源").font(.title3.bold())
                        if matching { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("已搜 \(searchedModules)/\(store.modules.count) 个模块")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if store.modules.isEmpty {
                        Text("媒体库还没有模块，先去添加").font(.subheadline).foregroundStyle(.secondary)
                    } else if matches.isEmpty && !matching {
                        Text("没有模块匹配到《\(item.displayTitle)》")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(embyMatches, id: \.1.Id) { em in
                        NavigationLink {
                            EmbyDetailView(server: em.0, item: em.1)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "server.rack").foregroundStyle(Theme.accent)
                                Text("Emby · \(em.0.name)").font(.headline)
                                Text(em.1.Name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            .padding(16)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(matches, id: \.0.id) { match in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                Image(systemName: "puzzlepiece.extension.fill")
                                    .foregroundStyle(Theme.accent)
                                Text(match.0.name).font(.headline)
                                Text(match.1.title).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            ForEach(match.1.sources) { source in
                                VStack(alignment: .leading, spacing: 10) {
                                    if match.1.sources.count > 1 {
                                        Text(source.name).font(.subheadline.bold())
                                            .foregroundStyle(.secondary)
                                    }
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)],
                                              spacing: 10) {
                                        ForEach(source.episodes) { ep in
                                            NavigationLink {
                                                PlayerPage(module: match.0, detail: match.1,
                                                           source: source, episode: ep)
                                            } label: {
                                                Text(ep.name).font(.subheadline).lineLimit(1)
                                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                                                    .shadow(color: .black.opacity(0.05), radius: 4, y: 2)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(16)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
                        .shadow(color: .black.opacity(0.05), radius: 6, y: 2)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .ignoresSafeArea(edges: .top)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { await matchModules(); await matchEmby() }
    }

    private func matchEmby() async {
        guard embyMatches.isEmpty else { return }
        for server in embyStore.servers {
            if let items = try? await EmbyClient(server: server).search(item.displayTitle) {
                // 只留标题对得上的，避免无关条目也列为资源
                for it in items where normalize(it.Name) == normalize(item.displayTitle)
                    || normalize(it.Name).hasPrefix(normalize(item.displayTitle)) {
                    embyMatches.append((server, it))
                }
            }
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if !item.year.isEmpty { parts.append(item.year) }
        if let v = item.vote_average, v > 0 { parts.append(String(format: "★ %.1f", v)) }
        return parts.joined(separator: " · ")
    }

    private func normalize(_ t: String) -> String {
        t.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "：", with: ":")
    }

    private func matchModules() async {
        guard !store.modules.isEmpty, matches.isEmpty else { return }
        matching = true
        let title = item.displayTitle
        let year = item.year
        await withTaskGroup(of: (JSModule, DetailResult)?.self) { group in
            for module in store.modules {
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
                        return (module, detail)
                    }
                    return nil
                }
            }
            for await result in group {
                searchedModules += 1
                if let result { matches.append(result) }
            }
        }
        matching = false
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
            items = decoded
        }
        if let data = UserDefaults.standard.data(forKey: "watchlist.module.v1"),
           let decoded = try? JSONDecoder().decode([ModuleEntry].self, from: data) {
            moduleEntries = decoded
        }
    }
    func contains(_ t: String) -> Bool { titles.contains(t) || items.contains { $0.displayTitle == t } }
    func toggle(_ t: String) {
        if titles.contains(t) { titles.removeAll { $0 == t } } else { titles.insert(t, at: 0) }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func toggleItem(_ item: TMDBItem) {
        if items.contains(where: { $0.id == item.id }) {
            items.removeAll { $0.id == item.id }
        } else {
            items.insert(item, at: 0)
        }
        titles.removeAll { $0 == item.displayTitle }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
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
        titles.removeAll { $0 == item.title }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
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
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "watchlist.items.v1")
        }
    }
}

struct WatchlistView: View {
    @ObservedObject var watchlist = WatchlistStore.shared
    @EnvironmentObject var store: ModuleStore
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if watchlist.titles.isEmpty && watchlist.items.isEmpty && watchlist.moduleEntries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 44))
                            .foregroundStyle(Theme.gradient)
                        Text("待看是空的").font(.title3.bold())
                        Text("在首页详情里点「加入待看」").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    List {
                        ForEach(watchlist.items) { item in
                            NavigationLink { TMDBDetailView(item: item) } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: item.posterURL)
                                        .frame(width: 44, height: 62)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.displayTitle).font(.headline).lineLimit(2)
                                        Text(item.year).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.removeItems(at: $0) }
                        ForEach(watchlist.moduleEntries) { entry in
                            if let module = store.modules.first(where: { $0.id == entry.moduleId }) {
                                NavigationLink { DetailView(module: module, item: entry.item) } label: {
                                    HStack(spacing: 12) {
                                        PosterImage(urlString: entry.item.poster, module: module)
                                            .frame(width: 44, height: 62)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(entry.item.title).font(.headline).lineLimit(2)
                                            Text(module.name).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .listRowBackground(Color.clear)
                            } else {
                                Text(entry.item.title).listRowBackground(Color.clear)
                            }
                        }
                        .onDelete { watchlist.removeModuleEntries(at: $0) }
                        ForEach(watchlist.titles, id: \.self) { t in
                            Text(t).listRowBackground(Color.clear)
                        }
                        .onDelete { watchlist.remove(at: $0) }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("待看")
        }
    }
}

// MARK: - 设置
struct SettingsView: View {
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
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKey.defaultRate) private var defaultRate = 1.0
    @AppStorage(SettingsKey.aspectFill) private var aspectFill = false
    @AppStorage(SettingsKey.rememberProgress) private var rememberProgress = true
    @AppStorage(SettingsKey.autoRotate) private var autoRotate = true
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 30.0
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage(SettingsKey.ffmpegFirst) private var ffmpegFirst = true
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("skipIntro") private var skipIntro = 0
    @AppStorage("skipOutro") private var skipOutro = 0
    @AppStorage("preloadCurrent") private var preloadCurrent = true
    @AppStorage("preloadNext") private var preloadNext = true
    @AppStorage("packetMB") private var packetMB = 64
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("seekSeconds") private var seekSeconds = 15
    @AppStorage("controlHide") private var controlHide = 5

    var body: some View {
        NavigationStack {
            Form {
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
                    Toggle("记忆播放进度", isOn: $rememberProgress)
                    Toggle("播放时自动旋转屏幕", isOn: $autoRotate)
                    HStack {
                        Text("播放缓冲")
                        Spacer()
                        Text("\(Int(bufferSeconds)) 秒").foregroundStyle(.secondary)
                    }
                    Slider(value: $bufferSeconds, in: 5...120, step: 5)
                }
                Section {
                    Toggle("FFmpeg 内核优先", isOn: $ffmpegFirst)
                } footer: {
                    Text("默认 FFmpeg 优先；识别到杜比标记切 AVPlayer 原生解。模块自报内核时以模块为准。")
                }
                Section("后台播放") {
                    Toggle("弹幕", isOn: $danmakuOn)
                    Stepper("跳过片头 \(skipIntro) 秒", value: $skipIntro, in: 0...300, step: 5)
                    Stepper("跳过片尾 \(skipOutro) 秒", value: $skipOutro, in: 0...300, step: 5)
                    Toggle("预加载当前集", isOn: $preloadCurrent)
                    Toggle("短剧下一集预加载", isOn: $preloadNext)
                    Stepper("数据包内存上限 \(packetMB) MiB", value: $packetMB, in: 16...256, step: 16)
                    Toggle("显示快捷按钮", isOn: $showShortcuts)
                    Stepper("快进/快退 \(seekSeconds) 秒", value: $seekSeconds, in: 5...60, step: 5)
                    Stepper("控制栏自动隐藏 \(controlHide) 秒", value: $controlHide, in: 2...15)
                    Toggle("自动画中画", isOn: $autoPiP)
                }
                Section("缓存") {
                    Button(role: .destructive) {
                        PosterImage.clearCaches()
                        PreloadCache.clearAll()
                        URLCache.shared.removeAllCachedResponses()
                        NotificationCenter.default.post(name: Notification.Name("MerlinToast"),
                                                        object: "缓存已清理")
                    } label: {
                        Label("清理图片与预加载缓存", systemImage: "trash")
                    }
                }
                Section("TMDB") {
                    TextField("TMDB API Key", text: $tmdbKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("网盘") {
                    NavigationLink("网盘账号（夸克/百度/115）") { NetdiskView() }
                }
                Section("关于") {
                    HStack { Text("版本"); Spacer(); Text("1.1.5").foregroundStyle(.secondary) }
                    HStack { Text("内核"); Spacer(); Text("KSPlayer GPLv3（2026-11-25）").foregroundStyle(.secondary) }
                }
                Section("鸣谢") {
                    creditRow("KSPlayer", "播放内核（GPLv3 分支）", "github.com/kingslay/KSPlayer")
                    creditRow("FFmpegKit", "FFmpeg 解码库", "github.com/kingslay/FFmpegKit")
                    creditRow("FFmpeg", "音视频编解码", "ffmpeg.org")
                    creditRow("Hamo", "JS 模块协议参考（apiVersion 3）", nil)
                    creditRow("TMDB", "影视元数据", "themoviedb.org")
                    creditRow("Emby", "媒体服务器接口", "emby.media")
                    Text("本应用为个人自用工具，模块与媒体内容由用户自行添加。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设置")
        }
    }
}

// MARK: - Emby 视图
struct EmbyCard: View {
    let server: EmbyServer
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [Color(red: 0.2, green: 0.75, blue: 0.45),
                                                  Color(red: 0.1, green: 0.5, blue: 0.85)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(height: 72)
                Image(systemName: "server.rack").font(.title).foregroundStyle(.white.opacity(0.95))
            }
            Text(server.name).font(.headline).lineLimit(1)
            Text("Emby · \(server.username)").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.08)))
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
    private var client: EmbyClient { EmbyClient(server: server) }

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
                        ForEach(sections, id: \.0.Id) { section in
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
                                            NavigationLink(value: item) {
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Color.clear.aspectRatio(0.72, contentMode: .fit)
                                                        .frame(width: 118)
                                                        .overlay { PosterImage(urlString: client.imageURL(item: item)) }
                                                        .clipShape(RoundedRectangle(cornerRadius: 12))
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
        .navigationDestination(for: EmbyItem.self) { item in
            EmbyDetailView(server: server, item: item)
        }
        .task { if sections.isEmpty { await load() } }
    }

    private func load() async {
        loading = true; error = nil
        do {
            var result: [(EmbyItem, [EmbyItem])] = []
            if let resume = try? await client.resume(), !resume.isEmpty {
                result.append((EmbyItem(Id: "__resume", Name: "继续观看", type: "Section"), resume))
            }
            if let latest = try? await client.latest(), !latest.isEmpty {
                result.append((EmbyItem(Id: "__latest", Name: "最新添加", type: "Section"), latest))
            }
            if let favs = try? await client.favorites(), !favs.isEmpty {
                result.append((EmbyItem(Id: "__fav", Name: "收藏", type: "Section"), favs))
            }
            let views = try await client.views()
            for view in views {
                let items = (try? await client.items(parentId: view.Id, limit: 30)) ?? []
                if !items.isEmpty { result.append((view, items)) }
            }
            sections = result
            if result.isEmpty { error = "没有找到媒体" }
        } catch { self.error = error.localizedDescription }
        loading = false
    }
}

struct EmbyGridView: View {
    let server: EmbyServer
    let section: EmbyItem
    let initial: [EmbyItem]
    @State private var items: [EmbyItem] = []
    @State private var page = 0
    @State private var loading = false
    private var client: EmbyClient { EmbyClient(server: server) }
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 16) {
                ForEach(items) { item in
                    NavigationLink { EmbyDetailView(server: server, item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(urlString: client.imageURL(item: item))
                                .aspectRatio(0.72, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Text(item.Name).font(.footnote.weight(.medium)).lineLimit(2)
                            if let y = item.ProductionYear {
                                Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .onAppear { if item.id == items.last?.id { Task { await loadMore() } } }
                }
            }
            .padding(16)
            if loading { ProgressView().padding(.bottom, 20) }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(section.Name)
        .navigationBarTitleDisplayMode(.inline)
        .task { if items.isEmpty { items = initial } }
    }
    private func loadMore() async {
        guard !loading, !section.Id.hasPrefix("__") else { return }
        loading = true
        page += 1
        let more = (try? await client.items(parentId: section.Id, startIndex: page * 60, limit: 60)) ?? []
        items += more.filter { m in !items.contains { $0.Id == m.Id } }
        loading = false
    }
}

struct EmbyDetailView: View {
    let server: EmbyServer
    let item: EmbyItem
    @State private var episodes: [EmbyItem] = []
    @State private var loading = false
    private var client: EmbyClient { EmbyClient(server: server) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { PosterImage(urlString: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item)) }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Text(item.Name).font(.title2.bold())
                if let y = item.ProductionYear {
                    Text(String(y)).foregroundStyle(.secondary)
                }
                if let overview = item.Overview, !overview.isEmpty {
                    Text(overview).font(.subheadline).foregroundStyle(.secondary)
                }
                if item.type == "Series" || item.type == "Episode" {
                    if loading { ProgressView() }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                        ForEach(episodes) { ep in
                            NavigationLink {
                                DirectPlayerPage(title: "\(item.Name) · \(ep.Name)",
                                                 urlString: client.streamURL(itemId: ep.Id),
                                                 episodeTitles: episodes.map { "\(item.Name) · \($0.Name)" },
                                                 episodeURLs: episodes.map { client.streamURL(itemId: $0.Id) },
                                                 startEpisode: episodes.firstIndex(of: ep) ?? 0)
                            } label: {
                                Text(episodeLabel(ep)).font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    NavigationLink {
                        DirectPlayerPage(title: item.Name, urlString: client.streamURL(itemId: item.Id))
                    } label: {
                        Label("播放", systemImage: "play.fill")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(Theme.gradient, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(16)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(item.Name)
        .navigationBarTitleDisplayMode(.inline)
        .edgeSwipeBack()
        .task { await loadEpisodes() }
    }

    private func episodeLabel(_ ep: EmbyItem) -> String {
        if let s = ep.ParentIndexNumber, let e = ep.IndexNumber { return "S\(s)E\(e)" }
        return ep.Name
    }

    private func loadEpisodes() async {
        let seriesId = item.type == "Episode" ? item.SeriesId : item.Id
        guard let seriesId else { return }
        loading = true
        if let seasons = try? await client.seasons(seriesId: seriesId) {
            var all: [EmbyItem] = []
            for season in seasons {
                all += (try? await client.episodes(seriesId: seriesId, seasonId: season.Id)) ?? []
            }
            episodes = all
        }
        loading = false
    }
}

// MARK: - 直连播放页（Emby 等）
struct DirectPlayerPage: View {
    @State private var kernel = "auto"
    let title: String
    let urlString: String
    // 选集/清晰度/下一集（Emby 集列表、猫源集列表传入；无数据不显示对应按钮）
    var episodeTitles: [String] = []
    var episodeURLs: [String] = []
    var startEpisode: Int = 0
    var resolveEpisodeURL: ((Int) async -> String?)? = nil
    var variantLabels: [String] = []
    var variantURLs: [String] = []
    @State private var epIndex: Int? = nil
    @State private var variantIndex = 0
    @State private var currentURL: String? = nil
    @State private var currentTitle: String? = nil
    private var activeURL: String { currentURL ?? urlString }
    private var activeTitle: String { currentTitle ?? title }
    private var curEp: Int { epIndex ?? startEpisode }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url = URL(string: activeURL) {
                MerlinPlayerView(url: url,
                                 options: PlayerOptions.make(kernel: kernel, headers: [:], urlString: activeURL),
                                 title: activeTitle, kernel: $kernel,
                                 episodeNames: episodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: variantLabels,
                                 currentVariant: variantIndex,
                                 onSelectVariant: variantURLs.count > 1 ? { idx in
                                     variantIndex = idx
                                     if variantURLs.indices.contains(idx) { currentURL = variantURLs[idx] }
                                 } : nil,
                                 onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil)
                    .id(activeURL + kernel)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum PlayerOptions {
    // 杜比标记识别：地址/模块自报里带杜比视界/全景声标记才切 AVPlayer 原生解，
    // 其余默认 FFmpeg 优先（用户定版）。识别不到标记时不猜。
    static func looksDolby(_ s: String?) -> Bool {
        guard let s = s?.lowercased() else { return false }
        return ["dolby", "dovi", "dvhe", "dvh1", "atmos", "eac3", "ec-3", "杜比"]
            .contains { s.contains($0) }
    }

    static func make(kernel: String, headers: [String: String],
                     resolvedKernel: String? = nil, urlString: String? = nil) -> KSOptions {
        let options = KSOptions()
        // isSecondOpen=秒开：音频轨够 2 帧就出声、视频没跟上＝首帧冻住有声，关掉。
        options.isSecondOpen = false
        let buffer = UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 30
        options.maxBufferDuration = buffer
        options.preferredForwardBufferDuration = 2
        options.isAccurateSeek = true
        options.isSeekedAutoPlay = true
        options.hardwareDecode = true
        options.asynchronousDecompression = false
        // nobuffer/codecLowDelay 只适合直播，点播开着伤缓冲与 seek
        let lower = urlString?.lowercased() ?? ""
        let isLive = lower.contains(".flv") || lower.contains("/live/") || lower.contains("live=1")
        options.nobuffer = isLive
        options.codecLowDelay = isLive
        options.probesize = 1_000_000
        options.maxAnalyzeDuration = 2_000_000
        options.formatContextOptions["probesize"] = "1000000"
        options.formatContextOptions["analyzeduration"] = "2000000"
        options.decoderOptions["threads"] = "auto"
        options.canStartPictureInPictureAutomaticallyFromInline =
            UserDefaults.standard.object(forKey: SettingsKey.autoPiP) as? Bool ?? true
        if !headers.isEmpty { options.appendHeader(headers) }
        let ffmpegFirst = UserDefaults.standard.object(forKey: SettingsKey.ffmpegFirst) as? Bool ?? true
        let effective: String
        if kernel != "auto" {
            effective = kernel
        } else if looksDolby(urlString) || looksDolby(resolvedKernel) {
            effective = "avplayer"
        } else if let resolvedKernel, !resolvedKernel.isEmpty {
            effective = resolvedKernel
        } else {
            effective = ffmpegFirst ? "ffmpeg" : "avplayer"
        }
        if effective == "ffmpeg" {
            KSOptions.firstPlayerType = KSMEPlayer.self
            KSOptions.secondPlayerType = KSAVPlayer.self
        } else {
            KSOptions.firstPlayerType = KSAVPlayer.self
            KSOptions.secondPlayerType = KSMEPlayer.self
        }
        return options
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
                  function push(u){ try{ if(u && /\\.(m3u8|mp4|flv|mpd)(\\?|$)/i.test(u)) window.__found.push(String(u)); }catch(e){} }
                  var of = window.fetch;
                  window.fetch = function(){ try{ push(arguments[0] && arguments[0].url || arguments[0]); }catch(e){} return of.apply(this, arguments); };
                  var oo = XMLHttpRequest.prototype.open;
                  XMLHttpRequest.prototype.open = function(m, u){ push(u); return oo.apply(this, arguments); };
                  setInterval(function(){
                    document.querySelectorAll('video,source').forEach(function(v){ push(v.src || v.currentSrc); });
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
                    self.webView?.evaluateJavaScript("window.__found && window.__found[0] || ''") { value, _ in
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


@MainActor enum PlayerSettings {
    private static var restoredKeys = Set<String>()
    static func apply(coordinator: KSVideoPlayer.Coordinator, progressKey: String, isDisappear: Bool) {
        let defaults = UserDefaults.standard
        if isDisappear {
            if defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                let t = coordinator.timemodel.currentTime
                if t > 5 {
                    var dict = defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                    dict[progressKey] = t
                    defaults.set(dict, forKey: SettingsKey.progress)
                }
            }
            restoredKeys.remove(progressKey)
            return
        }
        let rate = defaults.object(forKey: SettingsKey.defaultRate) as? Double ?? 1.0
        coordinator.playbackRate = Float(rate)
        coordinator.isScaleAspectFill = defaults.bool(forKey: SettingsKey.aspectFill)
        if defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true,
           !restoredKeys.contains(progressKey),
           let dict = defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int],
           let t = dict[progressKey], t > 5 {
            restoredKeys.insert(progressKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                coordinator.seek(time: TimeInterval(t))
            }
        }
    }
}
extension DirectPlayerPage {
    func selectEpisode(_ idx: Int) {
        guard episodeTitles.indices.contains(idx) else { return }
        epIndex = idx
        currentTitle = episodeTitles[idx]
        variantIndex = 0
        if episodeURLs.indices.contains(idx), !episodeURLs[idx].isEmpty {
            currentURL = episodeURLs[idx]
        } else if let resolveEpisodeURL {
            Task { @MainActor in
                if let u = await resolveEpisodeURL(idx), epIndex == idx { currentURL = u }
            }
        }
    }
}

// MARK: - 播放器（KSPlayer GPLv3 源码分支，含官方 KSVideoPlayerView）
struct MerlinPlayerView: View {
    let url: URL
    let options: KSOptions
    let title: String
    var danmakuURL: String? = nil
    @Binding var kernel: String
    var liftCycleBlock: ((KSVideoPlayer.Coordinator, Bool) -> Void)? = nil
    // Rex 面板数据（选集/清晰度/下一集），无数据时对应按钮不出现
    var episodeNames: [String] = []
    var currentEpisode: Int = 0
    var onSelectEpisode: ((Int) -> Void)? = nil
    var variantLabels: [String] = []
    var currentVariant: Int = 0
    var onSelectVariant: ((Int) -> Void)? = nil
    var onNext: (() -> Void)? = nil
    @State private var danmakuItems: [DanmakuItem] = []
    @State private var skippedIntro = false
    @State private var skippedOutro = false
    @StateObject private var coordinator = KSVideoPlayer.Coordinator()
    @State private var seekHint: String?
    @State private var dragStartTime: Int?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var isLandscape = false
    @State private var skipTask: Task<Void, Never>?
    @State private var userExitedLandscape = false
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var panel: String?
    @State private var danmakuImportText = ""
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("danmakuSize") private var danmakuSize = 15.0
    @AppStorage("danmakuOpacity") private var danmakuOpacity = 1.0
    @AppStorage("danmakuFilter") private var danmakuFilter = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        playerContent
    }

    private var playerContent: some View {
        ZStack {
            KSVideoPlayer(coordinator: coordinator, url: url, options: options)
                .id(url.absoluteString)
            if !danmakuItems.isEmpty && danmakuOn {
                DanmakuLive(items: filteredDanmaku, timemodel: coordinator.timemodel,
                            fontSize: danmakuSize, opacity: danmakuOpacity)
            }
            if showControls {
                RexOverlay(coordinator: coordinator, timemodel: coordinator.timemodel,
                           title: title, kernel: $kernel,
                           onClose: { closePlayer() },
                           onFullscreen: { toggleOrientation() },
                           onInteract: { scheduleHide() },
                           onPanel: { panel = $0 },
                           hasEpisodes: !episodeNames.isEmpty,
                           hasVariants: variantLabels.count > 1,
                           variantLabel: variantLabels.indices.contains(currentVariant)
                               ? variantLabels[currentVariant] : "清晰度",
                           onNext: onNext)
                    .transition(.opacity)
            }
            if let panel {
                panelView(panel)
            }
            if let seekHint {
                Text(seekHint)
                    .font(.headline.monospacedDigit())
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showControls)
        .onTapGesture {
            if panel != nil { closePanel(); return }
            withAnimation { showControls.toggle() }
            if showControls { scheduleHide() } else { hideTask?.cancel() }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    if abs(dx) > abs(dy) {
                        if dragStartTime == nil { dragStartTime = coordinator.timemodel.currentTime }
                        let delta = Int(dx / 10)
                        let target = max(0, (dragStartTime ?? 0) + delta)
                        seekHint = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(fmt(coordinator.timemodel.totalTime))"
                    } else if value.startLocation.x < UIScreen.main.bounds.width / 2 {
                        if dragStartTime == nil { dragStartBrightness = UIScreen.main.brightness; dragStartTime = -1 }
                        UIScreen.main.brightness = min(1, max(0, dragStartBrightness - dy / 300))
                        seekHint = "亮度 \(Int(UIScreen.main.brightness * 100))%"
                    } else {
                        if dragStartTime == nil { dragStartVolume = coordinator.playbackVolume; dragStartTime = -1 }
                        coordinator.playbackVolume = min(1, max(0, dragStartVolume - Float(dy) / 300))
                        seekHint = "音量 \(Int(coordinator.playbackVolume * 100))%"
                    }
                }
                .onEnded { value in
                    if abs(value.translation.width) > abs(value.translation.height),
                       let start = dragStartTime, start >= 0 {
                        coordinator.seek(time: TimeInterval(max(0, start + Int(value.translation.width / 10))))
                    }
                    dragStartTime = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { seekHint = nil }
                }
        )
        .onAppear {
            scheduleHide()
            liftCycleBlock?(coordinator, false)
            Task {
                for _ in 0..<10 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if coordinator.state == .paused || coordinator.state == .readyToPlay {
                        coordinator.playerLayer?.play()
                    } else { break }
                }
            }
            if let danmakuURL {
                Task { danmakuItems = await DanmakuLoader.load(urlString: danmakuURL) }
            }
            skipTask?.cancel()
            skipTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let cur = coordinator.timemodel.currentTime
                    let total = coordinator.timemodel.totalTime
                    let skipIntro = UserDefaults.standard.integer(forKey: "skipIntro")
                    let skipOutro = UserDefaults.standard.integer(forKey: "skipOutro")
                    if skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if skipOutro > 0 && !skippedOutro && total > 0 && cur >= total - skipOutro {
                        skippedOutro = true
                        coordinator.seek(time: TimeInterval(total))
                    }
                }
            }
            if !userExitedLandscape && (UserDefaults.standard.object(forKey: SettingsKey.autoRotate) as? Bool ?? true) {
                Task {
                    // 100ms 轮询、拿到尺寸立刻转，旧版先睡 500ms 才查＝先竖一会
                    for _ in 0..<100 {
                        if let size = coordinator.playerLayer?.player.naturalSize, size.width > 0 {
                            if size.width > size.height && !isLandscape { toggleOrientation() }
                            break
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                }
            }
        }
        .onDisappear {
            skipTask?.cancel(); skipTask = nil
            hideTask?.cancel(); hideTask = nil
            coordinator.playerLayer?.pause()
            liftCycleBlock?(coordinator, true)
            isLandscape = false
            AppDelegate.orientationLock = .portrait
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }

    private var filteredDanmaku: [DanmakuItem] {
        let words = danmakuFilter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return danmakuItems }
        return danmakuItems.filter { item in !words.contains { item.text.contains($0) } }
    }

    private func closePanel() {
        panel = nil
        scheduleHide()
    }

    // 控制栏自动隐藏（秒数读设置 controlHide，旧版是死开关）
    private func scheduleHide() {
        hideTask?.cancel()
        let seconds = UserDefaults.standard.object(forKey: "controlHide") as? Int ?? 5
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(2, seconds)) * 1_000_000_000)
            if !Task.isCancelled && panel == nil {
                withAnimation { showControls = false }
            }
        }
    }

    // 退出：先停播、转回竖屏，等旋转动画再关页，旧版同帧叠加＝跳一下
    private func closePlayer() {
        userExitedLandscape = true
        coordinator.playerLayer?.pause()
        if isLandscape {
            toggleOrientation()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { dismiss() }
        } else {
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
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
                                ForEach(Array(episodeNames.enumerated()), id: \.offset) { idx, name in
                                    Button(name) {
                                        closePanel()
                                        onSelectEpisode?(idx)
                                    }
                                    .font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(idx == currentEpisode
                                                ? AnyShapeStyle(Theme.gradient)
                                                : AnyShapeStyle(Color.white.opacity(0.15)),
                                                in: RoundedRectangle(cornerRadius: 10))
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
                                    .background(Color.white.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        case "danmaku":
                            Toggle("弹幕开关", isOn: $danmakuOn).foregroundStyle(.white)
                            Text("当前弹幕 \(danmakuItems.count) 条").font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                            HStack {
                                Text("字号").foregroundStyle(.white)
                                Slider(value: $danmakuSize, in: 11...24, step: 1)
                                Text("\(Int(danmakuSize))").foregroundStyle(.white)
                                    .font(.caption.monospacedDigit())
                            }
                            HStack {
                                Text("透明度").foregroundStyle(.white)
                                Slider(value: $danmakuOpacity, in: 0.3...1, step: 0.1)
                            }
                            TextField("过滤关键词（逗号分隔）", text: $danmakuFilter)
                                .textFieldStyle(.roundedBorder)
                            TextField("导入弹幕地址（XML/JSON）", text: $danmakuImportText)
                                .textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("导入弹幕") {
                                let u = danmakuImportText.trimmingCharacters(in: .whitespaces)
                                guard !u.isEmpty else { return }
                                Task {
                                    let loaded = await DanmakuLoader.load(urlString: u)
                                    if !loaded.isEmpty {
                                        danmakuItems = loaded
                                        danmakuOn = true
                                        closePanel()
                                    }
                                }
                            }
                            .foregroundStyle(.white)
                            Text("搜索弹幕需接弹幕源，暂未接入；可用导入地址或模块自带弹幕。")
                                .font(.caption).foregroundStyle(.white.opacity(0.6))
                        default: // tracks
                            TracksPanel(coordinator: coordinator)
                        }
                    }
                }
            }
            .padding(18)
            .frame(width: 320)
            .frame(maxHeight: .infinity)
            .background(.ultraThinMaterial)
        }
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "episodes": return "选集"
        case "variants": return "清晰度"
        case "danmaku": return "弹幕"
        default: return "字幕 / 音轨"
        }
    }

    private func fmt(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func toggleOrientation() {
        isLandscape.toggle()
        AppDelegate.orientationLock = isLandscape ? .landscape : .portrait
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: isLandscape ? .landscape : .portrait))
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

// 弹幕层单独观察 timemodel，否则时间不刷新弹幕不动
struct DanmakuLive: View {
    let items: [DanmakuItem]
    @ObservedObject var timemodel: ControllerTimeModel
    var fontSize: Double = 15
    var opacity: Double = 1
    var body: some View {
        DanmakuOverlay(items: items, currentTime: timemodel.currentTime,
                       fontSize: fontSize, opacity: opacity)
    }
}

// 字幕 / 音轨面板（KSPlayer subtitleModel + tracks 接口）
struct TracksPanel: View {
    @ObservedObject var coordinator: KSVideoPlayer.Coordinator
    @ObservedObject var subtitleModel: SubtitleModel
    @State private var refresh = 0
    init(coordinator: KSVideoPlayer.Coordinator) {
        self.coordinator = coordinator
        self.subtitleModel = coordinator.subtitleModel
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字幕").font(.subheadline.bold()).foregroundStyle(.white)
            let infos = subtitleModel.subtitleInfos
            if infos.isEmpty {
                Text("无字幕轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            Button {
                subtitleModel.selectedSubtitleInfo = nil
                refresh += 1
            } label: {
                trackRow("关闭字幕", selected: subtitleModel.selectedSubtitleInfo == nil)
            }
            ForEach(Array(infos.enumerated()), id: \.offset) { _, info in
                Button {
                    subtitleModel.selectedSubtitleInfo = info
                    refresh += 1
                } label: {
                    trackRow(info.name,
                             selected: subtitleModel.selectedSubtitleInfo?.subtitleID == info.subtitleID)
                }
            }
            Text("音轨").font(.subheadline.bold()).foregroundStyle(.white)
                .padding(.top, 8)
            let audios = coordinator.playerLayer?.player.tracks(mediaType: .audio) ?? []
            if audios.isEmpty {
                Text("无可选音轨").font(.caption).foregroundStyle(.white.opacity(0.6))
            }
            ForEach(Array(audios.enumerated()), id: \.offset) { _, track in
                Button {
                    coordinator.playerLayer?.player.select(track: track)
                    refresh += 1
                } label: {
                    trackRow(track.name.isEmpty ? "音轨 \(track.trackID)" : track.name,
                             selected: track.isEnabled)
                }
            }
            Text("刷新标记 \(refresh)").font(.caption2).foregroundStyle(.clear)
        }
    }
    private func trackRow(_ name: String, selected: Bool) -> some View {
        HStack {
            Text(name).foregroundStyle(.white).lineLimit(1)
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.white) }
        }
        .padding(12)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

// MARK: - 添加猫源
struct AddCatView: View {
    @Environment(\.dismiss) var dismiss
    @AppStorage("catBase") private var catBase = ""
    @State private var urlText = ""
    var body: some View {
        NavigationStack {
            Form {
                Section("猫源服务地址") {
                    TextField("http://地址:端口", text: $urlText)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Text("填猫源（CatVod 服务端）地址，保存后在媒体库出现「猫源」入口。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("保存") {
                    catBase = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
                .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .navigationTitle("添加猫源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { urlText = catBase }
        }
    }
}

// MARK: - 全局搜索（跨模块 + Emby）
struct GlobalSearchView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @Environment(\.dismiss) var dismiss
    @State private var keyword = ""
    @State private var results: [(JSModule, [Item])] = []
    @State private var embyResults: [(EmbyServer, [EmbyItem])] = []
    @State private var searching = false
    @State private var searched = 0
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if searching {
                            HStack { ProgressView(); Text("已搜 \(searched)/\(store.modules.count) 个模块")
                                .font(.caption).foregroundStyle(.secondary) }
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
                        ForEach(results, id: \.0.id) { pair in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(pair.0.name).font(.headline)
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                                    GridItem(.flexible(), spacing: 12),
                                                    GridItem(.flexible(), spacing: 12)], spacing: 14) {
                                    ForEach(pair.1) { item in
                                        NavigationLink { DetailView(module: pair.0, item: item) } label: {
                                            ItemCard(item: item, module: pair.0)
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        if !searching && results.isEmpty && embyResults.isEmpty && searched > 0 {
                            Text("没有搜到「\(keyword)」").foregroundStyle(.secondary)
                        }
                    }.padding(16)
                }
            }
            .navigationTitle("全局搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $keyword, prompt: "搜全部模块和 Emby")
            .onSubmit(of: .search) { Task { await search() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searching = true; results = []; embyResults = []; searched = 0
        for server in embyStore.servers {
            if let items = try? await EmbyClient(server: server).search(kw), !items.isEmpty {
                embyResults.append((server, items))
            }
        }
        await withTaskGroup(of: (JSModule, [Item])?.self) { group in
            for module in store.modules {
                group.addTask {
                    let host = JSModuleHost(module: module)
                    guard let r: ListResult = try? await host.call(
                        "search", params: ["keyword": kw, "page": 1, "extra": [:]]),
                          !r.items.isEmpty else { return nil }
                    return (module, r.items)
                }
            }
            for await result in group {
                searched += 1
                if let result { results.append(result) }
            }
        }
        searching = false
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
                    }
                }
                if let missing = fields.first(where: {
                    $0.required && $0.type != "boolean"
                        && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                }) {
                    Text("「\(missing.title)」为必填项").font(.footnote).foregroundStyle(.orange)
                }
                Button("保存配置") { save(); dismiss() }
                    .disabled(fields.contains {
                        $0.required && $0.type != "boolean"
                            && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                    })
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
    private func save() {
        var out: [String: Any] = [:]
        for f in fields {
            switch f.type {
            case "boolean":
                out[f.key] = bools[f.key] ?? false
            case "number":
                if let v = values[f.key], let n = Double(v) { out[f.key] = n }
            case "json":
                if let v = values[f.key], let data = v.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    out[f.key] = obj
                }
            default:
                if let v = values[f.key], !v.trimmingCharacters(in: .whitespaces).isEmpty {
                    out[f.key] = v
                }
            }
        }
        UserDefaults.standard.set(out, forKey: "moduleConfig.\(module.id)")
    }
}
