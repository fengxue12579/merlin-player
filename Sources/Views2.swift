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
    static let progressDuration = "progressDuration.v1" // 同key总时长，继续观看进度条分母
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
            // 补-09：各 Tab 底部 safeAreaInset 避让，末行内容不贴
            // TabBar 上缘（滚动到底留 12pt 呼吸位，四 Tab 同口径）
            TMDBHomeView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("首页", systemImage: "house.fill") }
            LibraryView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("媒体库", systemImage: "externaldrive.fill") }
            WatchlistView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("待看", systemImage: "bookmark.fill") }
            SettingsView()
                .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 12) }
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
        .tint(Theme.accent)
        .onAppear { FontLibraryStore.shared.registerAll() }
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
                            // 补-05 宽横卡：历史无 backdrop 字段，海报左
                            // (16:10 裁切) + 标题/看到/进度条右；点击
                            // 目的地逻辑不变，只换 label 形态
                            HStack(alignment: .top, spacing: 12) {
                                Color.clear.frame(width: 128, height: 80)
                                    .overlay { PosterImage(urlString: e.poster,
                                           module: e.moduleId.flatMap { mid in store.modules.first { $0.id == mid } },
                                           baseURL: (e.moduleId?.hasPrefix("cat|") == true) ? catBase : nil) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(e.title).font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Spacer(minLength: 0)
                                    if let s = historyStore.progressSeconds(e), s > 0 {
                                        Text("看到 \(s / 60):\(String(format: "%02d", s % 60))")
                                            .font(.caption).foregroundStyle(Theme.accent)
                                        if let f = historyStore.progressFraction(e) {
                                            GeometryReader { bar in
                                                Capsule().fill(Theme.accentSoft)
                                                    .overlay(alignment: .leading) {
                                                        Capsule().fill(Theme.accent)
                                                            .frame(width: max(4, bar.size.width * f), height: 4)
                                                    }
                                            }.frame(height: 4)
                                        }
                                    }
                                }
                                .frame(height: 80)
                            }
                            .padding(10)
                            .frame(width: 320, alignment: .leading)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.l))
                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                .stroke(Theme.separator, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .horizontalScrollSnapLayout()
                }
                .horizontalScrollSnap(inset: 16)
            }
        }
    }

    // 首页顶部沉浸头图轮播：首分区有 backdrop 的条目分页横滑
    // （旧版只取首条一张、划不动就一页，2026-12-21 真机实锤）；
    // 点进详情与分区卡同路，无 backdrop 不占位
    @State private var heroIndex = 0
    private var heroItems: [TMDBItem] {
        var seen = Set<String>()
        return (orderedSections.first?.1 ?? [])
            .filter { $0.backdrop_path != nil && seen.insert($0.id).inserted }
            .prefix(8).map { $0 }
    }
    @ViewBuilder private var homeHero: some View {
        let items = heroItems
        if !items.isEmpty {
            VStack(spacing: 8) {
                TabView(selection: $heroIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        NavigationLink(value: item) {
                            ZStack(alignment: .bottomLeading) {
                                Color.clear.frame(height: 220)
                                    .overlay { PosterImage(urlString: "https://image.tmdb.org/t/p/w780" + (item.backdrop_path ?? "")) }
                                    .clipped()
                                LinearGradient(stops: [.init(color: .clear, location: 0.35),
                                                       .init(color: .black.opacity(0.75), location: 1)],
                                               startPoint: .top, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayTitle).font(.title3.bold())
                                        .foregroundStyle(.white).lineLimit(2)
                                    if let v = item.vote_average, v > 0 {
                                        Text(String(format: "★ %.1f  %@", v, item.year))
                                            .font(.caption).foregroundStyle(.white.opacity(0.85))
                                    }
                                }.padding(16)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.xl))
                        }
                        .buttonStyle(.plain)
                        .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: 220)
                if items.count > 1 {
                    HStack(spacing: 6) {
                        ForEach(items.indices, id: \.self) { i in
                            Capsule()
                                .fill(i == heroIndex ? Theme.accent : Color.secondary.opacity(0.35))
                                .frame(width: i == heroIndex ? 16 : 6, height: 6)
                        }
                    }
                    .animation(Theme.Motion.base, value: heroIndex)
                }
            }
            .padding(.horizontal, 16)
            .onChange(of: items.count) { count in
                if heroIndex >= count { heroIndex = 0 }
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
                        .overlay(alignment: .bottom) { SlowLoadingOverlay(onRetry: { Task { await load(force: true) } }) }
                } else if let error, sections.isEmpty {
                    VStack(spacing: 12) {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        Button("重试") { Task { await load(force: true) } }
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            homeHero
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
                                        .horizontalScrollSnapLayout()
                                    }
                                    .horizontalScrollSnap(inset: 16)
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink { RankingView() } label: { Image(systemName: "chart.bar.fill") }
                    NavigationLink { WidgetsView() } label: { Image(systemName: "square.grid.2x2.fill") }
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
            // 靠齐6 播出平台分区：discover tv with_networks，
            // 拼法与上方分区一致（fetch 统一补 api_key/language）
            ("Netflix", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=213"),
            ("Disney+", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=2737"),
            ("HBO", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=49"),
            ("Apple TV+", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=2552"),
            ("Prime Video", "discover/tv?sort_by=popularity.desc&vote_count.gte=10&with_networks=1024"),
            ("今日趋势榜", "trending/all/day?"), ("本周趋势榜", "trending/all/week?"),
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
        // v2：平台分区新增，旧缓存无此五区须重拉
        let cacheKey = "home.tmdbCache.v2", cacheDateKey = "home.tmdbCache.date"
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
            }.padding(.vertical, 8)
        }
        // chip 行不套吸附（横滚吸附口径），边距走 contentMargins
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
    @ViewBuilder private var genreFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(genres, id: \.1) { g in
                    filterChip(label: g.0, selected: genre == g.1) {
                        genre = g.1; Task { await reload() }
                    }
                }
            }.padding(.bottom, 8)
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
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
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                Text(item.displayTitle).font(.footnote.weight(.medium)).lineLimit(2)
                Text(item.year).font(.caption2).foregroundStyle(.secondary)
            }
        }.buttonStyle(PressableButtonStyle())
        .onAppear { if idx >= items.count - 9 { Task { await loadMore() } } }
    }
    private func reload() async {
        loadGen += 1; let gen = loadGen
        page = 0; hasMore = true // 切筛选保留旧内容压暗替换，失败不整页空白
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
            let fresh = reqPage == 1 ? decoded.results
                : decoded.results.filter { r in !items.contains { $0.id == r.id } }
            if reqPage == 1 { items = fresh } else { items += fresh }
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
        // 杜比音频语境（全景声/Digital/音效）剥掉再判视频档：剥完剩的
        // 裸「杜比/Dolby」才是站方杜比视界简写，身份判据与徽标同源
        for phrase in ["dolby atmos", "dolbyatmos", "dolby digital",
                       "dolby audio", "杜比全景声", "全景声",
                       "杜比音效", "杜比数字", "杜比环绕"] {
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
        // 裸「杜比/Dolby」徽标与「杜比视界」同为杜比身份（音频语境已在
        // badges 剥掉）：旧版只认杜比视界，裸杜比集不进 HDR 路由也不受
        // 杜比守卫，粘性/回退/卡顿记忆可把杜比送进 FS（监工 FAIL）
        let found = badges(text)
        return found.contains("杜比视界") || found.contains("杜比")
    }
    // HDR 身份单一真源：名称/服务端(Emby)/流内预探三路证据只在此合并，
    // 优先级杜比 > HDR10 > SDR 实锤 > 未知。各宿主/回退/粘性只认此结论，
    // 不再各拼 isHDR10Name/embyHDR/probeHDR 布尔（旧拼法漏 probeDolby
    // 压 embyHDR、nameDolby 压 embyHDR 等组合，杜比被送进 FS）。
    enum HDRContentIdentity { case dolbyVision, hdr10, sdr, unknown }
    static func resolveHDRIdentity(name: String,
                                   serverDolby: Bool, serverHDR: Bool,
                                   probeDolby: Bool, probeHDR: Bool,
                                   nameRefuted: Bool) -> HDRContentIdentity {
        // 任一路杜比证据即杜比：DV P8 带 HDR10 基础层，服务端/预探可同时
        // 报 HDR，杜比必须压过 HDR10 进 Aether，不进 FS 转 SDR
        // 名称杜比与名称 HDR 同口径只临时起始：流内 SDR 实锤
        // (nameRefuted) 可纠回，防裸「杜比」音频简写误判把 SDR
        // 集永久钉 Aether；服务端/预探杜比实锤不被纠回推翻
        if serverDolby || probeDolby
            || (isDolbyVisionName(name) && !nameRefuted) {
            return .dolbyVision
        }
        // 服务端/流内 HDR 实锤不被名称纠回推翻；名称 HDR 只在未被流内
        // SDR 实锤纠回时算数（名称只临时起始）
        if serverHDR || probeHDR || (isHDR10Name(name) && !nameRefuted) {
            return .hdr10
        }
        return nameRefuted ? .sdr : .unknown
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
            // 长服务器名/组名只截断标题本身：旧版无 lineLimit，
            // Emby 资源头标题理想宽可把徽标+计数推出页宽整行裁
            Text(title).font(font).lineLimit(1).truncationMode(.tail)
                .layoutPriority(-1)
            ResourceStrategyBadge(label: strategy).fixedSize()
            Text(shown == total ? "\(total)" : "\(shown)/\(total)")
                .font(.caption).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                                // BUG-46 未选 chip 统一 accentSoft+chipBorder
                                //（与筛选 chip 同口径，旧 Theme.card 白底糊边）
                                .background(selected == tab ? AnyShapeStyle(Theme.accent)
                                                            : AnyShapeStyle(Theme.accentSoft),
                                            in: Capsule())
                                .overlay(Capsule().stroke(selected == tab ? Color.clear
                                                                          : Theme.chipBorder,
                                                          lineWidth: 1))
                                .foregroundStyle(selected == tab ? .white : .primary)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityAddTraits(selected == tab ? .isSelected : [])
                    }
                }
                .padding(.trailing, 4)
            }
            // chip 行不套吸附，bleed 边距保留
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
        // 双空不占位：直播/无评分详情旧版显两张「暂无」空卡撑高下半页
        if (primaryValue ?? 0) > 0 || (doubanValue ?? 0) > 0 {
        HStack(spacing: 12) {
            ratingCard(label: primaryLabel, value: primaryValue,
                       suffix: primarySuffix, emptyText: "暂无评分")
            ratingCard(label: "豆瓣", value: doubanValue,
                       suffix: "", emptyText: "暂无数据源")
        }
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



// 详情简介清洗（四视频·重复简介/广告文）：站方 summary 常整段复述两遍、
// 尾巴挂公众号/网址/下载 APP 广告行，旧版原样上屏。只删强广告标记行与
// 归一后完全重复的段/句，剧情正文不改写；清完为空整段隐藏不占位。
// TMDB/Emby 详情与集简介走此口；Hamo/Cat 详情在 App/Cat 文件不在本片。
enum DetailIntroCleaner {
    static func clean(_ raw: String?, title: String = "") -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>",
                                         with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "",
                                         options: .regularExpression)
        for (entity, ch) in [("&nbsp;", " "), ("&amp;", "&"), ("&quot;", "\""),
                             ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">")] {
            text = text.replacingOccurrences(of: entity, with: ch)
        }
        let chars = Array(text)
        if chars.count >= 40, chars.count % 2 == 0,
           Array(chars[..<(chars.count / 2)]) == Array(chars[(chars.count / 2)...]) {
            text = String(chars[..<(chars.count / 2)])
        }
        var seen = Set<String>()
        var kept: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || isAdLine(line) { continue }
            for label in ["剧情简介", "内容简介", "简介"] {
                if line.hasPrefix(label) {
                    let rest = line.dropFirst(label.count)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "：: 　"))
                    if !rest.isEmpty { line = rest }
                    break
                }
            }
            if !title.isEmpty, line == title { continue }
            let key = normalize(line)
            if key.count >= 8, !seen.insert(key).inserted { continue }
            if key.count >= 16, kept.contains(where: { normalize($0).contains(key) }) {
                continue
            }
            kept.append(line)
        }
        if kept.count == 1, kept[0].count > 60 {
            var sentenceSeen = Set<String>()
            kept = [kept[0].components(separatedBy: "。").filter { part in
                let key = normalize(part)
                return key.count < 8 || sentenceSeen.insert(key).inserted
            }.joined(separator: "。")]
        }
        let out = kept.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }
    private static func normalize(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
    private static func isAdLine(_ line: String) -> Bool {
        let low = line.lowercased()
        let markers = ["http://", "https://", "www.", "微信公众号", "公众号：",
                       "公众号:", "扫码关注", "扫码下载", "下载app", "下载 app",
                       "收藏本站", "最新网址", "最新地址", "防失联", "地址发布",
                       "qq群", "微信群", "t.me/", "telegram", "官网：", "官网:",
                       "更多精彩请", "关注我们", "博彩", "赌场", "棋牌游戏",
                       "彩票投注", "【广告】", "[广告]"]
        if markers.contains(where: { low.contains($0) }) { return true }
        if low.hasPrefix("广告") || low.hasPrefix("推广") { return true }
        return low.range(of: "[a-z0-9-]+\\.(com|cn|cc|net|org|io|xyz|top|vip)\\b",
                         options: .regularExpression) != nil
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
    @State private var tintURL: String? = nil // 取色与图绑定，旧图晚到不串色（监工04:19 backdrop）
    @State private var latestURL: String? = nil // 当前图代次：慢A取色晚到不覆盖快B
    var body: some View {
        ZStack {
            Theme.bg
            if let tint, tintURL == urlString {
                LinearGradient(colors: [tint.opacity(0.55), tint.opacity(0.18), Theme.bg],
                               startPoint: .top, endPoint: .bottom)
                    .transition(.opacity)
            }
            // 无图不渲染占位层：榜单/人物未加载/猫源骨架期 backdrop
            // 为 nil，旧版整屏 surfaceMuted 占位+图标模糊透底，
            // 非沉浸页底色被洗灰；无图只留 Theme.bg+渐变
            if let urlString, !urlString.isEmpty {
            PosterImage(urlString: urlString, module: module, baseURL: baseURL,
                        onLoaded: { [urlString] ui in
                            // 事件驱动取色：海报落位即算主色（后台采样），
                            // 不再轮询等缓存（慢网晚到同样命中）
                            Task.detached(priority: .utility) {
                                let hit = PosterImage.averageColor(of: ui)
                                await MainActor.run {
                                    if let hit, latestURL == urlString {
                                        withAnimation(Theme.Motion.base) {
                                            tint = Color(uiColor: hit); tintURL = urlString
                                        }
                                    }
                                }
                            }
                        })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .blur(radius: 60)
                .opacity(tint == nil || tintURL != urlString ? 0.35 : 0.18)
                .scaleEffect(1.4)
            }
            LinearGradient(colors: [.clear, Theme.bg.opacity(0.72), Theme.bg],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: (module?.id ?? baseURL ?? "") + "|" + (urlString ?? "")) {
            tint = nil; tintURL = nil; latestURL = urlString
            // 首查缓存命中即上色；未命中等 PosterImage onLoaded 事件，
            // 不轮询、不为背景色单独发请求。换图 task 重启旧结果不串。
            let hit = await Task.detached(priority: .utility) {
                PosterImage.cachedTint(urlString: urlString, module: module,
                                       baseURL: baseURL)
            }.value
            if let hit, !Task.isCancelled {
                withAnimation(Theme.Motion.base) { tint = Color(uiColor: hit); tintURL = urlString }
            }
        }
    }
}

// MARK: - 补-18 详情统一宿主（四详情单源）+ BUG-35 进入过渡
// 四详情（App DetailView / Cat CatDetailView / 本文件 TMDBDetailView /
// EmbyDetailView）内容区仍各自独立（数据/资源形态不同，不强行合并），
// 宿主层只此一处：DetailBackdrop 背景、ignoresSafeArea(.top)、空标题
// inline、导航毛玻璃、藏 tabBar、edgeSwipeBack。改宿主口径只改这里，
// 四处同步；各详情根不得再手写同款修饰（grep 四处 DetailHost( 为证）。
// 宿主统一续：榜单（Extras RankingView）与人物页（PersonView /
// ModulePersonView，Emby 演员入口同路）旧版各自手写背景/标题/
// edgeSwipeBack 且内层无 detailPageWidth 钉宽，宽子视图在竖滚
// 不定宽 proposal 下居中溢出整页裁；现同迁本宿主，immersive=false
// 只关沉浸头图口径（不 ignoresSafeArea 顶、不缩放淡入、显标题），
// 父提案定宽/钉宽/裁切与四详情同一单源。
// BUG-35：部署 17.4 无 navigationTransition(.zoom)（iOS 18 才有）；真
// zoom 还需每张源卡片 matchedTransitionSource + 共享 namespace，入口
// 遍布多文件、本片不改全部源卡片，故不做 availability-gated 假 zoom
// （无 matched 源时该修饰不产生 zoom 效果，写了是假修）。替代过渡
// 只留淡入（旧 0.98→1 缩放 spring 可过冲>1，与整页放大裁切真机
// 现象同形，整页裁切未关闭前不保留任何宿主缩放），entered 闩锁
// 只首帧一次，accessibilityReduceMotion 直接落位无动画。
struct DetailHost<Content: View>: View {
    var backdropURL: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    var title: String = ""
    var immersive: Bool = true
    @ViewBuilder var content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false
    var body: some View {
        // 宿主定宽单源（整页放大裁切真机回归，1.1.23 继续播放入口
        // 起、1.1.24 所有入口）：旧链三件叠加——GeometryReader 量宽
        // 经 environment 下发钉死、bleed 行 frame(宿主宽)+offset(-20)
        // +maxWidth 外扩、宿主 0.98→1 缩放。真机帧证据为内容按
        // 栏宽+40 居中排版、左右 padding 被溢出吃掉、选集行拉不动，
        // 首页/媒体库不走本宿主故正常。现全拆：宿主只认导航栈父
        // 提案（maxWidth/maxHeight infinity 左上锚+硬裁），不量宽、
        // 不下发宽度、不缩放；横滚行收回栏内宽（detailHorizontalBleed
        // 不再外扩），页内任何子视图理想宽超栏只在栏内截断/裁切，
        // 不推宽整页。Rex 横滚到屏边 bleed 暂让位于不裁切，待真机
        // 确认整页正常后再单独评估恢复。
        ZStack {
            DetailBackdrop(urlString: backdropURL, module: module, baseURL: baseURL)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topLeading)
                .clipped()
                .opacity(!immersive || entered || reduceMotion ? 1 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(edges: immersive ? .top : [])
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar) // 沉浸头图导航毛玻璃
        .toolbar(.hidden, for: .tabBar)
        .edgeSwipeBack()
        .onAppear {
            guard !entered else { return }
            if reduceMotion { entered = true }
            else { withAnimation(Theme.Motion.base) { entered = true } }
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
                    // 静止不放大：旧版恒1.05过扫描，竖图/主播封面进16:9头图
                    // 本就 scaledToFill 大裁，再放大更切脸。只下拉放大；
                    // 上滚视差位移与过扫描同量配平（位移≤1.5%高、放大3%），
                    // scale/offset 后再 clipped，溢出不进下半页。
                    .scaleEffect(minY > 0 ? 1 + minY / 300 : (minY < 0 ? 1.03 : 1))
                    .offset(y: minY < 0 ? min(-minY * 0.2, geo.size.height * 0.015) : 0)
                    .clipped()
                // BUG-44 渐变止于黑：旧版末端洗白至 Theme.bg，
                // 浅色 bg 把图底+白标题一起洗掉；止于黑 0.88
                // 保标题可读，与下半页 bg 以硬边分界（Rex 头图口径）
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black.opacity(0.45), location: 0.62),
                                       .init(color: .black.opacity(0.88), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                VStack(spacing: 8) {
                    Text(title).font(.title2.bold()).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                        .multilineTextAlignment(.center).lineLimit(3)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 28)
                    if !meta.isEmpty {
                        // Emby meta 含服务器名，长名只截断胶囊内文本，
                        // 不把胶囊撑出页宽（整页裁切同族）
                        Text(meta).font(.subheadline).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.horizontal, 20)
                    }
                }
                .padding(.bottom, 8)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .frame(height: UIScreen.main.bounds.height * 0.42)
    }
}

// 详情页宽：只认父提案宽（宿主 maxWidth infinity 左锚），内容栈
// frame(maxWidth:.infinity, alignment:.leading) 报提案宽、宽子视图
// 左锚裁右，不居中溢出。旧实测宽 environment/containerRelativeFrame
// 两版均真机整页裁，已废弃不留回退分支。
private struct DetailPageWidthModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
    }
}
// 详情横滚行：收回栏内宽（父 padded 栈提案宽），首卡与栏左缘
// 对齐、滑动在栏内裁切。旧 bleed 外扩（frame 宿主宽+offset-20+
// contentMargins 20 / 更早负 padding）是整页按栏宽+40 排版居中
// 裁切与选集拉不动的嫌疑源，整页裁切关闭前不恢复到边 bleed。
private struct DetailHorizontalBleedModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentMargins(.horizontal, 0, for: .scrollContent)
            .scrollClipDisabled(false)
    }
}
extension View {
    func detailHorizontalBleed() -> some View {
        modifier(DetailHorizontalBleedModifier())
    }
    // 横滚吸附共用（全量横滚行统一口径，勿再逐行手写
    // scrollTargetBehavior/scrollTargetLayout）：ScrollView 侧套
    // horizontalScrollSnap、内容栈侧套 horizontalScrollSnapLayout，
    // 两半缺一不吸附。inset=该行原首尾内边距：改走 contentMargins
    // 后吸附停位与首卡左缘对齐该边距；套用时须去掉内容栈同值
    // horizontal padding 防双倍边距。detailHorizontalBleed 行
    // inset 传 0（栏内宽口径，contentMargins 0）。
    func horizontalScrollSnap(inset: CGFloat = 0) -> some View {
        scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, inset, for: .scrollContent)
    }
    func horizontalScrollSnapLayout() -> some View {
        scrollTargetLayout()
    }
    func detailPageWidth() -> some View {
        modifier(DetailPageWidthModifier())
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
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                // 标题单行截断（与下方 150x70 小卡定版注释同口径）：
                // 旧 lineLimit(2) 在 134x54 固定框里长标题占两行，
                // 把 meta/来源行挤出框外；全名点开 sheet 看
                Text(option.title).font(.footnote.bold())
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.bold()).foregroundStyle(.secondary)
                    .fixedSize().layoutPriority(1)
            }
            // 卡面内容靠齐Rex（监工04:19）：徽标(杜比/HDR/编码)+大小
            // 从badgeText认字上卡，旧版badgeText只进sheet、卡面只有
            // 画质·集名；无徽标无大小不编造，回退desc。
            // Rex 小卡 meta 顺序定版：画质 · 徽标(杜比/HDR/编码) · 大小，
            // 来源在第三行；画质只认 badgeText+desc 明确标记，无标记
            // （桶=其他）不编造。desc 已含画质桶时不重复拼（旧版
            // 「HDR · 4K · 第1集」顺序乱且集名挤掉大小）
            let cardBucket = QualityBucket.bucket(option.badgeText + " " + option.desc)
            let cardBadges = QualityBucket.codecBadges(option.badgeText)
            let cardSize = QualityBucket.parseSize(option.badgeText + " " + option.desc)
            let cardParts: [String] = (cardBucket != "其他" ? [cardBucket] : [])
                + cardBadges
                + (cardSize > 0 ? [ByteCountFormatter.string(
                    fromByteCount: Int64(cardSize), countStyle: .file)] : [])
            let cardMeta = cardParts.joined(separator: " · ")
            Text(cardMeta.isEmpty
                 ? (option.desc.isEmpty ? option.path : option.desc)
                 : cardMeta)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption2).foregroundStyle(Theme.accent)
                Text(option.source).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                // 绿勾保不被长来源挤压/截断
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.green : Color.secondary.opacity(0.5))
                    .fixedSize().layoutPriority(1)
            }
        }
        // Rex 小卡 150×70：标题单行截断、点开 sheet 看全名；旧156×88
        // 大白卡多行与 Rex 小卡差距实锤。计数在组头，卡内不重复
        .frame(width: 134, height: 54, alignment: .leading)
        .padding(8) // 含内边距总尺寸 150×70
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
    // 点行即播的宿主回调：宿主先关小窗、onDismiss 后再全屏呈现播放页。
    // 旧版 destination 在 sheet 自己的 NavigationStack 里 push，
    // 播放页困在 detent 小窗内、再叠 showFullscreen 展开动画与
    // 等视频尺寸才转横屏，选清晰度点百度资源时序全乱（竖屏小窗
    // loading 停留久、转全屏转横屏分三段）。
    var onPlay: ((ResourceLineOption) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var selectedId: String?
    init(data: ResourceLineSheetData,
         onPlay: ((ResourceLineOption) -> Void)? = nil) {
        self.data = data
        self.onPlay = onPlay
        _selectedId = State(initialValue: data.selectedId ?? data.options.first?.id)
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(data.options) { option in
                        Button {
                            selectedId = option.id
                            data.onSelect(option)
                            if let onPlay {
                                // 只登记待播并关小窗；全屏呈现/解析
                                // 触发都在宿主 sheet onDismiss 后，
                                // 不与退场动画同帧竞争呈现层
                                onPlay(option)
                            } else {
                                dismiss()
                                data.action?(option)
                            }
                        } label: { row(option) }
                        .buttonStyle(PressableButtonStyle())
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
        // 补-12 detents 按条目数自适应：少条目矮 sheet 不留大片
        // 空白，多条目近全屏；始终保留 .large 可手动拉满
        .presentationDetents(detents)
    }
    private var detents: Set<PresentationDetent> {
        let f: CGFloat
        switch data.options.count {
        case ...2: f = 0.35
        case 3...4: f = 0.5
        case 5...7: f = 0.68
        case 8...11: f = 0.85
        default: return [.large]
        }
        return [.fraction(f), .large]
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

// 资源小窗→全屏时序单一真源（四详情共用）：点行登记待播→关
// sheet→onDismiss 后宿主 fullScreenCover 真全屏呈现（destination
// 路）或再触发解析（猫源 action 路，旧版 dismiss+action 同 tick，
// fullScreenCover 与 sheet 退场同帧竞争、呈现被吞/延迟）。
struct ResourcePlayRequest: Identifiable {
    let id = UUID()
    let view: AnyView
}
struct ResourceLineSheetModifier: ViewModifier {
    @Binding var sheet: ResourceLineSheetData?
    @State private var pendingView: ResourcePlayRequest?
    @State private var pendingAction: (() -> Void)?
    @State private var playCover: ResourcePlayRequest?
    func body(content: Content) -> some View {
        content
            .sheet(item: $sheet, onDismiss: {
                if let pendingView {
                    self.pendingView = nil
                    playCover = pendingView
                } else if let pendingAction {
                    self.pendingAction = nil
                    pendingAction()
                }
            }) { data in
                ResourceLineListSheet(data: data, onPlay: { option in
                    if let destination = data.destination {
                        pendingView = ResourcePlayRequest(
                            view: destination(option))
                    } else if let action = data.action {
                        pendingAction = { action(option) }
                    }
                    sheet = nil
                })
            }
            .fullScreenCover(item: $playCover) { $0.view }
    }
}
extension View {
    func resourceLineSheet(
        _ sheet: Binding<ResourceLineSheetData?>
    ) -> some View {
        modifier(ResourceLineSheetModifier(sheet: sheet))
    }
}

// MARK: - 选集剧照卡（共用组件）
// TMDB/Emby 两详情选集横滚同壳抽共用：196x110 剧照（旧 168x94
// 真机报卡小）+集号角标+选中描边+集名两行+元信息行（日期/时长）
// +简介两行+观看进度条；标题/元信息/简介一律预留满行高，缺字段
// 的卡与齐全的卡等高不参差（旧版可选行缺了整卡变矮）。四详情
// （TMDB/Emby/模块/猫源）共用本组件；模块传 module、猫源传
// baseURL 保相对图/image:// 解析与身份键不丢（旧手写卡同传）。
struct EpisodeStillCard: View {
    let imageURL: String?
    var module: JSModule? = nil
    var baseURL: String? = nil
    var fallbackURLStrings: [String] = []
    var fallbackEpisode: Int? = nil
    var primaryReason: String? = nil
    let badge: String
    let title: String
    var titleLineLimit: Int = 2
    var meta: String? = nil
    var overview: String? = nil
    /// 观看进度 0...1（Emby PlayedPercentage/续播占比）；nil 不显进度条
    var progress: Double? = nil
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PosterImage(urlString: imageURL, module: module, baseURL: baseURL,
                        fallbackURLStrings: fallbackURLStrings,
                        fallbackEpisode: fallbackEpisode,
                        primaryReason: primaryReason)
                .frame(width: 196, height: 110)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                .overlay(alignment: .bottomLeading) {
                    Text(badge)
                        .font(.caption2.bold()).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 {
                        GeometryReader { geo in
                            Capsule().fill(.black.opacity(0.45))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(Theme.accent)
                                        .frame(width: geo.size.width
                                               * min(1, max(0, progress)))
                                }
                        }
                        .frame(height: 4)
                        .padding(.horizontal, 6).padding(.bottom, 4)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                    .stroke(selected ? Theme.accent : .clear, lineWidth: 3))
            Text(title)
                .font(.subheadline.weight(.medium)).lineLimit(titleLineLimit)
                .multilineTextAlignment(.leading)
                .foregroundStyle(selected ? Theme.accent : .primary)
                .frame(height: 40, alignment: .topLeading)
            Text(meta?.isEmpty == false ? meta! : " ")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .frame(height: 16, alignment: .topLeading)
            Text(overview?.isEmpty == false ? overview! : " ")
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(2).multilineTextAlignment(.leading)
                .frame(height: 30, alignment: .topLeading)
        }
        .frame(width: 196, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([badge, title, meta].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "，"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 选集骨架（与 EpisodeStillCard 同形同尺寸）：196x110 剧照位+
/// 集名 40+元信息 16+简介 30，间距 8，整卡高 110+8*3+40+16+30=220，
/// 与真卡逐行等高，骨架→内容原位替换不跳版。旧 EpisodeGridSkeleton
/// （168x94+单行）与 196 卡异形，已全量换本组件并删除旧骨架。
struct EpisodeStillCardSkeleton: View {
    var count: Int = 8
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: 110, radius: Theme.Radius.l)
                            .frame(width: 196)
                        SkeletonBlock(height: 40, radius: Theme.Radius.s)
                            .frame(width: 150)
                        SkeletonBlock(height: 16, radius: Theme.Radius.s)
                            .frame(width: 96)
                        SkeletonBlock(height: 30, radius: Theme.Radius.s)
                            .frame(width: 170)
                    }
                    .frame(width: 196, alignment: .leading)
                }
            }
            .padding(.trailing, 4)
            .horizontalScrollSnapLayout()
        }
        .horizontalScrollSnap()
        .detailHorizontalBleed()
        .scrollDisabled(true)
        .accessibilityLabel("正在加载选集")
    }
}

/// 资源卡骨架（与 ResourceLineCard 同形同尺寸 150x70、行距 10）：
/// 资源匹配/切季加载期用，旧版误用选集骨架（196x220）与到齐的
/// 资源小卡异形、整段跳版（片②骨架同形残留）。
struct ResourceLineCardSkeleton: View {
    var count: Int = 4
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(0..<count, id: \.self) { _ in
                    SkeletonBlock(height: 70, radius: Theme.Radius.l)
                        .frame(width: 150)
                }
            }
            .padding(.trailing, 4)
            .horizontalScrollSnapLayout()
        }
        .horizontalScrollSnap()
        .detailHorizontalBleed()
        .scrollDisabled(true)
        .accessibilityLabel("正在加载资源")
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
    @State private var similar: [TMDBItem] = []
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    // 切季/首载集数加载期：selectedEpisode 已清、episodes 未到，
    // 资源区只显骨架，不按未选集展开全部集数刷屏
    private var episodesLoading: Bool { item.isTV && !episodesLoaded }

    var body: some View {
        DetailHost(backdropURL: item.backdrop_path.map { "https://image.tmdb.org/t/p/w780" + $0 } ?? item.posterURL) {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DetailHeroHeader(title: item.displayTitle, meta: metaLine) {
                    PosterImage(urlString: item.backdrop_path.map { "https://image.tmdb.org/t/p/w1280" + $0 } ?? item.posterURL)
                }
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        if let target = playTargetEntry {
                            NavigationLink {
                                PlayerPage(module: target.module, detail: target.detail, source: target.source, episode: target.episode, sourceItem: target.item)
                            } label: {
                                Label(selectedEpisode.map { "播放第\($0.episode_number)集" } ?? "播放", systemImage: "play.fill")
                                    .font(.headline).lineLimit(1)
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
                                    .font(.headline).lineLimit(1)
                                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                                    .background(Color.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(PressableButtonStyle())
                        } else {
                            Label(episodesLoading ? "加载集数中…" : (matching ? "匹配资源中…" : (selectedEpisode != nil && !matches.isEmpty ? "该集暂无资源" : "暂无资源")), systemImage: "play.fill")
                                .font(.headline).lineLimit(1)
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
                    if let overview = DetailIntroCleaner.clean(item.overview, title: item.displayTitle) {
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
                                            // 切季真重置：旧 tab 档位/旧选中在新季
                                            // 可能不存在，残留会空列表/绿勾分叉
                                            qualityTab = "全部"; selectedResourceId = nil
                                            episodes = []; episodesLoaded = false
                                            Task { await loadEpisodes() }
                                        }
                                        .font(.subheadline.weight(selectedSeason == s.season_number ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background(selectedSeason == s.season_number ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .foregroundStyle(selectedSeason == s.season_number ? .white : .primary)
                                        .overlay(Capsule().stroke(selectedSeason == s.season_number ? Color.clear : Theme.chipBorder, lineWidth: 1))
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
                                // 集数骨架与 EpisodeStillCard 同形同尺寸
                                // （196x110+三行预留高），内容到齐原位替换
                                EpisodeStillCardSkeleton(count: 4)
                            }
                        }
                        if !episodes.isEmpty {
                            ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(episodes) { ep in
                                        Button { selectEpisode(ep) } label: {
                                            EpisodeStillCard(
                                                imageURL: ep.stillURL,
                                                fallbackURLStrings: [item.backdrop_path.map {
                                                    "https://image.tmdb.org/t/p/w300" + ($0.hasPrefix("/") ? $0 : "/" + $0)
                                                }, item.posterURL].compactMap { $0 },
                                                fallbackEpisode: ep.episode_number,
                                                primaryReason: ep.stillURL == nil ? "无单集剧照" : nil,
                                                badge: "\(ep.episode_number)",
                                                title: ep.name ?? "第\(ep.episode_number)集",
                                                meta: {
                                                    let parts = [ep.air_date,
                                                                 ep.runtime.map { "\($0) 分钟" }]
                                                        .compactMap { $0 }
                                                        .filter { !$0.isEmpty }
                                                    return parts.isEmpty ? nil
                                                        : parts.joined(separator: " · ")
                                                }(),
                                                overview: DetailIntroCleaner.clean(ep.overview),
                                                selected: selectedEpisode?.id == ep.id)
                                        }
                                        .buttonStyle(PressableButtonStyle())
                                        .id(ep.id)
                                    }
                                }
                                .padding(.trailing, 4)
                                .horizontalScrollSnapLayout()
                            }
                            .defaultScrollAnchor(.leading)
                            .horizontalScrollSnap()
                            .detailHorizontalBleed()
                            // 初始定位：首屏内（第 1/2 集）不滚、停首集
                            // 左对齐；选中在首屏外才滚入且锚 leading
                            // 与吸附停位同口径。旧 onAppear/onChange
                            // 无条件 scrollTo(.center)：集数异步到齐
                            // 默认选中第 1 集也触发居中滚，viewAligned
                            // 吸附再 settle 到邻卡，初始停第 4/5 集
                            // 邻卡半裁（1.1.24 真机）。
                            .onAppear {
                                if let sel = selectedEpisode,
                                   let idx = episodes.firstIndex(where: { $0.id == sel.id }),
                                   idx >= 2 {
                                    proxy.scrollTo(sel.id, anchor: .leading)
                                }
                            }
                            .onChange(of: selectedEpisode?.id) { _, newId in
                                guard let newId,
                                      let idx = episodes.firstIndex(where: { $0.id == newId }),
                                      idx >= 2 else { return }
                                withAnimation { proxy.scrollTo(newId, anchor: .leading) }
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
                        // 资源匹配骨架与资源小卡同形，不用选集骨架
                        ResourceLineCardSkeleton()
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
                    similarSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .detailPageWidth()
        }
        }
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
        // 切集真重置 tab/选中（同模块/猫源口径）：旧档位在本集
        // 消失时旧版高亮旧档、列表按旧档过滤成空，绿勾与播放键分叉
        qualityTab = "全部"; selectedResourceId = nil
        UserDefaults.standard.set(ep.episode_number,
                                  forKey: "tmdb.selectedEp.\(item.tmdbId).\(selectedSeason)")
    }

    // tab 生效值单一真源（同模块/猫源口径）：旧档位在当前资源里
    // 消失回落全部，高亮/过滤/播放目标都认它，不再高亮旧档、
    // 列表却按旧档过滤成空
    private func resolvedQualityTab(entries: [ResourceEntry]) -> String {
        if qualityTab == "全部" { return qualityTab }
        return entries.contains { $0.bucket == qualityTab } ? qualityTab : "全部"
    }
    // 大播放键将播目标（绿勾只认此一张）：显式选中（须在生效 tab
    // 内）> 生效 tab 内画质优先（同档比格式/大小）。旧版播放键认
    // 全区最优（不认 tab/选中）、绿勾每子组首卡各一张，必分叉。
    // 电视剧未选集时候选只认各线路首集（旧 firstPlayable 口径，
    // 不跳播中间集）；该池在生效 tab 内为空（如首集无 720、后面
    // 集有）才回落生效 tab 全池最优，不让有资源却无播放键。
    private var playTargetEntry: ResourceEntry? {
        if episodesLoading { return nil }
        let entries = resourceEntries
        let tab = resolvedQualityTab(entries: entries)
        let tabPool = tab == "全部" ? entries : entries.filter { $0.bucket == tab }
        if let id = selectedResourceId,
           let hit = tabPool.first(where: { $0.id == id }) {
            return hit
        }
        let firstEpPool = (selectedEpisode != nil || !item.isTV) ? tabPool
            : tabPool.filter { entry in
                guard let first = entry.source.episodes.first else { return false }
                return entry.episode.id == first.id && entry.episode.name == first.name
            }
        let pool = firstEpPool.isEmpty ? tabPool : firstEpPool
        var best: ResourceEntry?
        var bestRank = Int.max, bestFormat = Int.max, bestSize = -1.0
        for entry in pool {
            let rank = QualityBucket.rank(entry.bucket)
            let format = QualityBucket.formatRank(entry.source.name + " " + entry.episode.name)
            let size = QualityBucket.parseSize(entry.episode.name)
            if best == nil || rank < bestRank
                || (rank == bestRank && format < bestFormat)
                || (rank == bestRank && format == bestFormat && size > bestSize) {
                bestRank = rank; bestFormat = format; bestSize = size; best = entry
            }
        }
        return best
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
                // 切季加载期只骨架：旧季资源不展开、全部集数不刷屏，集数到齐按选中集过滤；
                // 骨架与资源小卡同形（150x70），不用选集骨架
                ResourceLineCardSkeleton()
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
                                            title: em.1.Name,
                                            path: em.0.name,
                                            source: em.0.name,
                                            desc: em.1.Name,
                                            badgeText: em.1.Name),
                                        selected: false,
                                        icon: "server.rack")
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
            // 同壳不同策·模块精选：网盘大组→档位子组全量分组，每子组默认
            // 精选最优 3，查看全部展开该组全量；电视剧未选集为全量不截断
            let pickedStrategy = selectedEpisode != nil || !item.isTV
            // 高亮认生效值不认旧 state；切 tab 清显式选中，绿勾/
            // 播放键改认新 tab 最优（同模块/猫源口径）
            let effectiveQualityTab = resolvedQualityTab(entries: resourceEntries)
            QualityTabBar(selected: Binding(
                get: { effectiveQualityTab },
                set: { qualityTab = $0; selectedResourceId = nil }),
                          counts: Dictionary(grouping: resourceEntries, by: \.bucket)
                              .mapValues(\.count))
            let tabEntries = effectiveQualityTab == "全部" ? resourceEntries
                : resourceEntries.filter { $0.bucket == effectiveQualityTab }
            // 绿勾只认大播放键将播目标一张（旧版每子组首卡各一张）
            let effectiveSelectedResourceId = playTargetEntry?.id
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
                            let baseShownEntries = (pickedStrategy && !expanded)
                                ? QualityBucket.pickTop3(subGroup.entries,
                                      bucket: { $0.bucket },
                                      size: { QualityBucket.parseSize($0.episode.name) },
                                      formatRank: { QualityBucket.formatRank($0.source.name + " " + $0.episode.name) })
                                : subGroup.entries
                            // 将播目标不在精选 3 内（sheet 选了第 4+ 条）：
                            // 顶替末位进屏，绿勾不许只存在于未渲染条目里
                            let shownEntries: [ResourceEntry] = {
                                guard pickedStrategy, !expanded,
                                      let selId = effectiveSelectedResourceId,
                                      let sel = subGroup.entries.first(where: { $0.id == selId }),
                                      !baseShownEntries.contains(where: { $0.id == selId }),
                                      !baseShownEntries.isEmpty else { return baseShownEntries }
                                return Array(baseShownEntries.dropLast()) + [sel]
                            }()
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
                                                    selected: effectiveSelectedResourceId == entry.id)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                        }
                                    }
                                    .padding(.trailing, 4)
                                    .horizontalScrollSnapLayout()
                                }
                                .horizontalScrollSnap()
                                .detailHorizontalBleed()
                            }
                        }
                    }
                }
            }
        }
        .resourceLineSheet($lineSheet)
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
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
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
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var similarSection: some View {
        Group {
            if !similar.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("相似作品").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(similar) { sim in
                                NavigationLink { TMDBDetailView(item: sim) } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        PosterImage(urlString: sim.posterURL)
                                            .frame(width: 110, height: 165)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                        Text(sim.displayTitle)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                        if !sim.year.isEmpty {
                                            Text(sim.year).font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 110, alignment: .leading)
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private func loadExtras() async {
        let kind = item.isTV ? "tv" : "movie"
        async let credits: TMDBCreditsResponse? = tmdbGet("\(kind)/\(item.tmdbId)/credits")
        async let images: TMDBImagesResponse? = tmdbGet("\(kind)/\(item.tmdbId)/images")
        async let similarResp: TMDBResponse? = tmdbGet("\(kind)/\(item.tmdbId)/similar")
        let c = await credits
        cast = (c?.cast ?? []).sorted { ($0.order ?? 999) < ($1.order ?? 999) }
        let im = await images
        stills = (im?.backdrops ?? []).compactMap { $0.file_path }
            .map { "https://image.tmdb.org/t/p/w780" + $0 }
        // 相似作品：TMDB similar 接口与 credits/images 同 key 同路；
        // 无 Key/接口空整段隐藏不占位；剔除自身、补 media_type 保身份
        let selfId = item.id
        similar = (await similarResp)?.results
            .map { var it = $0; if it.media_type == nil { it.media_type = kind }; return it }
            .filter { $0.id != selfId } ?? []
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
    @AppStorage("danmakuSize") private var danmakuSize = 18.0
    @AppStorage("danmakuOpacity") private var danmakuOpacity = 0.6 // 与 DanmakuController.defaultOpacity 一致（靠齐 Rex）
    @State private var danmakuProbeResult: String?
    @State private var danmakuProbing = false
    @AppStorage("showShortcuts") private var showShortcuts = false
    @AppStorage("chrome.showCast") private var showCastBtn = true
    @AppStorage("chrome.showDanmaku") private var showDanmakuBtn = true
    @AppStorage("chrome.showPiP") private var showPiPBtn = true
    @AppStorage("chrome.showTracks") private var showTracksBtn = true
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
                    Text("HDR10 默认转 SDR、杜比视界保留原样；播放中切换即时重路由。FSPlayer 已接正规色调映射（关 HDR 直出）；Aether/AVPlayer 为系统映射。")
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
                    Toggle("顶栏投屏按钮", isOn: $showCastBtn)
                    Toggle("顶栏弹幕按钮", isOn: $showDanmakuBtn)
                    Toggle("顶栏画中画按钮", isOn: $showPiPBtn)
                    Toggle("顶栏字幕/音轨按钮", isOn: $showTracksBtn)
                    Text("播放器按钮逐钮开关（靠齐 Rex）：关掉的按钮顶栏不再显示，功能仍在「更多」面板里。")
                        .font(.footnote).foregroundStyle(.secondary)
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
                if matchSection("字体库 小组件 榜单 画面 HDR 预缓冲 手势 锁定") {
                Section("画面 / 字体 / 组件") {
                    NavigationLink("播放与画面（HDR/预缓冲/手势）") { DeepSettingsView() }
                    NavigationLink("字体库") { FontLibraryView() }
                    NavigationLink("小组件") { WidgetsView() }
                    NavigationLink("榜单") { RankingView() }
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
                    .overlay(alignment: .bottom) { SlowLoadingOverlay(onRetry: { Task { await load() } }) }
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
                                                        .lineLimit(2).frame(width: 104, alignment: .leading)
                                                    if let y = item.ProductionYear {
                                                        Text(String(y)).font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .horizontalScrollSnapLayout()
                                }
                                .horizontalScrollSnap(inset: 16)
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
                                .background(typeFilter == t ? Theme.accent : Theme.accentSoft,
                                            in: Capsule())
                                .overlay(Capsule().stroke(typeFilter == t ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                .foregroundStyle(typeFilter == t ? .white : .primary)
                        }
                    }
                }
                .contentMargins(.horizontal, 16, for: .scrollContent) // chip 行不套吸附
                .padding(.top, 10)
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
                                .frame(maxWidth: .infinity)
                                .clipped()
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
    // 演员/相似（Emby People/Similar 接口，本地解码；Emby.swift
    // 模型未含 People 字段，本片不改该文件故在此补最小结构）
    @State private var embyPeople: [EmbyPersonEntry] = []
    @State private var embySimilar: [EmbyItem] = []
    @ObservedObject private var watchlist = WatchlistStore.shared
    private var client: EmbyClient { EmbyClient(server: server) }
    // 真实分辨率分档：有宽高字段按宽高判（裁切片高不足但宽达标仍算该档），
    // 文件名写 4K 实为 1080 的不再靠标签抢档；无宽高才回退标签分桶
    // 单一真源在 EmbyMediaSource.qualityRank：排序/Tab/筛选/卡面/切集共用
    private func variantRank(_ v: EmbyMediaSource) -> Int { v.qualityRank }
    // tab 生效值单一真源（同模块/猫源口径）：旧档位在当前版本里
    // 消失回落全部，高亮/过滤/播放目标都认它；切集旧 tab 残留
    // 旧版过滤成空列表、无高亮
    private var effectiveQualityTab: String {
        if qualityTab == "全部" { return qualityTab }
        return sortedVariants.contains { $0.qualityBucket == qualityTab }
            ? qualityTab : "全部"
    }
    /// 主播放钮将播目标（绿勾只认此一张）：显式选中（须在生效
    /// tab 内）> 生效 tab 内排序第一。旧版不认 tab：切到 720 tab
    /// 列表只剩 720，绿勾/播放键仍认 4K 首卡，绿勾不在屏必分叉
    private var chosenVariant: EmbyMediaSource? {
        let tab = effectiveQualityTab
        let pool = tab == "全部" ? sortedVariants
            : sortedVariants.filter { $0.qualityBucket == tab }
        return pool.first { $0.id == selectedVariantId } ?? pool.first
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
        DetailHost(backdropURL: client.imageURL(item: item, type: "Backdrop") ?? client.imageURL(item: item)) {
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
                                        .font(.headline).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 16)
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
                    if let overview = DetailIntroCleaner.clean(item.Overview, title: item.Name) {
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
                                            // 切季真重置 tab/选中（同模块/猫源口径）
                                            qualityTab = "全部"; selectedVariantId = nil
                                        }
                                        .font(.subheadline.weight((selectedSeason ?? seasonNumbers.first) == n ? .bold : .regular))
                                        .padding(.horizontal, 14).padding(.vertical, 7)
                                        .background((selectedSeason ?? seasonNumbers.first) == n ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.accentSoft), in: Capsule())
                                        .foregroundStyle((selectedSeason ?? seasonNumbers.first) == n ? .white : .primary)
                                        .overlay(Capsule().stroke((selectedSeason ?? seasonNumbers.first) == n ? Color.clear : Theme.chipBorder, lineWidth: 1))
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                }
                                .padding(.trailing, 4)
                            }
                            .detailHorizontalBleed()
                        }
                        // 段6 集数横滚，选中滚入视野
                        if loading && episodes.isEmpty {
                            EpisodeStillCardSkeleton()
                        } else if seasonEpisodes.isEmpty {
                            Text("暂无集数").font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(seasonEpisodes) { ep in
                                            Button {
                                                selectedEpisodeId = ep.Id
                                                // 切集真重置 tab/选中：旧档位在本集
                                                // 可能不存在，残留空列表/绿勾分叉
                                                qualityTab = "全部"; selectedVariantId = nil
                                            } label: {
                                                EpisodeStillCard(
                                                    imageURL: client.imageURL(item: ep),
                                                    fallbackURLStrings: [client.imageURL(item: item, type: "Backdrop"),
                                                                         client.imageURL(item: item)].compactMap { $0 },
                                                    fallbackEpisode: ep.IndexNumber,
                                                    badge: episodeLabel(ep),
                                                    title: ep.Name,
                                                    meta: embyEpisodeMeta(ep),
                                                    overview: DetailIntroCleaner.clean(ep.Overview, title: ep.Name),
                                                    progress: embyEpisodeProgress(ep),
                                                    selected: selectedEpisode?.Id == ep.Id)
                                            }
                                            .buttonStyle(PressableButtonStyle())
                                            .id(ep.Id)
                                        }
                                    }
                                    .padding(.trailing, 4)
                                    .horizontalScrollSnapLayout()
                                }
                                .defaultScrollAnchor(.leading)
                                .horizontalScrollSnap()
                                .detailHorizontalBleed()
                                // 初始定位同 TMDB 口径：首屏内不滚，
                                // 首屏外锚 leading 滚入，不居中推邻卡
                                .onAppear {
                                    if let id = selectedEpisode?.Id,
                                       let idx = seasonEpisodes.firstIndex(where: { $0.Id == id }),
                                       idx >= 2 {
                                        proxy.scrollTo(id, anchor: .leading)
                                    }
                                }
                                .onChange(of: selectedEpisodeId) { _, newId in
                                    guard let newId,
                                          let idx = seasonEpisodes.firstIndex(where: { $0.Id == newId }),
                                          idx >= 2 else { return }
                                    withAnimation { proxy.scrollTo(newId, anchor: .leading) }
                                }
                                // 切季复位:旧季offset保留新季从中段开始
                                .onChange(of: selectedSeason) { _, _ in
                                    if let first = seasonEpisodes.first {
                                        proxy.scrollTo(first.Id, anchor: .leading)
                                    }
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
                                // 高亮认生效值；切 tab 清显式选中，绿勾/
                                // 播放键改认新 tab 排序第一
                                QualityTabBar(selected: Binding(
                                    get: { effectiveQualityTab },
                                    set: { qualityTab = $0; selectedVariantId = nil }),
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
                                        ForEach(sortedVariants.filter { effectiveQualityTab == "全部" || $0.qualityBucket == effectiveQualityTab }) { variant in
                                            playCardLink(ep: ep, variant: variant)
                                        }
                                    } else {
                                        playCardLink(ep: ep)
                                    }
                                }
                                .padding(.trailing, 4)
                                .horizontalScrollSnapLayout()
                            }
                            .horizontalScrollSnap()
                            .detailHorizontalBleed()
                        }
                        .task(id: ep.Id) { await loadVariants(epId: ep.Id) }
                        .resourceLineSheet($lineSheet)
                    }
                    // 段8/9/10 演员/剧照/相似横滚：无数据整段隐藏
                    embyCastSection
                    embyStillsSection
                    embySimilarSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .detailPageWidth()
        }
        }
        .task { await loadEpisodes() }
        .task { await loadEmbyExtras() }
    }

    // MARK: Emby 演员/剧照/相似（数据面：People/Similar/BackdropImageTags）

    private struct EmbyPersonEntry: Decodable, Identifiable {
        var Id: String
        var Name: String
        var Role: String?
        var type: String?
        var PrimaryImageTag: String?
        var id: String { Id }
        enum CodingKeys: String, CodingKey {
            case Id, Name, Role, PrimaryImageTag
            case type = "Type"
        }
    }
    private struct EmbyPeopleResponse: Decodable {
        var People: [EmbyPersonEntry]?
    }

    /// EmbyClient.request 为 private 且 Emby.swift 不在本片范围：
    /// 用其公开 normalizedBase + playbackHeaders（含 X-Emby-Token）
    /// 组同鉴权 GET，不另存 token。失败静默整段隐藏（非主链）。
    private func embyGet<T: Decodable>(_ path: String) async -> T? {
        guard let url = URL(string: client.normalizedBase + path) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        for (k, v) in client.playbackHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func embyEnc(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private func loadEmbyExtras() async {
        let uid = embyEnc(server.userId)
        let iid = embyEnc(item.Id)
        async let people: EmbyPeopleResponse? =
            embyGet("/Users/\(uid)/Items/\(iid)?Fields=People")
        async let similar: EmbyItemsResponse? =
            embyGet("/Items/\(iid)/Similar?userId=\(uid)&Limit=20"
                    + "&Fields=Overview,ProductionYear,CommunityRating")
        let p = await people
        embyPeople = (p?.People ?? []).filter {
            $0.type == "Actor" || $0.type == "Director" || $0.type == nil
        }
        let selfId = item.Id
        embySimilar = (await similar)?.Items.filter { $0.Id != selfId } ?? []
    }

    private var embyCastSection: some View {
        Group {
            if !embyPeople.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("演员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 18) {
                            ForEach(embyPeople) { person in
                                NavigationLink { PersonView(name: person.Name) } label: {
                                    VStack(spacing: 8) {
                                        ZStack {
                                            Circle().fill(Color.gray.opacity(0.15))
                                                .frame(width: 76, height: 76)
                                            if let tag = person.PrimaryImageTag {
                                                PosterImage(urlString: client.normalizedBase
                                                    + "/Items/\(embyEnc(person.Id))/Images/Primary"
                                                    + "?maxWidth=200&tag=\(embyEnc(tag))")
                                                    .frame(width: 76, height: 76)
                                                    .clipShape(Circle())
                                            } else {
                                                Image(systemName: "person.fill")
                                                    .font(.title2)
                                                    .foregroundStyle(.gray.opacity(0.5))
                                            }
                                        }
                                        Text(person.Name).font(.caption)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).frame(width: 84)
                                        if let role = person.Role, !role.isEmpty {
                                            Text(role).font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1).frame(width: 84)
                                        }
                                    }
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var embyStillsSection: some View {
        Group {
            // 剧照=Backdrop 多图；只有 1 张即头图本身，整段隐藏不重复
            let tags = item.BackdropImageTags ?? []
            if tags.count >= 2 {
                VStack(alignment: .leading, spacing: 14) {
                    Text("剧照").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(Array(tags.enumerated()), id: \.offset) { idx, tag in
                                PosterImage(urlString: client.normalizedBase
                                    + "/Items/\(embyEnc(item.Id))/Images/Backdrop/\(idx)"
                                    + "?maxWidth=900&tag=\(embyEnc(tag))")
                                    .frame(width: 240, height: 135)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
    }

    private var embySimilarSection: some View {
        Group {
            if !embySimilar.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    Text("相似作品").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(embySimilar) { sim in
                                NavigationLink {
                                    EmbyDetailView(server: server, item: sim)
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        PosterImage(urlString: client.imageURL(item: sim))
                                            .frame(width: 110, height: 165)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                        Text(sim.Name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                        if let y = sim.ProductionYear {
                                            Text(String(y)).font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(width: 110, alignment: .leading)
                                }
                                .buttonStyle(PressableButtonStyle())
                            }
                        }
                        .padding(.trailing, 4)
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                    .detailHorizontalBleed()
                }
            }
        }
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
                .font(.headline).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 16)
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
                // sheet 全量版本可跨 tab 选：选中后 tab 回全部，
                // 保绿勾=将播目标且在屏（不回全部则选中在 tab 外，
                // chosenVariant 回落 tab 首卡，绿勾与 sheet 选中分叉）
                onSelect: { selectedVariantId = $0.id; qualityTab = "全部" },
                destination: { opt in
                    AnyView(playerPage(ep: ep,
                                       mediaSourceId: opt.id == "default" ? nil : opt.id))
                })
        } label: {
            ResourceLineCard(option: option,
                             // 绿勾只认将播目标一张；默认单卡（版本未拉到）
                             // 即将播默认版本，恒绿勾不认旧集残留版本表
                             selected: variant == nil
                                 || chosenVariant?.id == option.id)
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
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod,
                                                          isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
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
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod,
                                                          isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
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
                                                          diag: "\(r.candidateLabel) HTTP\(r.probeStatus)", playMethod: r.playMethod,
                                                          isDolbyVision: r.isDolbyVision, isHDR10: r.isHDR10)
                             })
        }
    }

    // 选集卡元信息：时长（RunTimeTicks）+ 续播/已看完。Emby 集
    // 日期（PremiereDate）现行 EmbyItem 未解码、episodes 请求 Fields
    // 未带，属 Emby.swift 分区残留，本片不编造日期。
    private func embyEpisodeMeta(_ ep: EmbyItem) -> String? {
        var parts: [String] = []
        if let ticks = ep.RunTimeTicks, ticks > 0 {
            parts.append("\(max(1, Int(ticks / 600_000_000))) 分钟")
        }
        if ep.UserData?.Played == true {
            parts.append("已看完")
        } else if ep.serverResumeSeconds > 0 {
            parts.append("看到 \(max(1, Int(ep.serverResumeSeconds / 60))) 分钟")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func embyEpisodeProgress(_ ep: EmbyItem) -> Double? {
        if ep.UserData?.Played == true { return 1 }
        if let pct = ep.UserData?.PlayedPercentage, pct > 0 {
            return min(1, pct / 100)
        }
        if ep.serverResumeSeconds > 0, let ticks = ep.RunTimeTicks, ticks > 0 {
            return min(1, ep.serverResumeSeconds / (Double(ticks) / 10_000_000))
        }
        return nil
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
    // Emby 选中版本流内 HDR 标记随取流透传路由（杜比回 Aether/HDR10 进 FS）
    var isDolbyVision = false
    var isHDR10 = false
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
    var isLiveInput = false // 入口显式直播（猫源按 URL 形态传）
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
    // 本集显性手动选择的作用域 URL：切集/切档即失效（粘性偏好仍跨集，
    // 但身份压粘性）。旧版 manualKernelSelected+kernel 跨集不失效，
    // SDR 集手动 FS 带进杜比集进 FS、手动 Aether 带进 HDR 集不转 SDR
    @State private var manualKernelScope: String? = nil
    @State private var stickinessSuppressed = false
    @State private var probeGeneration = 0
    @State private var resolveGeneration = 0
    @State private var probeDolbyURL: String? = nil
    @State private var probeHDRURL: String? = nil  // 流内 PQ 实锤身份（与怪流 autoFSURL 分开，失败回 Aether）
    // Emby 服务端流内标记身份（取流透传，按 URL 记）：杜比回 Aether、
    // HDR10 进 FS。旧版标记只进资源卡徽标，Emby 写死 FS 起始把
    // 杜比源也送进 FS（免费版 P5 不支持，监工 FAIL）。
    @State private var embyDolbyURL: String? = nil
    @State private var embyHDRURL: String? = nil
    // Emby 服务端身份已核 URL（两标记皆 false = 服务端判 SDR/无 HDR）：
    // 与猫源/直链「身份未知」区分，Emby 直达 FS 不被预探挡起播；
    // 后台预探仍跑，探到杜比/HDR 与服务端矛盾时以流内实锤纠正
    @State private var serverIdentityURL: String? = nil
    @State private var preloadedDolby = false
    @State private var preloadedHDR = false
    private func applyEmbyHDRFlags(url: String, dolby: Bool, hdr: Bool) {
        embyDolbyURL = dolby ? url : nil
        embyHDRURL = hdr && !dolby ? url : nil
        serverIdentityURL = embyServer != nil ? url : nil
        if dolby || hdr {
            NSLog("[HDR] emby stream dolby=%@ hdr10=%@", dolby ? "yes" : "no", hdr ? "yes" : "no")
        }
    }
    @State private var hdrNameRefutedURL: String? = nil  // 名称标 HDR 但流内实锤 SDR：纠回，名称只临时起始
    // 同 App 路：宿主观察 HDR 开关，切换即时重算身份路由，
    // 旧版直读 UserDefaults 不触发 body 重算、切开关无变化
    @AppStorage(SettingsKey.hdrToSDR) private var hdrToSDRSetting = true
    @State private var lastGoodSampleTime: Double? = nil
    @State private var lastGoodSampleWall: Date? = nil
    @State private var recordedGoodKey: String? = nil
    @State private var goodBaselineKey: String? = nil
    @State private var goodBaselineTime: Double = 0
    @State private var goodBaselineWall: Date? = nil
    // 直连页 isLive 不靠标题/集数猜（含「直播」二字的片名会误判）：
    // 入口显式 isLiveInput，或预探实锤 HLS 直播清单（无 ENDLIST，
    // StreamProbe.isLiveHLS）按 URL 记账翻直播；下方 onTime/startAt/
    // 四分支集表已按 !isLive 守卫，翻转即全链生效。
    @State private var detectedLiveURL: String? = nil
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
        // 猫源线路名（progressKey cat|站|id|线路）带格式标记时一并认：
        // 旧版只认集名+档位，线路标「杜比/HDR」而集名无标记整批漏判
        let linePart = progressKey.hasPrefix("cat|")
            ? progressKey.split(separator: "|", omittingEmptySubsequences: false)
                .dropFirst(3).joined(separator: "|") : ""
        return epPart + " " + linePart + " "
            + (activeVariantLabels.indices.contains(variantIndex ?? startVariant)
            ? activeVariantLabels[variantIndex ?? startVariant] : "")
    }
    // 内容身份（单一真源 QualityBucket.resolveHDRIdentity）：名称+
    // Emby 服务端+流内预探合并，杜比 > HDR10。路由/回退/粘性/卡顿
    // 记忆全部只认此结论，不再各拼布尔。
    private var hdrIdentity: QualityBucket.HDRContentIdentity {
        QualityBucket.resolveHDRIdentity(
            name: formatName,
            serverDolby: embyDolbyURL == activeURL,
            serverHDR: embyHDRURL == activeURL,
            probeDolby: probeDolbyURL == activeURL,
            probeHDR: probeHDRURL == activeURL,
            nameRefuted: hdrNameRefutedURL == activeURL)
    }
    // 杜比身份含直播（名称/服务端可判）：杜比永不自动进 FS/重封装，
    // 只让本集显性手动选择（explicitManualSelection）
    private var isDolbyContent: Bool { hdrIdentity == .dolbyVision }
    private var isHDR10Content: Bool { !isLive && hdrIdentity == .hdr10 }
    // 本集显性手动选择（菜单当场选、作用域=本 URL）：自动路由/身份
    // 路由/自动回退不覆盖；跨集带入的只是粘性，身份压粘性
    private var explicitManualSelection: Bool {
        manualKernelSelected && manualKernelScope == activeURL
    }
    // 起始内核优先序：身份（杜比 Aether / HDR10 FS 转 SDR）> 粘性
    // （手动或自动）> Emby 写死 FS 起始 > 设置默认 > 卡顿记忆。
    // 身份压手动粘性：SDR 集手动选过 FS/Aether，同剧杜比/HDR 集按
    // 身份走；本集显性手动由 kernel 状态+explicitManualSelection 守，
    // 不经此函数（kernel 非 nil 时 effectiveStartKernel 不被采用）。
    private var effectiveStartKernel: String {
        if isDolbyContent { return "aether" }
        if isHDR10Content && hdrToSDRSetting
            && fsFailedURL != activeURL { return "fsplayer" }
        // 设置原样 HDR 全回 Aether（用户拍板）：身份同样压粘性与
        // Emby 写死 FS 起始，旧版原样仍落 FS（监工 FAIL）。怪流
        // HDR 原样由预探 autoFS 搭车 FS 直出（allowDirect=原样），
        // Aether 失败回退落 AV 原样路，均不经此起始分支
        if isHDR10Content { return "aether" }
        if let sticky = KernelStickiness.preferred(line: stickinessLine) {
            return sticky.kernel
        }
        // Emby 直达 FS（用户拍板不再猜取流形态）：卡顿记忆不压过 FS 起始，手动切走仍可
        if startKernel == "fsplayer" { return "fsplayer" }
        // 设置默认内核（P1-5）：auto=Aether 起始+预探路由，其余直达所选内核
        let userDefault = UserDefaults.standard.string(forKey: SettingsKey.defaultKernel) ?? "auto"
        let base = userDefault == "auto" ? startKernel : userDefault
        // 卡顿记忆只跳坏内核且不选身份禁区：杜比禁 FS/重封装、HDR10
        // 转 SDR 时禁非 FS（身份分支在上已定案，此处为防改序的兜底）
        let avoiding: Set<String> = isDolbyContent ? ["fsplayer", "remux"]
            : (isHDR10Content && hdrToSDRSetting
               ? ["aether", "avplayer", "remux"] : [])
        if let stall = StallMemory.preferredKernel(line: stallLine, selected: base,
                                                   avoiding: avoiding) {
            return stall
        }
        return base
    }
    private var autoRouteEligible: Bool {
        // 怪流自动路由资格：手动粘性/本集显性手动挡怪流直达 FS；
        // 身份路由与身份预探不看此资格（见 hdrRoutedFS/probe task）
        KernelStickiness.preferred(line: stickinessLine)?.manual != true
            && !explicitManualSelection
            && (kernel == "auto" || kernel == nil)
    }
    private var useRemux: Bool {
        // 本 URL 重封装已失败过不再自动进（P0-1）；手动菜单再选 remux 时
        // 各 setter 清 remuxFailedURL，手动重试仍可进。杜比身份禁重封装
        // （DV 被拆流丢配置）、HDR10 转 SDR 时 FS 优先于重封装，
        // 均只让本集显性手动选择
        (kernel ?? effectiveStartKernel) == "remux" && remuxFailedURL != activeURL
            && (explicitManualSelection
                || (!isDolbyContent && !hdrRoutedFS))
    }
    // 当前实际在播内核（成功记粘性用）：auto 归一 aether
    private var actualKernel: String {
        if useRemux { return "remux" }
        if useFS { return "fsplayer" }
        let k = kernel ?? effectiveStartKernel
        if dolbyRoutedAether { return "aether" }
        return (k == "aether" || k == "auto") ? "aether" : "avplayer"
    }
    // HDR10 身份直达 FS 转 SDR：压粘性/自动回退留下的 kernel 状态
    // （Aether/AV/重封装），只让本集显性手动、设置关、FS 已失败本 URL
    private var hdrRoutedFS: Bool {
        isHDR10Content && hdrToSDRSetting
            && !explicitManualSelection
            && fsFailedURL != activeURL
    }
    // 杜比身份路由 Aether：压粘性 FS/重封装与自动回退状态，只让本集
    // 显性手动；Aether 已自动失败降 AV 后 kernel=avplayer 不再弹回
    // Aether 成环（AV 杜比路为失败终点）
    private var dolbyRoutedAether: Bool {
        isDolbyContent && !explicitManualSelection && kernel != "avplayer"
    }
    private var useFS: Bool {
        // 杜比永不自动进 FS、FS 已失败本 URL 不再自动进，均只让本集
        // 显性手动选择（菜单当场选 FS 重试清 fsFailedURL）
        (explicitManualSelection || (!isDolbyContent && fsFailedURL != activeURL))
            && ((kernel ?? effectiveStartKernel) == "fsplayer" || hdrRoutedFS
            || (!isLive && autoRouteEligible && autoFSURL != nil && autoFSURL == activeURL
                && fsFailedURL != activeURL))
    }
    private var probePending: Bool {
        // 身份未知且非 Emby 服务端已核：等预探定案再起播，防杜比先
        // 进 FS/重封装、HDR 先进 Aether/AV 过亮后才被预探纠正。
        // 名称/服务端身份已定、Emby 已核 SDR、本集显性手动、直播不挡；
        // 预探 8 秒封顶且有跳过出口。旧版只挡 Aether/auto 起始，
        // 粘性/卡顿/默认 FS·重封装·AV 起始身份未知直接起播（监工 FAIL）
        !isLive && !explicitManualSelection
            && hdrIdentity == .unknown
            && serverIdentityURL != activeURL
            && validURL != nil && probeDoneURL != activeURL
            // 先起播（监工FAIL:探测整段挡起播黑屏干等）：起始
            // Aether/auto 对杜比/HDR 均安全，先播、预探后台跑，
            // 身份回来再路由切 FS；只有起始 FS/重封装/AV（杜比
            // 进错内核风险）才等探测定案
            && ["fsplayer", "remux", "avplayer"].contains(kernel ?? effectiveStartKernel)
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
    private var isLive: Bool { isLiveInput || detectedLiveURL == activeURL }
    // 直播底栏误显选集：四内核分支统一在宿主边界清集表/下一集，
    // 不靠各内核 overlay 自觉隐藏（isLiveInput 接线后即生效）
    private var branchEpisodeTitles: [String] { isLive ? [] : episodeTitles }
    private var branchOnNext: (() -> Void)? {
        (!isLive && curEp + 1 < episodeTitles.count)
            ? { selectEpisode(curEp + 1) } : nil
    }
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
        // 身份是内容事实，手动选内核不清身份：旧版清 probeDolby/HDR，
        // 手动 Aether 失败后自动回退认不出杜比又送进 FS、手动 FS 失败
        // 认不出 HDR 降重封装。选「自动」才清身份重探（下方分支）
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        if k == "auto" {
            KernelStickiness.clear(line: stickinessLine)
            manualKernelSelected = false
            manualKernelScope = nil
            stickinessSuppressed = true
            probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
            probeDoneURL = nil
            probeGeneration += 1
        } else {
            manualKernelSelected = true
            manualKernelScope = activeURL
            stickinessSuppressed = false
            if !isLive {
                KernelStickiness.recordGood(line: stickinessLine, kernel: k, manual: true)
            }
        }
        kernel = k
    }
    // 切集/切档：本集显性手动与自动回退 kernel 状态一并失效，下一集/
    // 下一档重新按身份>粘性定案（粘性偏好本身跨集保留）。直播不重置
    // 手动（直播无集身份路由，手动选择带到下一档）
    private func resetKernelForContentSwitch() {
        guard !isLive else { return }
        kernel = nil
        manualKernelSelected = false
        manualKernelScope = nil
    }
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 退出只淡出+微缩：旧版页内自锚 matchedGeometry（锚点在
            // 本页 ZStack 内、整页又绑同一 id）旋转退出时双份播放层
            // 并排（2026-12-21 录屏 79-80s 实锤），撤 matched 只留淡出
            if let resolveError {
                resolveErrorOverlay(resolveError)
            } else if resolvingEpisode {
                // 解析黑屏出口真接线：重试=同集重走 selectEpisode
                // （resolveGeneration 递增作废旧回包），返回=closeDirect
                PlayerLoadingView(title: activeTitle, stage: "切集取流中…",
                                  poster: historyPoster, timeout: 15, onCancel: { closeDirect() },
                                  onRetry: { selectEpisode(curEp) })
            } else if resolveInitialURL != nil && !initialResolved {
                PlayerLoadingView(title: activeTitle, stage: initialDiag.isEmpty ? "向服务器取流…" : initialDiag,
                                  poster: historyPoster, timeout: 15, onCancel: { closeDirect() },
                                  onRetry: { initialRetryGeneration += 1 })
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
            // 探测/取流期撤锁钮+边缘条（同 App 路；录屏左侧锁钮悬空）
            if validURL != nil, resolveError == nil, !probePending, !resolvingEpisode,
               initialResolved || resolveInitialURL == nil { PlayerLockOverlay() }
        }
        .scaleEffect(exitingPlayer ? 0.96 : 1)
        .opacity(exitingPlayer ? 0 : 1)
        .clipShape(RoundedRectangle(cornerRadius: exitingPlayer ? 16 : 0))
        .animation(Theme.Motion.drawer, value: showDanmakuPanel)
        // 弹幕面板信号给 PlayerLockOverlay 撤边缘条/锁定钮；独立
        // source="danmaku" 不与 av 共用防互相覆盖。onAppear 补发当前态
        // （同 App 路）：overlay 条件重挂时 onChange 不触发（片②残留）
        .onAppear { PlayerPanelSignal.post(source: "danmaku", open: showDanmakuPanel) }
        .onChange(of: showDanmakuPanel) { open in
            PlayerPanelSignal.post(source: "danmaku", open: open)
        }
        // 方向宿主层：挂直连页外层，切集/切内核只换内层视图不触发方向退出
        .playerOrientation(isLive: isLive)
        .statusBarHidden(true) // 直连/猫源/Emby 同模块路藏状态栏（录屏浅灰条）
        .navigationTitle(activeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { recordHistory(ep: curEp) }
        // 换 URL（切集 resolve 回包/切清晰度/重取链）清预探残留，旧集 autoFS 不串新集
        .onChange(of: activeURL) { _ in autoFSURL = nil; detectedLiveURL = nil }
        .onDisappear {
            PlayerPanelSignal.post(source: "danmaku", open: false)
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
                applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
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
        // 身份预探不看自动路由资格：手动粘性/默认 FS·AV·重封装起始时
        // 旧版不预探，流内杜比/HDR 身份永远未知，粘性与自动回退把杜比
        // 送进 FS、HDR 留在 Aether 过亮（监工 FAIL）。本集显性手动时
        // 预探只记身份供失败回退，不覆盖手动选择（路由层守卫）
        .task(id: activeURL + "|probe|\(probeGeneration)") {
            guard !isLive, let url = validURL else { return }
            // 按进入时的原始串记账：activeURL 与 url.absoluteString 编码形态可能不同，
            // 旧版拿两者互比会把结果丢掉、probePending 永不解除
            let target = activeURL
            let gen = probeGeneration
            let hdrs = activeHeaders
            let r = await StreamProbe.probe(url: url, headers: hdrs, isLive: isLive)
            // 跳过探测（probeDoneURL 已置）后预探回来仍记身份，只是不再
            // 挡起播；代次/URL/headers 变了才丢弃
            guard activeURL == target,
                  gen == probeGeneration, activeHeaders == hdrs else { return }
            if let size = r.videoSize {
                OrientationResolver.autoRotateIfEnabled(videoSize: size, isLive: isLive)
            }
            NSLog("[HDR] probe basis=%@ conclusive=%@ hdr=%@ dolby=%@ nameHDR=%@",
                  r.hdrBasis, r.hdrConclusive ? "yes" : "no",
                  r.isHDR10 ? "yes" : "no", r.isDolbyVision ? "yes" : "no",
                  QualityBucket.isHDR10Name(formatName) ? "yes" : "no")
            if r.hdrConclusive, !r.isHDR10, !r.isDolbyVision,
               embyHDRURL != target, embyDolbyURL != target {
                hdrNameRefutedURL = target
            }
            if r.isDolbyVision {
                probeDolbyURL = target
                probeHDRURL = nil
                autoFSURL = nil
            } else {
                // HDR 身份无条件记账（怪流 useRemux 也不丢）：设置原样
                // 时旧版不记，FS 失败 wasHDR=false 降重封装而非 Aether；
                // 路由才看设置与显性手动
                if r.isHDR10 { probeHDRURL = target }
                // 怪流搭车与 HDR 路由独立判定（旧 else-if 吞怪流：
                // HDR+怪流在设置原样时 autoFS 不置，怪容器
                // 留 Aether 黑屏）。转 SDR 走 hdrRoutedFS 已覆盖，
                // autoFS 只补怪流形态救场（原样时 FS 直出不转色）
                if r.useRemux, autoRouteEligible {
                    autoFSURL = target
                } else if r.isHDR10, QualityBucket.hdrRouteFSEnabled,
                          !explicitManualSelection {
                    autoFSURL = target
                }
            }
            // HLS 直播清单实锤（无 ENDLIST）：翻直播形态，四分支集表/
            // 下一集/进度/方向同帧按 isLive 守卫，不靠标题集数猜。
            if r.isLiveHLS == true {
                detectedLiveURL = target
                NSLog("[Live] direct detected basis=%@", r.liveBasis)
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
                    PlayerLoadingView(title: activeTitle, stage: "探测流形态…",
                                      poster: historyPoster, timeout: 8,
                                      onCancel: { closeDirect() },
                                      onRetry: { probeGeneration += 1 },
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
                                        manualKernelScope = nil
                                        // HDR10 身份重封装失败进 FS 转 SDR（FS 未失败时）；
                                        // 杜比回 Aether；其余自动链 FS 已失败过落 AV 防互踢
                                        kernel = hdrRoutedFS ? "fsplayer"
                                            : (fsFailedURL == activeURL && !isDolbyContent && !isHDR10Content
                                               ? "avplayer" : "aether")
                                    },
                                    // P1-播13 签名过期 403/410：有取流回调才
                                    // 重新取链，无回调走错误页明示过期
                                    onExpiredLink: (resolveEpisodeURL != nil
                                        || (resolveInitialURL != nil && curEp == startEpisode))
                                        ? { reResolveCurrentLink() } : nil,
                                    progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                                    episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                                    onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                    variantLabels: activeVariantLabels,
                                    currentVariant: variantIndex ?? startVariant,
                                    onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                        resetKernelForContentSwitch()
                                        variantIndex = idx
                                        directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                        goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                                        if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                    } : nil,
                                    onNext: branchOnNext)
                        .id(activeURL + "|remux|\(curEp)")
                        .ignoresSafeArea()
    }

    @ViewBuilder private func fsBranch(url: URL) -> some View {
                    makeFSPlayerTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                        onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            resetKernelForContentSwitch()
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: branchOnNext,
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
                            // 先捕获身份再写失败位（写完 hdrRoutedFS 恒 false）；
                            // FS 内检出杜比（reason 前缀）补记身份，落 AV 杜比路
                            if reason.hasPrefix("dolby-vision-in-fs") {
                                probeDolbyURL = activeURL
                                probeHDRURL = nil
                            }
                            let wasHDR = isHDR10Content
                            let wasDolby = isDolbyContent
                            let dest = wasDolby ? "avplayer"
                                : ((wasHDR || remuxFailedURL == activeURL)
                                   ? "aether" : "remux")
                            fsFailedURL = activeURL
                            StallMemory.record(line: stallLine, badKernel: "fsplayer")
                            KernelStickiness.recordBad(line: stickinessLine, kernel: "fsplayer")
                            manualKernelSelected = false  // 自动降档后的成功不冒充手动选择
                            manualKernelScope = nil
                            NSLog("[HDR] FS fail ep=%d hdr=%@ dolby=%@ reason=%@ -> %@",
                                  curEp, wasHDR ? "yes" : "no",
                                  wasDolby ? "yes" : "no", reason, dest)
                            kernel = dest
                        },
                        progressKey: (progressKey.isEmpty ? "direct|\(title)|\(urlString)" : progressKey) + "|\(curEp)",
                        allowDolbyVision: explicitManualSelection)
                        .id(activeURL + "|fsplayer|\(curEp)")
                        .onAppear { NativePiPSession.shared.takeover(except: nil) }
                        .ignoresSafeArea()
    }

    @ViewBuilder private func aetherBranch(url: URL) -> some View {
                    makeAetherTrialView(
                        url: url, headers: activeHeaders,
                        onClose: { closeDirect() },
                        onFullscreen: { OrientationResolver.toggleFullscreen() },
                        title: activeTitle, episodeNames: branchEpisodeTitles, currentEpisode: curEp,
                        onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                        variantLabels: activeVariantLabels, currentVariant: variantIndex ?? startVariant,
                        onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                            resetKernelForContentSwitch()
                            variantIndex = idx
                            directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                            goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                            probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                            if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                        } : nil,
                        onNext: branchOnNext,
                        isLive: isLive, currentKernel: dolbyRoutedAether ? "aether" : (kernel ?? effectiveStartKernel),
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
                            manualKernelScope = nil
                            // 杜比自动回退不进FS（监工FAIL）：Aether失败落AV杜比路；
                            // HDR 设置原样同样不进 FS（旧版回退不查设置，
                            // 原样集被送 FS），落 AV 原样路；转 SDR 才进 FS
                            kernel = isDolbyContent ? "avplayer"
                                : (isHDR10Content && !QualityBucket.hdrRouteFSEnabled
                                   ? "avplayer"
                                   : (fsFailedURL != activeURL ? "fsplayer"
                                      : (isHDR10Content ? "avplayer"
                                         : (remuxFailedURL != activeURL ? "remux" : "avplayer"))))
                        },
                        autoBlackScreenSwitch: autoRouteEligible && !isDolbyContent && fsFailedURL != activeURL,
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
                                        manualKernelScope = nil
                                     // HDR10 身份 AV 失败进 FS 转 SDR；链尾 FS/重封装都
                                     // 失败过停错误页手动选，不回 Aether 互踢
                                     if hdrRoutedFS {
                                         kernel = "fsplayer"
                                     } else if !(fsFailedURL == activeURL && remuxFailedURL == activeURL) {
                                         kernel = "aether"
                                     }
                                 },
                                 episodeNames: branchEpisodeTitles,
                                 currentEpisode: curEp,
                                 onSelectEpisode: branchEpisodeTitles.isEmpty ? nil : { idx in selectEpisode(idx) },
                                 variantLabels: activeVariantLabels,
                                 currentVariant: variantIndex ?? startVariant,
                                 onSelectVariant: activeVariantURLs.count > 1 ? { idx in
                                     resetKernelForContentSwitch()
                                     variantIndex = idx
                                     directDuration = nil; directDurationURL = nil; directDurationFailedAt = nil
                                     goodBaselineKey = nil; recordedGoodKey = nil; lastGoodSampleTime = nil
                                     probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                                     if activeVariantURLs.indices.contains(idx) { currentURL = activeVariantURLs[idx] }
                                 } : nil,
                                 onNext: branchOnNext,
                                 isLive: isLive,
                                 // 直连页无分离音轨，AV 失败手动出口与自动降档同路：切 Aether
                                 fallbackLabel: "切 Aether 播放",
                                 onErrorFallback: {
                                     StallMemory.clear(line: stallLine, ifBadKernel: "aether")
                                     manualKernelSelected = true
                                     manualKernelScope = activeURL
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
                // 身份路由（HDR→FS/杜比→Aether）成功不记跨集粘性：
                // 旧版 HDR 集 FS 成功钉粘性，下一 SDR 集被带进 FS、
                // 杜比集 Aether 成功钉粘性压后续集（身份虽压粘性，
                // SDR 集无身份纠正）。本集显性手动成功仍记手动粘性
                if explicitManualSelection || !(hdrRoutedFS || dolbyRoutedAether) {
                    KernelStickiness.recordGood(line: stickinessLine, kernel: k,
                                                manual: explicitManualSelection && kernel == k)
                }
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
        if playing { OrientationResolver.reassertOnFirstFrame() }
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
                        probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                        applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                        currentURL = r.url
                        if manualKernelSelected { manualKernelScope = r.url }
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
                    probeDoneURL = nil; probeGeneration += 1; autoFSURL = nil; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil; embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
                    applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                    currentURL = r.url
                    if manualKernelSelected { manualKernelScope = r.url }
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
            var resolvedDolby = false
            var resolvedHDR = false
            if let resolveEpisodeURL {
                // 预载失败静默（不打断正片），切集时现取并诊断上屏
                if let r = try? await resolveEpisodeURL(next) {
                    resolved = r.url
                    resolvedSession = r.playSessionId
                    resolvedMediaSource = r.mediaSourceId
                    resolvedHdrs = r.headers
                    resolvedLabels = r.variantLabels
                    resolvedURLs = r.variantURLs
                    resolvedDolby = r.isDolbyVision
                    resolvedHDR = r.isHDR10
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
            preloadedDolby = resolvedDolby
            preloadedHDR = resolvedHDR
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
        let cachedDolby = cachedPreload != nil && preloadedDolby
        let cachedHDR = cachedPreload != nil && preloadedHDR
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
        resetKernelForContentSwitch()
        goodBaselineKey = nil; recordedGoodKey = nil
        lastGoodSampleTime = nil; lastGoodSampleWall = nil
        probeDoneURL = nil; probeGeneration += 1; probeDolbyURL = nil; probeHDRURL = nil; hdrNameRefutedURL = nil
        embyDolbyURL = nil; embyHDRURL = nil; serverIdentityURL = nil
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
            applyEmbyHDRFlags(url: cachedPreload, dolby: cachedDolby, hdr: cachedHDR)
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
                        applyEmbyHDRFlags(url: r.url, dolby: r.isDolbyVision, hdr: r.isHDR10)
                        currentURL = r.url
                        if manualKernelSelected { manualKernelScope = r.url }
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
    @AppStorage("gesture.doubleTap") private var gestureDoubleTap = true
    @AppStorage("gesture.brightnessVolume") private var gestureBrightnessVolume = true
    @AppStorage("gesture.horizontalSeek") private var gestureHorizontalSeek = true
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
            // 解析/加载整页黑底自带：旧版靠宿主垫黑，宿主白底时上半
            // 画面黑、下半白（直播解析半屏黑白）；本页不依赖宿主
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                NativePlayerLayerView(coordinator: coordinator)
                    .id(url.absoluteString)
                    .background(Color.black)
                    .clipped()
                    .frame(width: videoRotation % 180 == 0 ? geo.size.width : geo.size.height,
                           height: videoRotation % 180 == 0 ? geo.size.height : geo.size.width)
                    .rotationEffect(.degrees(Double(videoRotation)))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            // 手势只挂画面层（与 Aether 页同口径）：旧版挂整个 ZStack，
            // 双击/单击 exclusive 手势与控制层按钮抢点按，点了没反应。
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded {
                guard gestureDoubleTap else { return }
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
                            if isLive || !gestureHorizontalSeek { return }
                            if dragStartTime == nil { dragStartTime = coordinator.currentTime }
                            let delta = Int(dx / 10)
                            // 提示落点与 seek 钳制同口径（已产出范围），不提示假落点
                            var target = max(0, (dragStartTime ?? 0) + delta)
                            let end = coordinator.seekableEnd
                            if end > 0 { target = min(target, max(0, Int(end) - 1)) }
                            seekHint = "\(delta >= 0 ? "+" : "")\(delta)s  \(fmt(target)) / \(coordinator.totalTime > 0 ? fmt(coordinator.totalTime) : "--:--")"
                        } else if !gestureBrightnessVolume {
                            return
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
            // 与 RexOverlay.loadingLayer 去重：控制层显时 Rex 层出
            // 文案+出口钮，本层只在控制层隐藏时兜底文案（旧版两层
            // 菊花/文案同屏叠双份）
            // 兜底放宽:续播pos>0未出首帧/中途缓冲冻结+控制层隐藏
            // 旧条件(currentTime==0)全漏,纯黑无反馈(f7)
            if coordinator.errorText == nil && showControls == false
                && (coordinator.naturalSize == .zero || coordinator.isWaiting) {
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
                           hasEpisodes: !isLive && !episodeNames.isEmpty,
                           hasVariants: variantLabels.count > 1,
                           variantLabel: variantLabels.indices.contains(currentVariant)
                               ? variantLabels[currentVariant] : "清晰度",
                           onNext: isLive ? nil : onNext,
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
        // 面板/倍速开合信号给宿主 PlayerLockOverlay：面板开时宿主
        // 边缘条/锁定钮撤下，不压右抽屉面板（同 FSKit 口径）
        .onChange(of: panel) { _ in
            PlayerPanelSignal.post(source: "av", open: panel != nil || speedOpen)
        }
        .onChange(of: speedOpen) { _ in
            PlayerPanelSignal.post(source: "av", open: panel != nil || speedOpen)
        }
        .onDisappear { PlayerPanelSignal.post(source: "av", open: false) }
        // 锁定钮跟随控制层显隐（Extras PlayerControlsSignal）
        .onChange(of: showControls) { PlayerControlsSignal.post(visible: $0) }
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
            PlayerControlsSignal.post(visible: showControls)
            // P2-8 倍速跨内核统一：默认倍速优先，旧 aether.rate 兜底；
            // 直播恒 1x，保存的点播倍速不作用到直播流（按钮藏了也锁）
            coordinator.rate = isLive ? 1
                : Float(UserDefaults.standard.object(forKey: SettingsKey.defaultRate) as? Double
                ?? UserDefaults.standard.object(forKey: "aether.rate") as? Double ?? 1.0)
            coordinator.nowPlayingTitle = title // P2-3 锁屏信息标题
            // 直播竖屏恒适应不填充：填充把9:16放大裁上下（直播画面
            // 放大裁切实锤）；点播仍认设置/菜单切换
            coordinator.aspectFill = isLive ? false
                : UserDefaults.standard.bool(forKey: SettingsKey.aspectFill)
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
                    if !isLive && autoSkip && skipIntro > 0 && !skippedIntro && cur > 0 && cur < skipIntro
                        && coordinator.canSeek(to: TimeInterval(skipIntro)) {
                        skippedIntro = true
                        coordinator.seek(time: TimeInterval(skipIntro))
                    }
                    if !isLive && autoSkip && skipOutro > 0 && !skippedOutro && effectiveTotal > 0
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
                    if !isLive, sawMidPlayback && !autoNextFired && !remuxUnfinished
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
            // 缓冲/无首帧期不自动隐藏:RexOverlay等待卡绑控制层,
            // 隐藏即整层卸载成纯黑干等(f7);等待中顺延再判
            if !Task.isCancelled && panel == nil && !speedOpen && !coordinator.isPaused
                && coordinator.naturalSize != .zero && !coordinator.isWaiting {
                withAnimation(Theme.Motion.base) { showControls = false }
            } else if !Task.isCancelled && panel == nil && !speedOpen
                        && !coordinator.isPaused {
                scheduleHide()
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
                        case "more":
                            // 更多菜单毛玻璃面板（扩围退修）：原系统 Menu
                            // 浅色白卡无法 regularMaterial；项与旧 Menu
                            // 一一对应真接线，子面板原地切换不关面板
                            moreRow("内核：\(kernel == "auto" ? "自动" : kernel == "aether" ? "Aether" : kernel == "fsplayer" ? "FSPlayer" : kernel == "remux" ? "重封装" : kernel == "avplayer" ? "AVPlayer" : kernel)", icon: "cpu") { panel = "kernel" }
                            moreRow(isLive ? "画面：适应（直播锁定）"
                                    : (coordinator.aspectFill ? "画面：填充" : "画面：适应"), icon: "aspectratio") {
                                guard !isLive else { return }
                                coordinator.aspectFill.toggle()
                                UserDefaults.standard.set(coordinator.aspectFill, forKey: SettingsKey.aspectFill)
                            }
                            if !isLive {
                                moreRow("跳过片头 / 片尾", icon: "forward.end") { panel = "skip" }
                                Toggle(isOn: $autoSkip) { Label("自动跳过片头片尾", systemImage: "wand.and.stars") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Toggle(isOn: $preloadNext) { Label("下一集预加载", systemImage: "arrow.down.circle") }
                                    .foregroundStyle(.white).padding(12)
                                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                            }
                            moreRow("全屏 / 旋转", icon: "arrow.up.left.and.arrow.down.right") { closePanel(); toggleOrientation() }
                            moreRow("旋转画面", icon: "rotate.right") { videoRotation = (videoRotation + 90) % 360 }
                            moreRow("字幕 / 音轨", icon: "captions.bubble") { panel = "tracks" }
                            moreRow("播放信息", icon: "info.circle") { panel = "info" }
                            if coordinator.pipSupported {
                                moreRow("画中画", icon: "pip.enter") { closePanel(); coordinator.startPictureInPicture() }
                            }
                        case "episodes":
                            if isLive {
                                Text("直播无选集").foregroundStyle(.white.opacity(0.7))
                            } else {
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
                            if isLive {
                                Text("直播无片头片尾").foregroundStyle(.white.opacity(0.7))
                            } else {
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
                            if !isLive {
                                Toggle("下一集预加载", isOn: $preloadNext).foregroundStyle(.white)
                            }
                            Text("标记后进度条显示小针；自动跳开直接跳，关则区间内弹跳过按钮。")
                                .font(.caption).foregroundStyle(.white.opacity(0.65))
                            Button("重置") {
                                UserDefaults.standard.removeObject(forKey: "skipIntro." + showKey)
                                UserDefaults.standard.removeObject(forKey: "skipOutro." + showKey)
                                closePanel()
                            }.foregroundStyle(.white)
                            }
                        case "info":
                            infoPanel
                        default: // tracks
                            TracksPanel(coordinator: coordinator, isRemux: kernel == "remux")
                        }
                    }
                }
            }
            .padding(18)
            .frame(width: UIScreen.main.bounds.width > UIScreen.main.bounds.height ? 280 : min(320, UIScreen.main.bounds.width - 48))
            .frame(maxHeight: .infinity)
            .background(.regularMaterial) // 面板层统一 regular，与弹幕面板同材质
        }
        // 播放面板恒深色玻璃（Rex）：浅色模式下 regularMaterial 是白卡，
        // 与画面/紫色选中钮割裂实锤；强制 dark 只作用面板子树
        .environment(\.colorScheme, .dark)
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
            if !isLive, !episodeNames.isEmpty {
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

    private func moreRow(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22)
                Text(label).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(12)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.Radius.m))
            .contentShape(Rectangle())
        }
    }

    private func panelTitle(_ kind: String) -> String {
        switch kind {
        case "more": return "更多"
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
    // token 栈：嵌套宿主（解析页+播放页/全屏 overlay）各 begin 一次，
    // 内层消失只摘自己的 token，外层仍在不得 exit 转竖（监工FAIL:
    // 旧版只认最新 token，内层 end 即延迟退出把外层播放页转竖）
    private static var activeTokens: [Int] = []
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
        // 嵌套宿主 begin 不强转（监工FAIL二轮）：解析页/overlay/
        // 切内核重挂时外层已定方向（竖屏视频/手动方向），内层
        // begin 再 apply(.landscape) 会把竖屏/手动拽回横屏。
        // 只有首个 token（真进播放）才定初始方向；isLive 变化
        // 由 modifier 先摘旧 token 再 begin，仍走首 token 路径
        let isFirstToken = activeTokens.isEmpty
        activeTokens.append(generation)
        guard isFirstToken, !manualOverride else { return generation }
        // 不清manualOverride:解析页->播放页换宿主/切集重挂begin会
        // 清掉用户手动方向随后被autoRotate拽回(f7);真退出exitPlayer清
        // 直播锁竖屏并立即请求转回；点播进页即请求横屏（影视横屏
        // 为主，百度等网盘资源 resolve/预探慢，旧版只解锁等视频
        // 尺寸回调才 autoRotate，竖屏小窗 loading 停留久再分段
        // 转横）。竖屏视频尺寸回来后 autoRotate 纠回竖屏；设置关
        // 自动旋转只解锁不强转，尊重用户。切集/切内核新视图接管
        // 同样直接横屏，不转竖再转回。
        applyInitialOrientation(isLive: isLive)
        return generation
    }
    private static func applyInitialOrientation(isLive: Bool) {
        if isLive {
            apply(.portrait)
        } else if UserDefaults.standard.object(
            forKey: SettingsKey.autoRotate) as? Bool ?? true {
            apply(.landscape)
        } else {
            apply(.allButUpsideDown, request: false)
        }
    }
    // isLive 中途翻转（流形态纠正）定向：嵌套宿主在场时新
    // token 非首 token、begin 不强转，旧版方向不随 isLive
    // 更新（直播纠回点播仍锁竖/反之不锁竖）。手动方向不覆盖
    static func reorientForLiveChange(isLive: Bool) {
        guard !manualOverride, !activeTokens.isEmpty else { return }
        applyInitialOrientation(isLive: isLive)
    }
    static func endPlayer(_ token: Int) {
        guard token != 0 else { return }
        activeTokens.removeAll { $0 == token }
        // 还有外层宿主在播：只摘 token，不退出不转竖
        guard activeTokens.isEmpty else { return }
        // 乱序出栈（监工FAIL二轮）：嵌套宿主内层后 begin 先
        // 消失、外层 token 最后摘时 token != currentGeneration，
        // 旧守卫直接 return 永不退出，方向锁死横屏回列表。
        // 改认调度时点代次：期间任何新 begin/exit 递增代次
        // 即作废本次延迟退出，与摘的是哪个 token 无关
        let scheduledGeneration = generation
        // 切集 .id 换视图时旧视图可能先消失、新视图后出现：立即 exitPlayer
        // 会先转竖、新页 begin 又不请求方向，横屏切集转竖。延迟 0.4s，
        // 期间新 beginPlayer 递增代次即作废本次退出；真退出播放页照常转竖。
        // 1.2s 盖慢网 resolve/probe 中间态（旧 0.4s 盖不住仍横→竖→横）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            guard scheduledGeneration == generation,
                  activeTokens.isEmpty else { return }
            exitPlayer()
        }
    }
    static func exitPlayer() {
        generation += 1
        currentGeneration = generation
        activeTokens = []
        manualOverride = false
        apply(.portrait)
    }
    static func toggleFullscreen() {
        manualOverride = true
        apply(isLandscape ? .portrait : .landscape)
    }
    static func autoRotate(videoSize: CGSize) {
        guard !manualOverride, videoSize.width > 0, videoSize.height > 0 else { return }
        // 近方形/尺寸回调瞬时值不翻方向:宽高比须越过1.15才判横、
        // 低于0.87才判竖,中间带保持现方向,防多内核尺寸回调交替
        // 把界面来回转(f7方向乱转)
        let ratio = videoSize.width / videoSize.height
        if ratio > 1.15 { apply(.landscape) }
        else if ratio < 0.87 { apply(.portrait) }
    }
    // 三路共用入口：直播不转、设置关不转、手动切过不覆盖
    static func autoRotateIfEnabled(videoSize: CGSize, isLive: Bool) {
        guard !isLive,
              UserDefaults.standard.object(forKey: SettingsKey.autoRotate) as? Bool ?? true
        else { return }
        autoRotate(videoSize: videoSize)
    }
    // 首帧重申：apply 去重在场景已到位时不排重申，若随后被
    // overlay 转场/系统恢复翻回竖屏且无新尺寸回调，方向卡死。
    // 首帧/开始播放时再核一次：到位零打扰，未到位重发+重申链
    private static var lastReassertGeneration = -1
    static func reassertOnFirstFrame() {
        // 只认首帧（监工FAIL二轮）：onPlayingChange 在缓冲恢复/
        // 暂停续播时反复 true，旧版每次都重申锁方向，用户
        // 物理旋转/手动切向后被反复拽回。每代次（每次 begin）
        // 只重申一次，切集/切内核新 begin 后可再重申
        guard lastReassertGeneration != generation else { return }
        lastReassertGeneration = generation
        let mask = AppDelegate.orientationLock
        guard mask == .landscape || mask == .portrait else { return }
        apply(mask)
    }
    // apply 代次：延迟重申只认最新一次 apply，手动切向/退出/新页
    // begin 后旧重申作废，不把用户新方向拽回去（竞态守卫）
    private static var applyGeneration = 0
    private static func apply(_ mask: UIInterfaceOrientationMask, request: Bool = true) {
        // 同方向去重:已锁此方向且场景已到位时重复apply(嵌套宿主
        // begin/尺寸回调/退出多路)不再发geometry请求,防旋转动画
        // 被反复重启斜转;未到位(请求被吞)仍走重申不误杀
        if request, AppDelegate.orientationLock == mask,
           let cur = scene?.interfaceOrientation,
           (mask == .landscape && cur.isLandscape)
            || (mask == .portrait && cur.isPortrait) {
            desiredLandscape = mask == .landscape
            return
        }
        AppDelegate.orientationLock = mask
        desiredLandscape = mask == .landscape ? true : mask == .portrait ? false : nil
        applyGeneration += 1
        let gen = applyGeneration
        guard request else { return }
        requestGeometry(mask)
        // 录屏实锤竞态：进页 beginPlayer 与 push/fullScreenCover/
        // 全屏 overlay 动画同帧发 geometry 请求会被系统吞掉，探测
        // 期整段竖屏黑屏、探测完 autoRotate 重申才斜转横屏。转场
        // 落定后 0.45/1.1 秒各重申一次（仍与期望不符才发，已转
        // 到位零打扰）；代次+期望双守卫防覆盖手动/退出新方向。
        for delay in [0.45, 1.1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard gen == applyGeneration,
                      AppDelegate.orientationLock == mask else { return }
                let wantLandscape = mask == .landscape
                let wantPortrait = mask == .portrait
                guard wantLandscape || wantPortrait,
                      let cur = scene?.interfaceOrientation,
                      cur.isLandscape != wantLandscape else { return }
                requestGeometry(mask)
            }
        }
    }
    private static func requestGeometry(_ mask: UIInterfaceOrientationMask) {
        guard let scene else { return }
        // 先刷新 supported orientations 再发请求（旧序请求在前，
        // 系统按旧 mask 评估可吞掉本次旋转）
        scene.windows.first?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }
}

struct PlayerOrientationModifier: ViewModifier {
    let isLive: Bool
    var enabled = true
    @State private var token = 0
    func body(content: Content) -> some View {
        content
            .onAppear {
                // onAppear 可重复触发（cover 盖上再揭开）且不配
                // onDisappear：旧 token 被覆盖泄漏在栈里永不摘，
                // 退出后栈非空方向锁死。已有 token 不重复 begin
                if enabled, token == 0 {
                    token = OrientationResolver.beginPlayer(isLive: isLive)
                }
            }
            .onChange(of: isLive) { live in
                if enabled {
                    // 先摘旧再 begin：新 token 成首 token 才能按
                    // 新 isLive 定方向（嵌套 begin 不强转）；摘旧
                    // 排的延迟退出被 begin 递增代次作废
                    if token != 0 { OrientationResolver.endPlayer(token) }
                    token = OrientationResolver.beginPlayer(isLive: live)
                    OrientationResolver.reorientForLiveChange(isLive: live)
                }
            }
            .onDisappear {
                if enabled {
                    OrientationResolver.endPlayer(token)
                    token = 0
                }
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
                                Text("已搜 \(searched)/\(max(totalSources, searched)) 个来源")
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
                                                    .frame(maxWidth: .infinity)
                                                    .clipped()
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
                                                    .frame(maxWidth: .infinity)
                                                    .clipped()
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
                for await (idx, outcome) in group {
                    outcomes[idx] = outcome
                    if gen == searchGen { searched = outcomes.count; apply(outcomes) } // 逐个回填，快源不等慢源批屏障
                }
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
