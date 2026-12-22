
import SwiftUI

struct PersonView: View {
    let name: String
    var personId: Int? = nil
    // 来源作品名：同名多位精确候选时对 known_for 消歧（错配修）
    var knownForTitle: String? = nil
    // 本源模块上下文：带模块点入时先出站内搜索的本源相关
    // 作品，TMDB 只作资料补充（旧版无 person 入口的模块
    // 演员一律落纯 TMDB 页，本源作品永不出）。入口接线在
    // App castSection（父级一行传 module），未传时行为不变。
    var module: JSModule? = nil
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
    // 本源相关作品（站内搜索）与 TMDB 段分开记、分开标来源
    @State private var moduleWorks: [Item] = []
    @State private var moduleWorksNote: String? = nil
    @State private var moduleWorksLoading = false
    // TMDB 按名字变体命中时明示（桃木乃→桃乃木，不静默换人）
    @State private var nameVariantNote: String? = nil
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
                if let nameVariantNote {
                    Text(nameVariantNote)
                        .font(.caption).foregroundStyle(.orange)
                }
                if let module {
                    moduleWorksSection(module)
                }
                if hasCredits {
                    Text("以下为 TMDB 资料补充，不代表本源站内作品")
                        .font(.caption).foregroundStyle(.secondary)
                    creditSection("TMDB 出演作品", castCredits, characters: castCharacters)
                    creditSection("TMDB 执导作品", directingCredits)
                    creditSection("TMDB 编剧作品", writingCredits)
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
                    Text(module == nil
                         ? "没查到这位演员的 TMDB 资料"
                         : "TMDB 没查到这位演员的资料（本源作品见上）")
                        .foregroundStyle(.secondary)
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

    @ViewBuilder private func moduleWorksSection(
        _ module: JSModule) -> some View {
        Text("本源相关作品（\(module.name)）").font(.title3.bold())
        if moduleWorksLoading {
            ProgressView().frame(maxWidth: .infinity)
        } else if !moduleWorks.isEmpty {
            if let moduleWorksNote {
                Text(moduleWorksNote).font(.caption)
                    .foregroundStyle(.secondary)
            }
            ModuleWorksGrid(module: module, items: moduleWorks)
        } else {
            Text(moduleWorksNote
                 ?? "本源站内搜索没查到「\(name)」的作品")
                .font(.subheadline).foregroundStyle(.secondary)
            Button("重试本源搜索") {
                let gen = loadGen
                Task { await loadModuleWorks(module, gen: gen) }
            }
            .buttonStyle(.bordered)
        }
    }

    private func loadModuleWorks(_ module: JSModule,
                                 gen: Int) async {
        moduleWorksLoading = true
        let result = await PersonModuleWorks.search(
            module: module, name: name)
        guard gen == loadGen else { return }
        moduleWorksLoading = false
        moduleWorks = result.items
        moduleWorksNote = result.note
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
        nameVariantNote = nil
        // 本源相关作品与 TMDB 并行拉、无 TMDB Key 也照出
        // （旧版整页只认 TMDB，没 Key/没查到就只有一句话）
        if let module {
            moduleWorksLoading = true
            Task { await loadModuleWorks(module, gen: gen) }
        }
        guard !tmdbKey.isEmpty else {
            loading = false
            loadError = module == nil
                ? "未配置 TMDB Key，无法查演员资料（设置里填 Key 后重试）"
                : "未配置 TMDB Key，TMDB 资料补充不可用（本源作品不受影响）"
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
        let results: [TMDBPerson]
        do {
            results = try await searchTMDB(query: name)
        } catch {
            guard gen == loadGen else { return }
            loading = false
            loadError = "TMDB 搜索失败：\(error.localizedDescription)"
            return
        }
        guard gen == loadGen else { return }
        // 错配修：唯一精确名（或作品消歧唯一）才直达；单条模糊
        // 结果不再冒充本人，多位只列精确候选（PersonNameMatch）
        func decide(_ query: String,
                    _ pool: [TMDBPerson]) -> PersonNameMatch.Decision {
            PersonNameMatch.decide(
                query: query, workTitle: knownForTitle,
                candidates: pool.map {
                    PersonNameMatch.Candidate(
                        id: $0.id,
                        names: [$0.name, $0.original_name ?? ""]
                            + ($0.also_known_as ?? []),
                        knownForTitles: ($0.known_for ?? [])
                            .map { $0.displayTitle })
                })
        }
        let decision = decide(name, results)
        if case .direct(let pid) = decision,
           let hit = results.first(where: { $0.id == pid }) {
            await loadPerson(hit, gen: gen)
            return
        }
        // 零精确（站方名写反/繁简差，如桃木乃香奈）：按名字
        // 变体再搜，变体唯一精确才直达并明示变体；仍不精确
        // 回原候选选人，不拿模糊结果冒充。已有精确多位时
        // 不试变体（选人消歧优先，不换名绕过）。
        let hasExact = results.contains { person in
            ([person.name, person.original_name ?? ""]
                + (person.also_known_as ?? []))
                .contains { PersonRelatedWorks.isExactName($0, name) }
        }
        if !hasExact {
            for variant in PersonRelatedWorks.nameVariants(name)
                .dropFirst().prefix(3) {
                guard let pool = try? await searchTMDB(query: variant),
                      gen == loadGen else { continue }
                if case .direct(let pid) = decide(variant, pool),
                   let hit = pool.first(where: { $0.id == pid }) {
                    nameVariantNote = PersonRelatedWorks
                        .variantNote(original: name, used: variant)
                        .map { "TMDB " + $0 + "，请核对是否本人" }
                    await loadPerson(hit, gen: gen)
                    return
                }
            }
            guard gen == loadGen else { return }
        }
        switch decision {
        case .direct:
            loading = false
        case .choose(let ids):
            let byId = Dictionary(results.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
            candidates = ids.compactMap { byId[$0] }
            loading = false
        case .none:
            loading = false
        }
    }

    /// TMDB 按名搜索：query 走 URLComponents（urlQueryAllowed
    /// 不编 &/+/=，名字带符号旧版把 query 截断搜错人）。
    private func searchTMDB(query: String) async throws -> [TMDBPerson] {
        var comps = URLComponents(
            string: "https://api.themoviedb.org/3/search/person")!
        comps.queryItems = [URLQueryItem(name: "api_key", value: tmdbKey),
                            URLQueryItem(name: "language", value: "zh-CN"),
                            URLQueryItem(name: "query", value: query)]
        guard let url = comps.url else {
            throw NSError(domain: "PersonView", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "演员搜索地址无效"])
        }
        let (data, resp) = try await URLSession.shared.data(from: url)
        if let http = resp as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "PersonView", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                "HTTP \(http.statusCode)，检查 Key/网络后重试"])
        }
        return try JSONDecoder()
            .decode(TMDBSearchPerson.self, from: data).results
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

/// 本源相关作品站内搜索（PersonView 无 person 入口路与
/// ModulePersonView person 入口空作品路共用）：按名字变体
/// 逐个搜模块 search；搜到精确名人物条目先经 personCredits
/// 下钻出本源作品（详情 cast 无 id 时靠这条补），否则非
/// 人物条目即相关作品。note 明示来源/变体/失败，不静默。
enum PersonModuleWorks {
    static func search(module: JSModule, name: String)
        async -> (items: [Item], note: String) {
        let host = JSModuleHost(module: module)
        var anyResponse = false
        for variant in PersonRelatedWorks.nameVariants(name) {
            let result: ListResult? = try? await host.call(
                "search", params: ["keyword": variant,
                                   "page": "1", "extra": [:]])
            guard let result else { continue }
            anyResponse = true
            if result.items.isEmpty { continue }
            // 人物条目下钻：精确名（含变体）person 条目带
            // id/link 时试 personCredits，出作品即本源相关
            for personItem in result.items where personItem.isPersonItem
                && PersonRelatedWorks.isExactName(personItem.title, variant) {
                let pid = personItem.id
                var params: [String: Any] = [
                    "personId": pid, "peopleId": pid, "id": pid,
                    "link": personItem.link ?? pid,
                    "name": personItem.title,
                    "page": 1, "extra": [:]]
                params["ref"] = personItem.ref?.foundation ?? [:]
                let credits: PersonCreditsResult? = try? await host
                    .call("personCredits", params: params)
                if let credits, !credits.items.isEmpty {
                    let works = PersonRelatedWorks.works(
                        from: credits.items, actorName: name,
                        preferCastMatched: false)
                    if !works.isEmpty {
                        return (works, "来源：站内搜索找到人物条目，"
                            + "经模块 person 入口下钻（本源）"
                            + (PersonRelatedWorks.variantNote(
                                original: name, used: variant)
                               .map { "；" + $0 } ?? ""))
                    }
                }
            }
            let works = PersonRelatedWorks.works(
                from: result.items, actorName: name)
            if !works.isEmpty {
                return (works, "来源：模块站内搜索「\(variant)」（本源）"
                    + (PersonRelatedWorks.variantNote(
                        original: name, used: variant)
                       .map { "；" + $0 } ?? ""))
            }
        }
        return ([], anyResponse
            ? "本源站内搜索没查到「\(name)」的作品"
            : "本源站内搜索失败（模块 search 无回包），可重试")
    }
}

/// 本源作品网格（ModulePersonView 与 PersonView 本源段共用，
/// 封面备图链/customHeaders 口径同列表卡）。
struct ModuleWorksGrid: View {
    let module: JSModule
    let items: [Item]
    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12)], spacing: 16) {
            ForEach(Array(items.enumerated()), id: \.element.id) { _, item in
                NavigationLink {
                    ModuleItemDestination(module: module, item: item)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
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
            }
        }
    }
}

/// 模块条目下钻单源（1.2.2 四件人物判定）：person 条目
/// （type/mediaType=person）走模块人物页（无 person 入口
/// 时人物页内站内搜索兜底出本源作品，不再落普通详情/
/// 纯 TMDB），其余走普通详情。
struct ModuleItemDestination: View {
    let module: JSModule
    let item: Item
    var body: some View {
        if item.isPersonItem {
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
    // 作品来源明示：person 入口本源 / 站内搜索本源 / 均无
    @State private var worksNote: String? = nil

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
                    if let worksNote {
                        Text(worksNote).font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                    // 只有简介/没查到不算修好：person 入口与
                    // 站内搜索都试过仍空才显此，并给重试出口
                    Text(worksNote
                         ?? "没查到作品（模块 person 入口与站内搜索均无结果）")
                        .foregroundStyle(.secondary)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.bordered)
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
        if let c = creditsResult, !c.items.isEmpty {
            credits = c.items
            page = 1
            hasMore = c.totalPages.map { 1 < $0 } ?? true
            worksNote = "来源：模块 person 入口（本源）"
            return
        }
        // person 入口无作品（无入口/回空/只有简介）：站内
        // 搜索演员名出本源相关作品，不再只显「没查到作品」
        // （糖心创作者/AVDB 演员点入无相关作品实况）。
        // 搜索结果无分页口径，hasMore 关死防 loadCredits
        // 拿 personCredits 续页串表。
        let searched = await PersonModuleWorks.search(
            module: module, name: cast.name)
        guard gen == loadGen else { return }
        credits = searched.items
        page = 1
        hasMore = false
        worksNote = searched.items.isEmpty
            ? "没查到作品（模块 person 入口无作品；\(searched.note)）"
            : searched.note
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
