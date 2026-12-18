import SwiftUI
import KSPlayer
import AetherKit
import WebKit
import MediaPlayer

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
    static let watchlist = "watchlist.v1"
    static let progress = "progress.v1"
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
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: toast)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("MerlinToast"))) { note in
            // token + 取消旧 timer 双保险：连续 toast 旧计时器不误清新 toast
            let token = UUID(); toastToken = token
            toastWork?.cancel()
            withAnimation { toast = note.object as? String }
            let work = DispatchWorkItem {
                if toastToken == token { withAnimation { toast = nil } }
            }
            toastWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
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
    var media_type: String?
    var isTV: Bool { media_type == "tv" || (media_type == nil && name != nil && title == nil) }
    var displayTitle: String { title ?? name ?? "" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var posterURL: String? { poster_path.map { "https://image.tmdb.org/t/p/w500" + $0 } }
}
struct TMDBResponse: Codable { var results: [TMDBItem] }

struct TMDBHomeView: View {
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject private var historyStore = HistoryStore.shared
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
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
                                        LazyHStack(alignment: .top, spacing: 12) {
                                            ForEach(historyStore.entries.prefix(12)) { e in
                                                NavigationLink {
                                                    if let mid = e.moduleId, mid.hasPrefix("cat|"), let iid = e.itemId {
                                                        let parts = mid.split(separator: "|", maxSplits: 3).map(String.init)
                                                        if parts.count == 4 {
                                                            CatDetailView(base: parts[1], site: CatSite(key: parts[2], name: parts[3], type: 3, api: nil),
                                                                          item: CatItem(vod_id: iid, vod_name: e.title, vod_pic: e.poster, vod_remarks: nil, vod_year: nil, vod_content: nil, vod_play_from: nil, vod_play_url: nil))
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
                                                        .frame(width: 118)
                                                        .overlay { PosterImage(urlString: e.poster) }
                                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                                    Text(e.title).font(.footnote.weight(.medium))
                                                        .lineLimit(2).frame(width: 118, alignment: .leading)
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
            .task(id: tmdbKey) {
                if tmdbKey.isEmpty { loadGen += 1; loading = false }
                else { await load() }
            }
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

    private func load() async {
        loadGen += 1; let gen = loadGen; let key = tmdbKey
        loading = true; error = nil
        do {
            async let movies = fetch("discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh", key: key)
            async let tv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh", key: key)
            async let anime = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_genres=16&with_original_language=ja", key: key)
            async let usTv = fetch("discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=en", key: key)
            let m = try await movies
            guard gen == loadGen else { return }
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
                    group.addTask { (name, (try? await self.fetch(path, key: key)) ?? []) }
                }
                var collected: [String: [TMDBItem]] = [:]
                for await (name, items) in group { collected[name] = items }
                for (name, _) in extra {
                    if let items = collected[name], !items.isEmpty { result.append((name, items)) }
                }
            }
            guard gen == loadGen else { return }
            sections = result.filter { !$0.1.isEmpty }
        } catch {
            guard gen == loadGen else { return }
            self.error = error.localizedDescription
        }
        if gen == loadGen { loading = false }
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
    @State private var loadGen = 0
    @State private var loadingGen = -1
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
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if items.isEmpty { items = initial } }
        }
    }
    private func reload() async {
        loadGen += 1; let gen = loadGen
        page = 0; items = []
        await loadMore(gen: gen)
    }
    private func loadMore() async {
        await loadMore(gen: loadGen)
    }
    private func loadMore(gen: Int) async {
        guard gen == loadGen, !(loading && loadingGen == gen) else { return }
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
        if let url = comps.url, let (data, _) = try? await URLSession.shared.data(from: url),
           let decoded = try? JSONDecoder().decode(TMDBResponse.self, from: data),
           gen == loadGen {
            items += decoded.results.filter { r in !items.contains { $0.id == r.id } }
        }
        if gen == loadGen { loading = false }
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
}
struct TMDBSeasonDetail: Codable { var episodes: [TMDBEpisodeInfo]? }

struct TMDBDetailView: View {
    let item: TMDBItem
    @EnvironmentObject var store: ModuleStore
    @EnvironmentObject var embyStore: EmbyStore
    @ObservedObject var watchlist = WatchlistStore.shared
    @State private var matches: [(JSModule, DetailResult, Item)] = []
    @State private var embyMatches: [(EmbyServer, EmbyItem)] = []
    @State private var matching = false
    @State private var searchedModules = 0
    @State private var seasons: [TMDBSeasonInfo] = []
    @State private var selectedSeason = 1
    @State private var episodes: [TMDBEpisodeInfo] = []
    @State private var episodesLoaded = false
    @State private var selectedEpisode: TMDBEpisodeInfo?
    @State private var embyDiag = ""
    @State private var matchGen = 0
    @State private var seasonGen = 0
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""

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
                           let ep = selectedEpisode.flatMap({ sel in
                               source.episodes.indices.contains(sel.episode_number - 1)
                                   ? source.episodes[sel.episode_number - 1] : nil
                           }) ?? source.episodes.first {
                            NavigationLink {
                                PlayerPage(module: first.0, detail: first.1, source: source, episode: ep, sourceItem: first.2)
                            } label: {
                                Label("播放", systemImage: "play.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.black, in: RoundedRectangle(cornerRadius: 18))
                                    .foregroundStyle(.white)
                            }
                        } else if let em = embyMatches.first {
                            NavigationLink {
                                EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
                            } label: {
                                Label("播放（Emby）", systemImage: "play.fill")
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
                        ExpandableText(text: overview)
                    }
                    if item.isTV {
                        HStack {
                            Text("选集").font(.title3.bold())
                            Spacer()
                            if seasons.count > 1 {
                                Menu("第\(selectedSeason)季") {
                                    ForEach(seasons) { s in
                                        Button(s.name ?? "第\(s.season_number)季") {
                                            selectedSeason = s.season_number
                                            selectedEpisode = nil; matchGen += 1
                                            matches = []; embyMatches = []; embyDiag = ""; episodes = []; episodesLoaded = false; searchedModules = 0; matching = false
                                            // 切季清了资源就必须重搜，不能只重拉集数
                                            Task {
                                                await loadEpisodes()
                                                async let a: Void = matchEmby()
                                                async let b: Void = matchModules()
                                                _ = await (a, b)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if episodes.isEmpty {
                            Text(episodesLoaded ? "暂无集数" : "集数加载中…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        ForEach(episodes) { ep in
                            Button {
                                selectedEpisode = ep
                                matchGen += 1
                                matches = []; embyMatches = []; searchedModules = 0; embyDiag = ""
                                Task { async let a: Void = matchEmby(); async let b: Void = matchModules(); _ = await (a, b) }
                            } label: {
                                HStack(spacing: 12) {
                                    PosterImage(urlString: ep.still_path.map { "https://image.tmdb.org/t/p/w300" + $0 })
                                        .frame(width: 96, height: 54)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(ep.episode_number). \(ep.name ?? "")")
                                            .font(.subheadline.bold()).lineLimit(1)
                                        Text([ep.air_date, ep.runtime.map { "\($0) 分钟" }]
                                            .compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if selectedEpisode?.id == ep.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(10)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        Text("资源").font(.title3.bold())
                        if matching { ProgressView().controlSize(.small) }
                        Spacer()
                        Text("已搜 \(searchedModules)/\(store.modules.filter { UserDefaults.standard.object(forKey: "match.module.\($0.id)") as? Bool ?? true }.count) 个模块")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !embyDiag.isEmpty {
                        Text(embyDiag).font(.caption).foregroundStyle(.secondary)
                    }
                    if store.modules.isEmpty {
                        Text("媒体库还没有模块，先去添加").font(.subheadline).foregroundStyle(.secondary)
                    } else if matches.isEmpty && embyMatches.isEmpty && !matching {
                        Text("没有模块匹配到《\(item.displayTitle)》")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(embyMatches, id: \.1.Id) { em in
                        NavigationLink {
                            EmbyDetailView(server: em.0, item: em.1, focusSeason: selectedSeason, focusEpisode: selectedEpisode?.episode_number)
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
                                        ForEach(Array(source.episodes.enumerated()).filter { pair in
                                            guard let sel = selectedEpisode else { return true }
                                            // 按序号定位该集；集数不够时全显不藏
                                            return source.episodes.count < sel.episode_number
                                                || pair.offset == sel.episode_number - 1
                                        }.map { $0.element }) { ep in
                                            NavigationLink {
                                                PlayerPage(module: match.0, detail: match.1,
                                                           source: source, episode: ep, sourceItem: match.2)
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
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .task {
            // 进页即匹配（Emby 与模块并行），点集只定位不再重搜
            if item.isTV { await loadSeasons() }
            async let a: Void = matchEmby()
            async let b: Void = matchModules()
            _ = await (a, b)
        }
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
        let d: TMDBTVDetail? = await tmdbGet("tv/\(item.id)")
        seasons = (d?.seasons ?? []).filter { $0.season_number > 0 }
        selectedSeason = seasons.first?.season_number ?? 1
        await loadEpisodes()
    }
    private func loadEpisodes() async {
        seasonGen += 1
        let gen = seasonGen
        let d: TMDBSeasonDetail? = await tmdbGet("tv/\(item.id)/season/\(selectedSeason)")
        guard gen == seasonGen else { return }
        episodes = d?.episodes ?? []
        episodesLoaded = true
    }

    private func matchEmby() async {
        let gen = matchGen
        guard UserDefaults.standard.object(forKey: "match.emby") as? Bool ?? true else { return }
        var found = 0, total = 0
        for server in embyStore.servers {
            let client = EmbyClient(server: server)
            // TMDB ID 精确匹配优先（Emby 刮削带 ProviderIds.Tmdb）
            var items = ((try? await client.byTmdbId(item.id)) ?? []).filter { ($0.type == "Series") == item.isTV }
            total += items.count
            if items.isEmpty {
                let searched = (try? await client.search(item.displayTitle)) ?? []
                total += searched.count
                items = searched.filter {
                    normalize($0.Name) == normalize(item.displayTitle)
                        || normalize($0.Name).hasPrefix(normalize(item.displayTitle))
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
        t.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .replacingOccurrences(of: "：", with: ":")
    }

    private func matchModules() async {
        let enabled = store.modules.filter {
            UserDefaults.standard.object(forKey: "match.module.\($0.id)") as? Bool ?? true
        }
        guard !enabled.isEmpty else { return }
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
                if let result, !matches.contains(where: { $0.0.id == result.0.id }) {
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
struct EnvValueRow: View {
    let envKey: String
    @State private var value = ""
    var body: some View {
        HStack {
            Text(envKey).font(.subheadline)
            TextField("值", text: $value)
                .multilineTextAlignment(.trailing)
                .onAppear { value = UserDefaults.standard.string(forKey: "env.custom.\(envKey)") ?? "" }
                .onChange(of: value) { UserDefaults.standard.set($0, forKey: "env.custom.\(envKey)") }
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
    @AppStorage(SettingsKey.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKey.defaultRate) private var defaultRate = 1.0
    @AppStorage(SettingsKey.aspectFill) private var aspectFill = false
    @AppStorage(SettingsKey.rememberProgress) private var rememberProgress = true
    @AppStorage(SettingsKey.autoRotate) private var autoRotate = true
    @AppStorage(SettingsKey.bufferSeconds) private var bufferSeconds = 60.0
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage("danmakuOn") private var danmakuOn = true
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
                Section("后台播放") {
                    Toggle("弹幕", isOn: $danmakuOn)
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
                        Label("清理图片缓存", systemImage: "trash")
                    }
                }
                Section("首页编排") {
                    NavigationLink("分区排序与显隐") { HomeLayoutView() }
                }
                Section("环境变量") {
                    ForEach(customEnvKeys, id: \.self) { k in
                        EnvValueRow(envKey: k)
                    }
                    if customEnvKeys.isEmpty {
                        Text("没有模块声明 custom.* 环境变量").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("自动匹配") {
                    MatchToggleRow(title: "Emby", key: "match.emby")
                    ForEach(matchModulesList) { m in
                        MatchToggleRow(title: m.name, key: "match.module.\(m.id)")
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
                    HStack { Text("版本"); Spacer(); Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "").foregroundStyle(.secondary) }
                    HStack { Text("内核"); Spacer(); Text("Aether 默认 / KSPlayer 回退").foregroundStyle(.secondary) }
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
    @State private var loadGen = 0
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
            sections = result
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
        // 首页只拉 30 条，下一页必须从已有条数续拉，写死 page*60 会漏掉 31-60 条
        let more = (try? await client.items(parentId: section.Id, startIndex: items.count, limit: 60)) ?? []
        items += more.filter { m in !items.contains { $0.Id == m.Id } }
        loading = false
    }
}

struct EmbyDetailView: View {
    let server: EmbyServer
    let item: EmbyItem
    var focusSeason: Int? = nil
    var focusEpisode: Int? = nil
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
                    ExpandableText(text: overview, color: .secondary)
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
                                                 startEpisode: episodes.firstIndex(of: ep) ?? 0, startKernel: "ffmpeg", progressKey: "emby|\(server.id)|\(item.SeriesId ?? item.Id)",
                                                 historyId: "emby|\(item.SeriesId ?? item.Id)", historyTitle: item.SeriesName ?? item.Name,
                                                 historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                                                 historyItemId: item.SeriesId ?? item.Id, historyItemRef: .string("Series"))
                            } label: {
                                Text(episodeLabel(ep)).font(.subheadline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                                    .overlay {
                                        if ep.ParentIndexNumber == focusSeason,
                                           ep.IndexNumber == focusEpisode {
                                            RoundedRectangle(cornerRadius: 10)
                                                .stroke(Theme.accent, lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    NavigationLink {
                        DirectPlayerPage(title: item.Name, urlString: client.streamURL(itemId: item.Id), startKernel: "ffmpeg", progressKey: "emby|\(server.id)|\(item.Id)",
                                         historyId: "emby|\(item.Id)", historyTitle: item.Name,
                                         historyPoster: client.imageURL(item: item), historyModuleId: "emby|\(server.id)",
                                         historyItemId: item.Id, historyItemRef: .string(item.type ?? "Movie"))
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
    var startKernel: String = "aether"
    var progressKey: String = ""
    // 历史记录身份（猫源/Emby 传入）：记录的 progressKey 与保存 key 同为 progressKey|集序，切集同步更新
    var historyId: String? = nil
    var historyTitle: String? = nil
    var historyPoster: String? = nil
    var historyModuleId: String? = nil
    var historyItemId: String? = nil
    var historyItemRef: JSONValue? = nil
    var resolveEpisodeURL: ((Int) async -> String?)? = nil
    @State private var epIndex: Int? = nil
    @State private var variantIndex: Int? = nil
    @State private var currentURL: String? = nil
    @State private var aetherTime: Double = 0
    @State private var danmakuItems: [DanmakuItem] = []
    @State private var currentTitle: String? = nil
    // 切集后 variantLabels/variantURLs 仍是上一集的（resolve 只回单 url），标记失效不再展示/可选
    @State private var variantsStale = false
    private var activeURL: String { currentURL ?? urlString }
    private var activeVariantLabels: [String] { variantsStale ? [] : variantLabels }
    private var activeVariantURLs: [String] { variantsStale ? [] : variantURLs }
    // 只认 http/https 绝对地址，垃圾串不进播放器黑屏
    private var validURL: URL? {
        guard let u = URL(string: activeURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host != nil else { return nil }
        return u
    }
    private var activeTitle: String { currentTitle ?? title }
    private var curEp: Int { epIndex ?? startEpisode }
    private var isLive: Bool { title.contains("直播") }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url = validURL {
                if (kernel ?? startKernel) == "aether" {
                    makeAetherTrialView(url: url, headers: headers, onClose: { OrientationResolver.exitPlayer(); dismiss() }, onFullscreen: { OrientationResolver.toggleFullscreen() }, title: activeTitle, episodeNames: episodeTitles, currentEpisode: curEp, onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) }, variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant, onSelectVariant: activeVariantURLs.count > 1 ? { idx in variantIndex = idx; if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] } } : nil, onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil, isLive: isLive, onKernel: { k in kernel = k }, onTime: { t in
                            if abs(t - aetherTime) >= 1 {
                                aetherTime = t
                                let key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"
                                if t > 5 && (UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) {
                                    var dict = UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                                    dict[key] = Int(t)
                                    UserDefaults.standard.set(dict, forKey: SettingsKey.progress)
                                }
                            }
                        }, startAt: max((UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true) ? Double((UserDefaults.standard.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:])[(progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"] ?? 0) : 0, Double(UserDefaults.standard.integer(forKey: "skipIntro." + (title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title)))))
                        .id(activeURL + "|aether|\(curEp)")
                        .ignoresSafeArea()
                        .playerOrientation(isLive: isLive)
                        .overlay { if !danmakuItems.isEmpty && (UserDefaults.standard.object(forKey: "danmakuOn") as? Bool ?? true) { DanmakuOverlay(items: danmakuItems, currentTime: Int(aetherTime)) } }
                        .task(id: danmakuURL) { if let u = danmakuURL { danmakuItems = await DanmakuLoader.load(urlString: u) } }
                } else {
                MerlinPlayerView(url: url,
                                 options: PlayerOptions.make(kernel: kernel ?? startKernel, headers: headers, urlString: activeURL),
                                 title: activeTitle, danmakuURL: danmakuURL, kernel: Binding(get: { kernel ?? startKernel }, set: { kernel = $0 }),
                                 liftCycleBlock: { [key = (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)"] coordinator, isDisappear in
                                     PlayerSettings.apply(coordinator: coordinator, progressKey: key, isDisappear: isDisappear)
                                 },
                                 episodeNames: episodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: episodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: activeVariantLabels,
                                 currentVariant: variantIndex ?? startVariant,
                                 onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                     variantIndex = idx
                                     if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                 } : nil,
                                 onNext: (curEp + 1 < episodeTitles.count) ? { selectEpisode(curEp + 1) } : nil,
                                 isLive: isLive)
                    .id(activeURL + (kernel ?? startKernel) + "|\(curEp)")
                    .ignoresSafeArea()
                }
            } else {
                // 无效 URL 错误态：有退出路，不黑屏困死（导航栏已隐藏）
                VStack(spacing: 16) {
                    Image(systemName: "play.slash").font(.largeTitle).foregroundStyle(.orange)
                    Text("播放地址无效").font(.headline).foregroundStyle(.white)
                    Text(activeURL).font(.caption).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(3).multilineTextAlignment(.center).padding(.horizontal, 32)
                    Button("返回") {
                        OrientationResolver.exitPlayer()
                        dismiss()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
        }
        .navigationTitle(activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { recordHistory(ep: curEp) }
    }
    // 与进度保存同 key：progressKey|集序，继续观看「看到 mm:ss」才查得到
    func recordHistory(ep: Int) {
        guard let historyId, !progressKey.isEmpty else { return }
        HistoryStore.shared.record(id: historyId, title: historyTitle ?? title,
                                   poster: historyPoster, progressKey: "\(progressKey)|\(ep)",
                                   moduleId: historyModuleId, itemId: historyItemId, itemRef: historyItemRef)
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
        let buffer = UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 60
        options.maxBufferDuration = buffer
        options.preferredForwardBufferDuration = 10
        options.isAccurateSeek = true
        options.isSeekedAutoPlay = true
        options.hardwareDecode = true
        options.asynchronousDecompression = true
        // nobuffer/codecLowDelay 只适合直播，点播开着伤缓冲与 seek
        let lower = urlString?.lowercased() ?? ""
        let isLive = lower.contains(".flv") || lower.contains("/live/") || lower.contains("live=1")
        options.nobuffer = isLive
        options.codecLowDelay = isLive
        // 探测太小会读错音视频起始时间戳（音画不同步嫌疑）：点播放大，直播保持小
        options.probesize = isLive ? 1_000_000 : 5_000_000
        options.maxAnalyzeDuration = isLive ? 2_000_000 : 5_000_000
        options.formatContextOptions["probesize"] = isLive ? "1000000" : "5000000"
        options.formatContextOptions["analyzeduration"] = isLive ? "2000000" : "5000000"
        options.decoderOptions["threads"] = "auto"
        options.formatContextOptions["reconnect"] = "1"
        options.formatContextOptions["reconnect_streamed"] = "1"
        options.formatContextOptions["reconnect_delay_max"] = "5"
        options.canStartPictureInPictureAutomaticallyFromInline =
            UserDefaults.standard.object(forKey: SettingsKey.autoPiP) as? Bool ?? true
        if !headers.isEmpty { options.appendHeader(headers) }
        let effective: String
        if kernel != "auto" {
            effective = kernel
        } else if looksDolby(urlString) || looksDolby(resolvedKernel) {
            effective = "avplayer"
        } else if let resolvedKernel, resolvedKernel == "ffmpeg" || resolvedKernel == "avplayer" {
            effective = resolvedKernel
        } else {
            // 用户定版：默认全走 FFmpeg（猫源多线程代理靠它），AVPlayer 只回退+杜比
            effective = "ffmpeg"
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


@MainActor enum PlayerSettings {
    private static var restoredKeys = Set<String>()
    static func apply(coordinator: KSVideoPlayer.Coordinator, progressKey: String, isDisappear: Bool) {
        let defaults = UserDefaults.standard
        if isDisappear {
            if defaults.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true {
                let t = coordinator.timemodel.currentTime
                let total = coordinator.timemodel.totalTime
                if total > 0 && t >= total - 10 {
                    var dict = defaults.dictionary(forKey: SettingsKey.progress) as? [String: Int] ?? [:]
                    dict.removeValue(forKey: progressKey)
                    defaults.set(dict, forKey: SettingsKey.progress)
                } else if t > 5 {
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
        recordHistory(ep: idx)
        currentTitle = episodeTitles[idx]
        // 清晰度串台修复：旧集档位作废（标签/下标都不沿用），本集只有 resolve 回的单 url
        variantIndex = nil
        variantsStale = true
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
    @State private var autoNextFired = false
    @State private var sawMidPlayback = false
    @StateObject private var ownCoordinator = KSVideoPlayer.Coordinator()
    var externalCoordinator: KSVideoPlayer.Coordinator? = nil
    var audioOnly = false
    var isLive = false
    private var coordinator: KSVideoPlayer.Coordinator { externalCoordinator ?? ownCoordinator }
    @State private var seekHint: String?
    @State private var dragStartTime: Int?
    @State private var dragStartBrightness: CGFloat = 0.5
    @State private var dragStartVolume: Float = 0.5
    @State private var skipTask: Task<Void, Never>?
    @State private var manualOrientationOverride = false
    @State private var showControls = true
    @State private var videoRotation = 0
    @State private var hideTask: Task<Void, Never>?
    @State private var panel: String?
    @State private var danmakuImportText = ""
    @State private var danmakuKeyword = ""
    @State private var danmakuResults: [DanmakuAnime] = []
    @State private var danmakuSearching = false
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("danmakuSize") private var danmakuSize = 15.0
    @AppStorage("danmakuOpacity") private var danmakuOpacity = 1.0
    @AppStorage("danmakuFilter") private var danmakuFilter = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        playerContent
            .playerOrientation(isLive: isLive, enabled: !audioOnly)
            // 不要灵动岛波纹：清掉 Now Playing 信息，只留画中画小窗
            .task {
                while !Task.isCancelled {
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
    }

    private var playerContent: some View {
        ZStack {
            GeometryReader { geo in
                KSVideoPlayer(coordinator: coordinator, url: url, options: options)
                    .id(url.absoluteString)
                    .frame(width: videoRotation % 180 == 0 ? geo.size.width : geo.size.height,
                           height: videoRotation % 180 == 0 ? geo.size.height : geo.size.width)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            if !audioOnly, !danmakuItems.isEmpty && danmakuOn {
                DanmakuLive(items: filteredDanmaku, timemodel: coordinator.timemodel,
                            fontSize: danmakuSize, opacity: danmakuOpacity)
            }
            if showControls && !audioOnly {
                RexOverlay(coordinator: coordinator, timemodel: coordinator.timemodel,
                           title: title, kernel: $kernel,
                           onClose: { closePlayer() },
                           onFullscreen: { toggleOrientation() },
                           onRotate: { videoRotation = (videoRotation + 90) % 360 },
                           onInteract: { scheduleHide() },
                           onPanel: { panel = $0 },
                           hasEpisodes: !episodeNames.isEmpty,
                           hasVariants: variantLabels.count > 1,
                           variantLabel: variantLabels.indices.contains(currentVariant)
                               ? variantLabels[currentVariant] : "清晰度",
                           onNext: onNext)
                    .buttonStyle(PressableButtonStyle())
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                            removal: .opacity))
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
            if !audioOnly { skipTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let cur = coordinator.timemodel.currentTime
                    let total = coordinator.timemodel.totalTime
                    // 只按本剧标记自动跳，不用全局默认秒数（用户定版）
                    let showKey = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
                    let skipIntro = UserDefaults.standard.integer(forKey: "skipIntro." + showKey)
                    let skipOutro = UserDefaults.standard.integer(forKey: "skipOutro." + showKey)
                    if skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if skipOutro > 0 && !skippedOutro && total > 0 && cur >= total - skipOutro {
                        skippedOutro = true
                        coordinator.seek(time: TimeInterval(total))
                    }
                    // KS 自动下一集（Aether 已有、KS 此前只有手动按钮）：播到片尾触发一次；
                    // 须先真实播过中段，防续播落在片尾/时长误报一进页就跳集；直播 total=0 不触发
                    if total > 30 && cur > 5 && cur < total - 5 { sawMidPlayback = true }
                    if sawMidPlayback && !autoNextFired && total > 30 && cur >= total - 1,
                       let onNext {
                        autoNextFired = true
                        onNext()
                    }
                }
            } }
            if !audioOnly, !isLive, !manualOrientationOverride && (UserDefaults.standard.object(forKey: SettingsKey.autoRotate) as? Bool ?? true) {
                Task {
                    // 100ms 轮询、拿到尺寸立刻按宽高判方向，旧版先睡 500ms 才查＝先竖一会；
                    // 用户已手动切方向则不覆盖。
                    for _ in 0..<100 {
                        if manualOrientationOverride { break }
                        if let size = coordinator.playerLayer?.player.naturalSize, size.width > 0, size.height > 0 {
                            if !manualOrientationOverride { OrientationResolver.autoRotate(videoSize: size) }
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
            // 方向退出由 playerOrientation 代次守卫统一处理：切集旧视图消失不误转竖屏。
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
        manualOrientationOverride = true
        coordinator.playerLayer?.pause()
        if OrientationResolver.isLandscape {
            OrientationResolver.exitPlayer()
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
                            HStack {
                                TextField("搜索弹幕（剧名）", text: $danmakuKeyword)
                                    .textFieldStyle(.roundedBorder)
                                Button(danmakuSearching ? "搜索中" : "搜索") {
                                    let kw = danmakuKeyword.isEmpty
                                        ? (title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title)
                                        : danmakuKeyword
                                    danmakuSearching = true
                                    Task {
                                        danmakuResults = await DanmakuSearch.search(keyword: kw)
                                        danmakuSearching = false
                                    }
                                }
                                .foregroundStyle(.white)
                            }
                            ForEach(danmakuResults) { anime in
                                Button(anime.title) {
                                    Task {
                                        let epNum = Int(title.components(separatedBy: CharacterSet.decimalDigits.inverted)
                                            .filter { !$0.isEmpty }.last ?? "") ?? 1
                                        if let u = await DanmakuSearch.episodeCommentURL(animeId: anime.id, episode: epNum) {
                                            let loaded = await DanmakuLoader.load(urlString: u)
                                            if !loaded.isEmpty {
                                                danmakuItems = loaded
                                                danmakuOn = true
                                                closePanel()
                                            }
                                        }
                                    }
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if danmakuResults.isEmpty && !danmakuSearching {
                                Text("没搜到时检查猫源配置里的弹幕源；也可用导入地址。")
                                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                            }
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
        manualOrientationOverride = true
        OrientationResolver.toggleFullscreen()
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

// 方向单一判据：期望方向（已请求、可能还在旋转动画中）优先，未锁方向时看真实场景方向。
// Aether/KS 共用；begin/end 带代次，切集/切内核时旧视图消失不得把新播放页转回竖屏。
enum OrientationResolver {
    private static var generation = 0
    private static var currentGeneration = 0
    private static var desiredLandscape: Bool? = nil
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
        // 直播锁竖屏并立即请求转回；点播解锁靠转手机/全屏按钮/Aether 无尺寸 API 不猜方向。
        apply(isLive ? .portrait : .allButUpsideDown, request: isLive)
        return generation
    }
    static func endPlayer(_ token: Int) {
        guard token != 0, token == currentGeneration else { return }
        exitPlayer()
    }
    static func exitPlayer() {
        generation += 1
        currentGeneration = generation
        apply(.portrait)
    }
    static func toggleFullscreen() {
        apply(isLandscape ? .portrait : .landscape)
    }
    static func autoRotate(videoSize: CGSize) {
        guard videoSize.width > 0, videoSize.height > 0 else { return }
        apply(videoSize.width > videoSize.height ? .landscape : .portrait)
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
    @State private var searchGen = 0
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
        searchGen += 1; let gen = searchGen
        guard !kw.isEmpty else {
            searching = false; results = []; embyResults = []; searched = 0
            return
        }
        let servers = embyStore.servers
        let modules = store.modules
        searching = true; results = []; embyResults = []; searched = 0
        for server in servers {
            if let items = try? await EmbyClient(server: server).search(kw), !items.isEmpty,
               gen == searchGen {
                embyResults.append((server, items))
            }
            guard gen == searchGen else { return }
        }
        await withTaskGroup(of: (JSModule, [Item])?.self) { group in
            for module in modules {
                group.addTask {
                    let host = JSModuleHost(module: module)
                    guard let r: ListResult = try? await host.call(
                        "search", params: ["keyword": kw, "page": 1, "extra": [:]]),
                          !r.items.isEmpty else { return nil }
                    return (module, r.items)
                }
            }
            for await result in group {
                guard gen == searchGen else { break }
                searched += 1
                if let result { results.append(result) }
            }
        }
        if gen == searchGen { searching = false }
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
