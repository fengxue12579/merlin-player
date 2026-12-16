import SwiftUI
import KSPlayer
import WebKit

// MARK: - 设置键
enum SettingsKey {
    static let tmdbKey = "settings.tmdbKey"
    static let defaultRate = "settings.defaultRate"
    static let aspectFill = "settings.aspectFill"
    static let rememberProgress = "settings.rememberProgress"
    static let autoRotate = "settings.autoRotate"
    static let bufferSeconds = "settings.bufferSeconds"
    static let autoSwitchKernel = "settings.autoSwitchKernel"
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

    private func sectionPath(_ name: String) -> String {
        switch name {
        case "电影": return "discover/movie?sort_by=primary_release_date.desc&primary_release_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh"
        case "剧集": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=zh"
        case "动漫": return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_genres=16&with_original_language=ja"
        default: return "discover/tv?sort_by=first_air_date.desc&first_air_date.lte=2026-12-31&vote_count.gte=10&with_original_language=en"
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
        .navigationTitle(title)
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
        if genre > 0 { fullPath += "&with_genres=\(genre)" }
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
                    Color.clear.aspectRatio(1.05, contentMode: .fit)
                        .overlay {
                            PosterImage(urlString: item.backdrop_path.map { "https://image.tmdb.org/t/p/w780" + $0 } ?? item.posterURL)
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
                        Button { watchlist.toggle(item.displayTitle) } label: {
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
        .task { await matchModules(); await matchEmby() }
    }

    private func matchEmby() async {
        guard embyMatches.isEmpty else { return }
        for server in embyStore.servers {
            if let items = try? await EmbyClient(server: server).search(item.displayTitle) {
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
                    let loose = r.items.filter {
                        self.normalize($0.title).hasPrefix(self.normalize(title))
                    }
                    guard let hit = (exact.first ?? loose.first) else { return nil }
                    var params: [String: Any] = ["itemId": hit.id, "extra": [:]]
                    params["ref"] = hit.ref?.foundation ?? [:]
                    guard let detail: DetailResult = try? await host.call("detail", params: params),
                          !detail.sources.isEmpty else { return nil }
                    if !year.isEmpty, let dy = detail.year, !dy.isEmpty,
                       !dy.contains(year) { return nil }
                    return (module, detail)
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
    init() { titles = UserDefaults.standard.stringArray(forKey: SettingsKey.watchlist) ?? [] }
    func contains(_ t: String) -> Bool { titles.contains(t) }
    func toggle(_ t: String) {
        if titles.contains(t) { titles.removeAll { $0 == t } } else { titles.insert(t, at: 0) }
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
    func remove(at offsets: IndexSet) {
        titles.remove(atOffsets: offsets)
        UserDefaults.standard.set(titles, forKey: SettingsKey.watchlist)
    }
}

struct WatchlistView: View {
    @ObservedObject var watchlist = WatchlistStore.shared
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if watchlist.titles.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bookmark").font(.system(size: 44))
                            .foregroundStyle(Theme.gradient)
                        Text("待看是空的").font(.title3.bold())
                        Text("在首页详情里点「加入待看」").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    List {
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
    @AppStorage(SettingsKey.autoSwitchKernel) private var autoSwitchKernel = true
    @AppStorage(SettingsKey.autoPiP) private var autoPiP = true
    @AppStorage(SettingsKey.mergeHistory) private var mergeHistory = true
    @AppStorage(SettingsKey.ffmpegFirst) private var ffmpegFirst = false
    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("skipIntro") private var skipIntro = 0
    @AppStorage("skipOutro") private var skipOutro = 0
    @AppStorage("preloadCurrent") private var preloadCurrent = false
    @AppStorage("preloadNext") private var preloadNext = true
    @AppStorage("packetMB") private var packetMB = 64
    @AppStorage("diskGB") private var diskGB = 2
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
                    Toggle("自动切换内核", isOn: $autoSwitchKernel)
                } footer: {
                    Text("首次加载失败时尝试另一内核。仅在来源和你都未指定内核时生效。")
                }
                Section("后台播放") {
                    Toggle("弹幕", isOn: $danmakuOn)
                    Stepper("跳过片头 \(skipIntro) 秒", value: $skipIntro, in: 0...300, step: 5)
                    Stepper("跳过片尾 \(skipOutro) 秒", value: $skipOutro, in: 0...300, step: 5)
                    Toggle("预加载当前集", isOn: $preloadCurrent)
                    Toggle("短剧下一集预加载", isOn: $preloadNext)
                    Stepper("数据包内存上限 \(packetMB) MiB", value: $packetMB, in: 16...256, step: 16)
                    Stepper("磁盘缓存上限 \(diskGB) GiB", value: $diskGB, in: 1...8)
                    Toggle("显示快捷按钮", isOn: $showShortcuts)
                    Stepper("快进/快退 \(seekSeconds) 秒", value: $seekSeconds, in: 5...60, step: 5)
                    Stepper("控制栏自动隐藏 \(controlHide) 秒", value: $controlHide, in: 2...15)
                    Toggle("自动画中画", isOn: $autoPiP)
                }
                Section("播放记录") {
                    Toggle("合并同一影视的多集播放记录", isOn: $mergeHistory)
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
                    HStack { Text("版本"); Spacer(); Text("1.1.4").foregroundStyle(.secondary) }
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
                                                 urlString: client.streamURL(itemId: ep.Id))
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
    let title: String
    let urlString: String
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url = URL(string: urlString) {
                MerlinPlayerView(url: url, options: PlayerOptions.make(kernel: "ffmpeg", headers: [:]), title: title, kernel: .constant("ffmpeg"))
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum PlayerOptions {
    static func make(kernel: String, headers: [String: String], resolvedKernel: String? = nil) -> KSOptions {
        let options = KSOptions()
        let autoSwitch = UserDefaults.standard.object(forKey: SettingsKey.autoSwitchKernel) as? Bool ?? true
        options.isSecondOpen = autoSwitch
        let buffer = UserDefaults.standard.object(forKey: SettingsKey.bufferSeconds) as? Double ?? 30
        options.maxBufferDuration = buffer
        // 启播/快进/解码优化
        options.preferredForwardBufferDuration = 3
        options.isAccurateSeek = false
        options.isSeekedAutoPlay = true
        options.hardwareDecode = true
        options.asynchronousDecompression = true
        options.nobuffer = true
        options.codecLowDelay = true
        options.probesize = 1_000_000
        options.maxAnalyzeDuration = 2_000_000
        options.cache = true
        options.formatContextOptions["probesize"] = "1000000"
        options.formatContextOptions["analyzeduration"] = "2000000"
        options.decoderOptions["threads"] = "auto"
        if !headers.isEmpty { options.appendHeader(headers) }
        let ffmpegFirst = UserDefaults.standard.bool(forKey: SettingsKey.ffmpegFirst)
        let effective = kernel == "auto" ? (resolvedKernel ?? (ffmpegFirst ? "ffmpeg" : "avplayer")) : kernel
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
// MARK: - 播放器（KSPlayer GPLv3 源码分支，含官方 KSVideoPlayerView）
struct MerlinPlayerView: View {
    let url: URL
    let options: KSOptions
    let title: String
    var danmakuURL: String? = nil
    @Binding var kernel: String
    var liftCycleBlock: ((KSVideoPlayer.Coordinator, Bool) -> Void)? = nil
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

    var body: some View {
        Group {
            if isLandscape { Color.black } else { playerContent }
        }
        .fullScreenCover(isPresented: $isLandscape) {
            playerContent
                .ignoresSafeArea()
                .background(Color.black)
                .statusBarHidden(true)
        }
    }

    private var playerContent: some View {
        ZStack {
            KSVideoPlayer(coordinator: coordinator, url: url, options: options)
                .id(url.absoluteString)
            if !danmakuItems.isEmpty && UserDefaults.standard.object(forKey: "danmakuOn") as? Bool != false {
                DanmakuOverlay(items: danmakuItems, currentTime: coordinator.timemodel.currentTime)
            }
            if showControls {
                RexOverlay(coordinator: coordinator, title: title, kernel: $kernel,
                           onClose: { if isLandscape { userExitedLandscape = true; toggleOrientation() } },
                           onFullscreen: { toggleOrientation() })
                    .transition(.opacity)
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
        .onTapGesture { withAnimation { showControls.toggle() } }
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
                    for _ in 0..<20 {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        if let size = coordinator.playerLayer?.player.naturalSize, size.width > 0 {
                            if size.width > size.height && !isLandscape { toggleOrientation() }
                            break
                        }
                    }
                }
            }
        }
        .onDisappear {
            skipTask?.cancel(); skipTask = nil
            liftCycleBlock?(coordinator, true)
            guard !isLandscape else { return }
            AppDelegate.orientationLock = .portrait
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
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

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}
