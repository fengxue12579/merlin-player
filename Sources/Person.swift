
import SwiftUI

struct PersonView: View {
    let name: String
    var personId: Int? = nil
    // 来源作品名：同名多位精确候选时对 known_for 消歧（错配修）
    var knownForTitle: String? = nil
    @State private var tmdbKey = CredentialStore.get(SettingsKey.tmdbKey) ?? ""
    @State private var person: TMDBPerson?
    // P1-12：无 id 按名搜多候选先选人，不再取第一个同名误配
    @State private var candidates: [TMDBPerson] = []
    @State private var castCredits: [TMDBItem] = []
    // 补-02 出演角色名（personCreditKey -> character），卡片副行显「饰 X」
    @State private var castCharacters: [String: String] = [:]
    @State private var directingCredits: [TMDBItem] = []
    @State private var writingCredits: [TMDBItem] = []
    @State private var loading = true
    @State private var loadGen = 0
    // 失败显错误+重试，不再 try? 静默吞错只显「没查到」（断网与真无此人分开）
    @State private var loadError: String? = nil
    private var hasCredits: Bool {
        !castCredits.isEmpty || !directingCredits.isEmpty || !writingCredits.isEmpty
    }

    var body: some View {
        // 宿主统一：人物页（Emby 演员入口同路）旧版自写背景/标题/
        // edgeSwipeBack、内层无钉宽，长简介/出生地可推宽整页裁；
        // 迁 DetailHost 非沉浸变体与四详情同一父提案定宽/钉宽/硬裁
        DetailHost(backdropURL: TMDBItem.imageURL(person?.profile_path, size: "w500"),
                   title: name, immersive: false) {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                if person == nil, !candidates.isEmpty {
                    Text("找到多位「\(name)」，选一位").font(.title3.bold())
                    ForEach(candidates) { c in
                        Button {
                            candidates = []
                            loading = true
                            loadGen += 1; let gen = loadGen
                            Task { await loadPerson(c, gen: gen) }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    InitialIcon(name: c.name, size: 46)
                                    PosterImage(urlString: TMDBItem.imageURL(c.profile_path, size: "w185"),
                                                transparentPlaceholder: true)
                                        .frame(width: 46, height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s))
                                }
                                .frame(width: 46, height: 64)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(c.name).font(.headline).foregroundStyle(.primary)
                                    if let known = c.known_for_department {
                                        Text(known).font(.caption).foregroundStyle(.secondary)
                                    }
                                    let works = (c.known_for ?? []).map { $0.displayTitle }
                                        .filter { !$0.isEmpty }.prefix(3).joined(separator: "、")
                                    if !works.isEmpty {
                                        Text(works).font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold()).foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let person {
                    HStack(alignment: .top, spacing: 16) {
                        ZStack {
                            InitialIcon(name: person.name, size: 110)
                            PosterImage(urlString: TMDBItem.imageURL(person.profile_path, size: "w185"),
                                        transparentPlaceholder: true)
                                .frame(width: 110, height: 150)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                        }
                        .frame(width: 110, height: 150)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(person.name).font(.title2.bold())
                            if let known = person.known_for_department {
                                Text(known).foregroundStyle(.secondary)
                            }
                            if let birthday = person.birthday {
                                Text("生日 \(birthday)").font(.subheadline).foregroundStyle(.secondary)
                            }
                            if let place = person.place_of_birth {
                                Text(place).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let bio = person.biography, !bio.isEmpty {
                        Text(bio).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if hasCredits {
                    creditSection("出演作品", castCredits, characters: castCharacters)
                    creditSection("执导作品", directingCredits)
                    creditSection("编剧作品", writingCredits)
                } else if !loading, let loadErrorText = loadError {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(loadErrorText).foregroundStyle(.secondary)
                        Button("重试") {
                            loading = true
                            loadError = nil
                            Task { await load() }
                        }
                        .buttonStyle(.bordered)
                    }
                } else if !loading, person != nil || candidates.isEmpty {
                    Text("没查到这位演员的资料").foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .detailPageWidth()
        }
        }
        // 骨架超时出口补齐（数据组在制片3）：演员页旧版只有转圈
        // 干等，超8秒显已等待+重试，与首页/详情骨架同口径
        .overlay(alignment: .bottom) {
            if loading {
                SlowLoadingOverlay(onRetry: { Task { await load() } })
            }
        }
        .task { await load() }
    }

    @ViewBuilder private func creditSection(_ title: String, _ items: [TMDBItem],
                                            characters: [String: String] = [:]) -> some View {
        if !items.isEmpty {
            Text(title).font(.title3.bold())
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 16) {
                // 同号电影/剧集 id 可撞，ForEach 身份带 media_type 防串格
                ForEach(items, id: \.personCreditKey) { item in
                    NavigationLink { TMDBDetailView(item: item) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack {
                                InitialIcon(name: item.displayTitle, size: 72)
                                PosterImage(urlString: item.posterURL,
                                            transparentPlaceholder: true)
                                    .aspectRatio(2 / 3, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                            }
                            Text(item.displayTitle).font(.caption.bold())
                                .lineLimit(1).foregroundStyle(.primary)
                            // 补-02 副行：有角色名显「饰 X · 年」，无则只年
                            Text([characters[item.personCreditKey].map { "饰 \($0)" },
                                  item.year.isEmpty ? nil : item.year]
                                    .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func load() async {
        // 8秒重试与首拉并发:旧回包不盖新请求、不提前关转圈
        loadGen += 1; let gen = loadGen
        loading = true
        loadError = nil
        guard !tmdbKey.isEmpty else {
            loading = false
            loadError = "未配置 TMDB Key，无法查演员资料（设置里填 Key 后重试）"
            return
        }
        // 详情页演员行带 TMDB person id 直达，不按名字搜（同名误配）；无 id 才走搜索
        if let personId {
            await loadPerson(TMDBPerson(id: personId, name: name, profile_path: nil,
                                        known_for_department: nil, birthday: nil,
                                        place_of_birth: nil, biography: nil, known_for: nil),
                             gen: gen)
            return
        }
        // query 走 URLComponents：urlQueryAllowed 不编 &/+/=，
        // 名字带符号时旧版把 query 截断搜错人（错配一源）
        var comps = URLComponents(string: "https://api.themoviedb.org/3/search/person")!
        comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                            URLQueryItem(name: "language", value: "zh-CN"),
                            URLQueryItem(name: "query", value: name)]
        guard let url = comps.url else {
            loading = false; loadError = "演员搜索地址无效"; return
        }
        let search: TMDBSearchPerson
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                guard gen == loadGen else { return }
                loading = false
                loadError = "TMDB 搜索失败（HTTP \(http.statusCode)），检查 Key/网络后重试"
                return
            }
            search = try JSONDecoder().decode(TMDBSearchPerson.self, from: data)
        } catch {
            guard gen == loadGen else { return }
            loading = false
            loadError = "TMDB 搜索失败：\(error.localizedDescription)"
            return
        }
        guard gen == loadGen else { return }
        guard !search.results.isEmpty else { loading = false; return }
        // 错配修：唯一精确名（或作品消歧唯一）才直达；单条模糊
        // 结果不再冒充本人，多位只列精确候选（PersonNameMatch）
        let decision = PersonNameMatch.decide(
            query: name, workTitle: knownForTitle,
            candidates: search.results.map {
                PersonNameMatch.Candidate(
                    id: $0.id,
                    names: [$0.name, $0.original_name ?? ""]
                        + ($0.also_known_as ?? []),
                    knownForTitles: ($0.known_for ?? [])
                        .map { $0.displayTitle })
            })
        switch decision {
        case .direct(let pid):
            if let hit = search.results.first(where: { $0.id == pid }) {
                await loadPerson(hit, gen: gen)
            } else { loading = false }
        case .choose(let ids):
            let byId = Dictionary(search.results.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
            candidates = ids.compactMap { byId[$0] }
            loading = false
        case .none:
            loading = false
        }
    }

    private func loadPerson(_ first: TMDBPerson, gen: Int) async {
        defer { if gen == loadGen { loading = false } }
        if let detailURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: detailURL),
           let decoded = try? JSONDecoder().decode(TMDBPerson.self, from: d),
           decoded.id == first.id {
            guard gen == loadGen else { return }
            person = decoded
        } else {
            guard gen == loadGen else { return }
            person = first
        }
        if let creditsURL = URL(string: "https://api.themoviedb.org/3/person/\(first.id)/combined_credits?api_key=\(tmdbKey)&language=zh-CN"),
           let (d, _) = try? await URLSession.shared.data(from: creditsURL),
           let decoded = try? JSONDecoder().decode(TMDBCredits.self, from: d) {
            guard gen == loadGen else { return }
            // P1-12：cast 之外补 crew，按 job/department 分执导/编剧，各区去重
            castCredits = Self.dedupSorted(decoded.cast.map { $0.item })
            castCharacters = Dictionary(decoded.cast.compactMap { e -> (String, String)? in
                guard let ch = e.character, !ch.isEmpty else { return nil }
                return (e.item.personCreditKey, ch)
            }, uniquingKeysWith: { first, _ in first })
            directingCredits = Self.dedupSorted(decoded.crew
                .filter { $0.job == "Director" }.map { $0.item })
            writingCredits = Self.dedupSorted(decoded.crew
                .filter { $0.department == "Writing"
                    || ["Writer", "Screenplay", "Story", "Novel"].contains($0.job ?? "") }
                .map { $0.item })
        } else if !hasCredits {
            guard gen == loadGen else { return }
            // 作品列表拉取失败不静默显空：与真无作品分开，可重试
            loadError = "作品列表加载失败，检查网络后重试"
        }
    }

    private static func dedupSorted(_ items: [TMDBItem]) -> [TMDBItem] {
        var seen = Set<String>()
        return items
            .filter { seen.insert($0.personCreditKey).inserted }
            .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
    }
}

extension TMDBItem {
    /// 人物作品去重/身份键：电影与剧集同数字 id 不撞（media_type 缺失按 isTV 兜底）
    var personCreditKey: String { id }  // TMDBItem.id 已是 movie:/tv: 复合键
}

struct TMDBSearchPerson: Codable { var results: [TMDBPerson] }
struct TMDBPerson: Codable, Identifiable {
    var id: Int
    var name: String
    var profile_path: String?
    var known_for_department: String?
    var birthday: String?
    var place_of_birth: String?
    var biography: String?
    var known_for: [TMDBItem]?
    var original_name: String? = nil
    var also_known_as: [String]? = nil
}
/// combined_credits 单条：TMDBItem 字段 + crew 的 job/department。
/// 不往 TMDBItem 本体加字段，免得待看落盘格式跟着变。
struct TMDBCreditEntry: Codable {
    var item: TMDBItem
    var job: String?
    var department: String?
    var character: String? // 补-02 cast 角色名（crew 无此字段）
    init(from decoder: Decoder) throws {
        item = try TMDBItem(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        job = try c.decodeIfPresent(String.self, forKey: .job)
        department = try c.decodeIfPresent(String.self, forKey: .department)
        character = try c.decodeIfPresent(String.self, forKey: .character)
    }
    func encode(to encoder: Encoder) throws {
        try item.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(job, forKey: .job)
        try c.encodeIfPresent(department, forKey: .department)
        try c.encodeIfPresent(character, forKey: .character)
    }
    private enum CodingKeys: String, CodingKey { case job, department, character }
}
struct TMDBCredits: Codable {
    var cast: [TMDBCreditEntry]
    var crew: [TMDBCreditEntry]
    enum CodingKeys: String, CodingKey { case cast, crew }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cast = (try? c.decodeIfPresent([TMDBCreditEntry].self, forKey: .cast)) ?? nil ?? []
        crew = (try? c.decodeIfPresent([TMDBCreditEntry].self, forKey: .crew)) ?? nil ?? []
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cast, forKey: .cast)
        try c.encode(crew, forKey: .crew)
    }
}

// MARK: - Hamo person / personCredits
struct PersonResult: Codable {
    var id: String?
    var name: String?
    var avatar: String?
    var summary: String?
    enum CodingKeys: String, CodingKey { case id, name, avatar, summary }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.flexString(.id); name = c.flexString(.name)
        avatar = c.flexString(.avatar); summary = c.flexString(.summary)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(avatar, forKey: .avatar)
        try c.encodeIfPresent(summary, forKey: .summary)
    }
}
struct PersonCreditsResult: Codable {
    var items: [Item]
    var page: Int?
    var totalPages: Int?
    enum CodingKeys: String, CodingKey { case items, page, totalPages }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([Item].self, forKey: .items)) ?? nil ?? []
        page = try? c.decodeIfPresent(Int.self, forKey: .page) ?? nil
        totalPages = try? c.decodeIfPresent(Int.self, forKey: .totalPages) ?? nil
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encodeIfPresent(totalPages, forKey: .totalPages)
    }
}

/// 模块条目下钻单源（1.2.2 四件人物判定）：person 条目
/// （type/mediaType=person）且模块声明 person 入口时走模块
/// 人物页，其余走普通详情。旧版列表人物条目一律 loadDetail。
struct ModuleItemDestination: View {
    let module: JSModule
    let item: Item
    var body: some View {
        if item.isPersonItem, module.hasPersonEntry {
            ModulePersonView(module: module, cast: {
                var m = DetailResult.CastMember(name: item.title,
                                                avatar: item.poster)
                m.id = item.id; m.ref = item.ref
                m.type = item.type; m.mediaType = item.mediaType
                m.link = item.link; m.customHeaders = item.customHeaders
                return m
            }())
        } else {
            DetailView(module: module, item: item)
        }
    }
}

struct ModulePersonView: View {
    let module: JSModule
    let cast: DetailResult.CastMember
    @State private var person: PersonResult?
    @State private var credits: [Item] = []
    @State private var page = 1
    // 协议 6.3：分页结束只看空页，totalPages 非必填；
    // 旧版默认 totalPages=1，模块不回 totalPages 就永远只拉第一页
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadingMore = false
    @State private var loadGen = 0

    var body: some View {
        // 宿主统一同 PersonView：非沉浸 DetailHost 单源父提案定宽/钉宽/硬裁
        DetailHost(backdropURL: person?.avatar ?? cast.avatar, module: module,
                   baseURL: module.imageBaseURL,
                   headers: cast.customHeaders,
                   backdropFallbackURLStrings: [cast.avatar, person?.avatar]
                       .compactMap { $0 },
                   title: cast.name, immersive: false) {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if loading { ProgressView().frame(maxWidth: .infinity) }
                HStack(alignment: .top, spacing: 16) {
                    // 头像主备互备：person 回包图与详情 cast 图
                    // 互为备图（AVDB 演员图等待重试同链），
                    // customHeaders 透传防盗链头
                    PosterImage(urlString: person?.avatar ?? cast.avatar, module: module,
                                baseURL: module.imageBaseURL,
                                headers: cast.customHeaders,
                                fallbackURLStrings: [cast.avatar, person?.avatar]
                                    .compactMap { $0 })
                        .frame(width: 110, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(person?.name ?? cast.name).font(.title2.bold())
                        if let s = person?.summary, !s.isEmpty {
                            Text(s).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !credits.isEmpty {
                    Text("出演作品").font(.title3.bold())
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12),
                                        GridItem(.flexible(), spacing: 12)], spacing: 16) {
                        ForEach(Array(credits.enumerated()), id: \.element.id) { idx, item in
                            NavigationLink { ModuleItemDestination(module: module, item: item) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    // 备图链同列表卡口径（AVDB 封面等待
                                    // 重试）：主图失败逐个切 detailPoster/
                                    // coverUrl/backdrop/backdropPaths，
                                    // 不单图钉死；customHeaders 透传
                                    let chain = PeopleCleaner.cleanAvatarChain(
                                        [item.poster, item.detailPoster,
                                         item.coverUrl, item.backdrop]
                                        + (item.backdropPaths ?? []).map { $0 as String? })
                                    PosterImage(urlString: chain.first, module: module,
                                                baseURL: PosterURLResolver.moduleBase(
                                                    module, itemTypes: [item.type]),
                                                headers: item.customHeaders,
                                                fallbackURLStrings: Array(chain.dropFirst()))
                                        .aspectRatio(2 / 3, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                    Text(item.title).font(.caption.bold())
                                        .lineLimit(2).foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                if idx >= credits.count - 9, hasMore {
                                    Task { await loadCredits(page + 1) }
                                }
                            }
                        }
                    }
                    if loadingMore { ProgressView().frame(maxWidth: .infinity) }
                    else if hasMore {
                        Button("加载更多") { Task { await loadCredits(page + 1) } }
                            .frame(maxWidth: .infinity)
                    }
                } else if !loading {
                    Text("没查到作品").foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .detailPageWidth()
        }
        }
        // 骨架超时出口补齐（数据组在制片3）：模块演员页旧版
        // 只有转圈干等，超8秒显已等待+重试，与详情骨架同口径
        .overlay(alignment: .bottom) {
            if loading {
                SlowLoadingOverlay(onRetry: { Task { await load() } })
            }
        }
        .task { await load() }
    }

    private func params(_ page: Int) -> [String: Any] {
        // Rex person 入口参数口径未定死：personId/peopleId/id/
        // link/name 全给，模块取自己认的（旧版只给 personId，
        // Rex 入口认 link/id 时查不到人）
        let pid = cast.id ?? cast.link ?? ""
        var p: [String: Any] = ["personId": pid, "peopleId": pid,
                                "id": pid, "link": cast.link ?? pid,
                                "name": cast.name,
                                "page": page, "extra": [:]]
        p["ref"] = cast.ref?.foundation ?? [:]
        return p
    }
    private func load() async {
        // 8秒重试与首拉并发:旧回包不盖新请求、不提前关转圈
        loadGen += 1; let gen = loadGen
        loading = true
        // 旧代分页任务回包被代次守卫丢弃、其defer不清新代标志:
        // 重试当轮清loadingMore,防分页卡死(监工FAIL②)
        loadingMore = false
        defer { if gen == loadGen { loading = false } }
        let host = JSModuleHost(module: module)
        async let p: PersonResult? = try? await host.call("person", params: params(1))
        async let c: PersonCreditsResult? = try? await host.call("personCredits", params: params(1))
        let personResult = await p
        var creditsResult = await c
        // Rex person 入口回作品数组时 personCredits 不存在：
        // 作品为空再以 person 入口按作品表认一次
        if creditsResult == nil || creditsResult?.items.isEmpty == true {
            let viaPerson: PersonCreditsResult? = try? await host
                .call("person", params: params(1))
            if let viaPerson, !viaPerson.items.isEmpty {
                creditsResult = viaPerson
            }
        }
        guard gen == loadGen else { return }
        person = personResult
        if let c = creditsResult {
            credits = c.items
            page = 1
            hasMore = !c.items.isEmpty && (c.totalPages.map { 1 < $0 } ?? true)
        }
    }
    private func loadCredits(_ next: Int) async {
        guard hasMore, !loadingMore, next == page + 1 else { return }
        // 代次守卫(监工FAIL②):8秒重试load()递增loadGen并重置
        // page/credits后,旧分页回包不得再回写page/credits/hasMore
        // 盖新一轮,也不能清新代loadingMore
        let gen = loadGen
        loadingMore = true
        defer { if gen == loadGen { loadingMore = false } }
        guard let c: PersonCreditsResult = try? await JSModuleHost(module: module)
            .call("personCredits", params: params(next)) else { return }
        guard gen == loadGen, next == page + 1 else { return }
        page = next
        let known = Set(credits.map { $0.id })
        let fresh = c.items.filter { !known.contains($0.id) }
        credits += fresh
        hasMore = !fresh.isEmpty && (c.totalPages.map { next < $0 } ?? true)
    }
}
