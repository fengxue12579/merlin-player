import SwiftUI
import JavaScriptCore
import Openhongguo

// 红果短剧（2027-01-01 用户令并入 1.2.14/57）：openhongguo Swift SDK
// 匿名设备免登录取目录/搜索/分集/播放地址+内容密钥；加密集走本机
// CENC 核心（RexCencStream，JSCore 内嵌）生成内存 HLS，交现有
// DirectPlayerPage 组装层本地解密，不走 worker。未真机验证，关闭 0。

enum HongguoService {
    private static let lock = NSLock()
    private static var cached: OpenhongguoClient?

    static func client() throws -> OpenhongguoClient {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let c = try OpenhongguoClient.create()
        cached = c
        return c
    }

    /// 取一集可播地址：明文集直链；加密集生成内存清单 data: 地址。
    /// 返回 (url, 清晰度档位标签, 档位地址)；档位仅明文多档时有。
    static func playableURL(episodeId: String) async throws -> (url: String, labels: [String], urls: [String]) {
        let result = try await client().resolvePlayback(episodeId)
        let streams = result.playback.streams
            .filter { !$0.url.isEmpty }
            .sorted { $0.height > $1.height }
        guard let best = streams.first else {
            throw JSError.message("红果没给播放地址（可能匿名限次，稍后重试）")
        }
        let encrypted = result.playback.protected || best.protected
            || best.encryption.contains("cenc")
        if !encrypted {
            if !result.playback.audioUrl.isEmpty {
                throw JSError.message("红果这集音视频分离，暂不支持合流播放")
            }
            return (best.url, streams.map { $0.definition }, streams.map { $0.url })
        }
        guard let keyHex = result.contentKey?.key, !keyHex.isEmpty else {
            let why = result.contentKeyError?.message ?? "内容密钥推导失败"
            throw JSError.message("红果加密集解密材料没拿到：\(why)")
        }
        let manifestURL = try await HongguoCenc.makeManifestURL(
            mediaURL: best.url, keyHex: keyHex)
        return (MemoryPlaylist.materialize(manifestURL), [], [])
    }
}

// MARK: - CENC 内存清单（JSCore 跑 RexCencStream 核心）

enum HongguoCenc {
    private static let queue = DispatchQueue(
        label: "merlin.hongguo.cenc", qos: .userInitiated)

    static func makeManifestURL(mediaURL: String, keyHex: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    cont.resume(returning: try makeSync(
                        mediaURL: mediaURL, keyHex: keyHex))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func makeSync(mediaURL: String, keyHex: String) throws -> String {
        guard let coreData = Data(base64Encoded: HongguoCencCoreData.base64),
              let coreJS = String(data: coreData, encoding: .utf8),
              let ctx = JSContext() else {
            throw JSError.message("红果解密核心加载失败")
        }
        var jsError: String?
        ctx.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }
        // 同步请求桥：JS 在本队列跑，URLSession 在别的队列完成，
        // 信号量等结果；只回状态/头/base64 体，不回原始错误文本
        let fetchBlock: @convention(block) (String, String) -> String = { url, headersJSON in
            Self.fetchJSON(url: url, headersJSON: headersJSON)
        }
        ctx.setObject(fetchBlock, forKeyedSubscript: "__hgFetch" as NSString)
        ctx.evaluateScript(coreJS)
        if let jsError { throw JSError.message("红果解密核心异常：\(jsError)") }
        let shim = """
        if(typeof atob==="undefined"){var __b64c="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        globalThis.atob=function(s){s=String(s).replace(/[^A-Za-z0-9+/=]/g,"");var o="";
        for(var i=0;i<s.length;i+=4){var a=__b64c.indexOf(s[i]),b=__b64c.indexOf(s[i+1]),
        c=__b64c.indexOf(s[i+2]),d=__b64c.indexOf(s[i+3]);
        o+=String.fromCharCode((a<<2)|(b>>4));
        if(c>=0)o+=String.fromCharCode(((b&15)<<4)|(c>>2));
        if(d>=0)o+=String.fromCharCode(((c&3)<<6)|d);}return o;};}
        if(typeof TextDecoder==="undefined"){globalThis.TextDecoder=function(){};
        TextDecoder.prototype.decode=function(bytes){var o="";var i=0;
        while(i<bytes.length){var c=bytes[i++];
        if(c<128)o+=String.fromCharCode(c);
        else if(c<224)o+=String.fromCharCode(((c&31)<<6)|(bytes[i++]&63));
        else if(c<240)o+=String.fromCharCode(((c&15)<<12)|((bytes[i++]&63)<<6)|(bytes[i++]&63));
        else{var cp=((c&7)<<18)|((bytes[i++]&63)<<12)|((bytes[i++]&63)<<6)|(bytes[i++]&63);
        cp-=65536;o+=String.fromCharCode(55296+(cp>>10),56320+(cp&1023));}}return o;};}
        function __hgB64(s){var bin=atob(s);var b=new Uint8Array(bin.length);
        for(var i=0;i<bin.length;i++)b[i]=bin.charCodeAt(i);return b;}
        async function __hgRequest(url, options){
          var raw=__hgFetch(url, JSON.stringify((options&&options.headers)||{}));
          var r=JSON.parse(raw);
          var bytes=__hgB64(r.bodyB64||"");
          var headers={};
          for(var k in (r.headers||{}))headers[k.toLowerCase()]=String(r.headers[k]);
          return {status:r.status, ok:r.status>=200&&r.status<300,
            headers:{get:function(n){return headers[n.toLowerCase()]||null;}},
            text:async function(){return new TextDecoder().decode(bytes);},
            arrayBuffer:async function(){return bytes.slice().buffer;},
            body:{cancel:async function(){}}};
        }
        var __hgDone=null, __hgFail=null;
        async function __hgRun(url, keyHex){
          var key=new Uint8Array(keyHex.match(/../g).map(function(h){return parseInt(h,16);}));
          try{
            var meta=await RexCencStream.readCencMetadata(url, __hgRequest);
            var plan=RexCencStream.planCencFragments(meta);
            var hls=await RexCencStream.prepareCencStreamHls(plan,
              {url:url, key:key, totalSize:meta.totalSize, request:__hgRequest});
            __hgDone=hls.url;
          }catch(e){ __hgFail=String(e&&e.message||e); }
          finally{ key.fill(0); }
        }
        """
        ctx.evaluateScript(shim)
        if let jsError { throw JSError.message("红果解密桥异常：\(jsError)") }
        guard let run = ctx.objectForKeyedSubscript("__hgRun") else {
            throw JSError.message("红果解密入口缺失")
        }
        _ = run.call(withArguments: [mediaURL, keyHex])
        // JSCore Promise 微任务在本线程 runloop 泵送；上限 60 秒
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let done = ctx.objectForKeyedSubscript("__hgDone"),
               !done.isNull, !done.isUndefined,
               let s = done.toString(), !s.isEmpty {
                return s
            }
            if let fail = ctx.objectForKeyedSubscript("__hgFail"),
               !fail.isNull, !fail.isUndefined,
               let s = fail.toString(), !s.isEmpty {
                throw JSError.message("红果内存清单生成失败：\(s)")
            }
            RunLoop.current.run(mode: .default,
                                before: Date().addingTimeInterval(0.05))
        }
        throw JSError.message("红果内存清单生成超时")
    }

    private static func fetchJSON(url: String, headersJSON: String) -> String {
        func envelope(status: Int, headers: [String: String], body: Data) -> String {
            let obj: [String: Any] = [
                "status": status,
                "headers": headers,
                "bodyB64": body.base64EncodedString(),
            ]
            let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            return String(data: data, encoding: .utf8) ?? "{}"
        }
        guard let u = URL(string: url) else {
            return envelope(status: 0, headers: [:], body: Data())
        }
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        if let hd = headersJSON.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: hd)) as? [String: Any] {
            for (k, v) in dict { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        let sem = DispatchSemaphore(value: 0)
        var out = envelope(status: 0, headers: [:], body: Data())
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let http = resp as? HTTPURLResponse
            var headers: [String: String] = [:]
            http?.allHeaderFields.forEach { headers["\($0.key)"] = "\($0.value)" }
            out = envelope(status: http?.statusCode ?? 0,
                           headers: headers, body: data ?? Data())
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 25)
        return out
    }
}

// MARK: - 红果页面（发现 / 搜索 / 详情选集 / 播放）

struct HongguoHomeView: View {
    @State private var rows: [SeriesSummary] = []
    @State private var nextCursor = ""
    @State private var hasMore = true
    @State private var loading = true
    @State private var errorText: String?
    @State private var keyword = ""
    @State private var searching = false
    @State private var generation = 0
    @State private var mode = "discover" // discover/filter/rank
    @State private var filterRows: [FilterRow] = []
    @State private var selections: [String: [String]] = [:]
    @State private var rankItems: [RankItem] = []
    @State private var rankById: [String: Int] = [:]

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Picker("", selection: $mode) {
                            Text("推荐").tag("discover")
                            Text("筛选").tag("filter")
                            Text("热播榜").tag("rank")
                        }.pickerStyle(.segmented)
                        .onChange(of: mode) { _, m in Task { await loadMode(m) } }
                        if mode == "filter" {
                            ForEach(filterRows, id: \.key) { row in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        Text(row.name).font(.caption.bold())
                                        ForEach(row.options, id: \.value) { opt in
                                            Button(opt.name) {
                                                // 再点已选=取消该行筛选；空值=全部
                                                if selections[row.key]?.first == opt.value
                                                    || opt.value.isEmpty {
                                                    selections[row.key] = nil
                                                } else {
                                                    selections[row.key] = [opt.value]
                                                }
                                                Task { await loadFilter() }
                                            }
                                            .buttonStyle(.bordered)
                                            .tint(selections[row.key]?.first == opt.value ? Theme.accent : .secondary)
                                        }
                                    }
                                }
                            }
                        }
                        HStack(spacing: 10) {
                            TextField("搜红果短剧", text: $keyword)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .padding(12)
                                .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                .onSubmit { Task { await search() } }
                            if searching {
                                Button("取消") { Task { await reloadCurrent() } }
                            }
                        }
                        if let errorText {
                            VStack(spacing: 10) {
                                Text(errorText).font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                Button("重试") {
                                    Task { searching ? await search() : await reloadCurrent() }
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                        } else if loading && rows.isEmpty {
                            ProgressView("红果加载中…")
                                .frame(maxWidth: .infinity)
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 104), spacing: 12)],
                                spacing: 16
                            ) {
                                ForEach(rows, id: \.id) { item in
                                    NavigationLink {
                                        HongguoDetailView(summary: item)
                                    } label: {
                                        HongguoCard(item: item,
                                                    rank: mode == "rank" && !searching
                                                        ? rankById[item.id] : nil)
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        if item.id == rows.last?.id, hasMore, !loading,
                                           !nextCursor.isEmpty {
                                            Task { await loadMore() }
                                        }
                                    }
                                }
                            }
                            if loading {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                        }
                    }
                    .padding(16)
                }
                .refreshable { searching ? await search() : await reloadCurrent() }
            }
            .navigationTitle("红果短剧")
            .task { if rows.isEmpty { await loadFirst() } }
        }
    }

    private func reloadCurrent() async {
        searching = false
        keyword = ""
        await loadMode(mode)
    }

    private func deduped(_ items: [SeriesSummary]) -> [SeriesSummary] {
        var seen = Set<String>()
        return items.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    private func loadMode(_ m: String) async {
        searching = false
        if m == "filter" {
            if filterRows.isEmpty {
                do {
                    filterRows = try await HongguoService.client().shortFilterPanel()
                } catch {
                    errorText = HostErrorText.human(
                        error.localizedDescription, action: "红果筛选")
                    rows = []
                    return
                }
            }
            await loadFilter()
        } else if m == "rank" {
            generation += 1
            let gen = generation
            loading = true
            errorText = nil
            do {
                let r = try await HongguoService.client().shortRank()
                guard gen == generation else { return }
                applyRank(r, append: false)
            } catch {
                guard gen == generation else { return }
                rows = []
                errorText = HostErrorText.human(
                    error.localizedDescription, action: "红果热播榜")
            }
            loading = false
        } else { await loadFirst() }
    }

    private func applyRank(_ r: ShortRanking, append: Bool) {
        let mapped = r.items.map {
            SeriesSummary(id: $0.seriesId, title: $0.title,
                          coverUrl: $0.coverUrl,
                          episodeCount: $0.episodeCount)
        }
        if append {
            rankItems += r.items
            rows = deduped(rows + mapped)
        } else {
            rankItems = r.items
            rows = deduped(mapped)
            rankById = [:]
        }
        for item in r.items where !item.seriesId.isEmpty {
            rankById[item.seriesId] = item.position
        }
        nextCursor = r.cursor
        hasMore = r.hasMore
        if rows.isEmpty { errorText = "热播榜暂时没数据" }
    }

    private func loadFilter() async {
        generation += 1; let gen = generation
        searching = false; loading = true; errorText = nil
        do {
            let page = try await HongguoService.client().shortFilter(
                ShortFilterQuery(selections: selections.isEmpty ? nil : selections))
            guard gen == generation else { return }
            rows = deduped(page.items)
            nextCursor = page.cursor; hasMore = page.hasMore
            if rows.isEmpty { errorText = "这个筛选下没剧，换个条件" }
        } catch {
            guard gen == generation else { return }
            rows = []
            errorText = HostErrorText.human(error.localizedDescription, action: "红果筛选")
        }
        loading = false
    }
    private func loadFirst() async {
        generation += 1
        let gen = generation
        searching = false
        keyword = ""
        loading = true
        errorText = nil
        do {
            let page = try await HongguoService.client().discover()
            guard gen == generation else { return }
            rows = deduped(page.items)
            nextCursor = page.cursor
            hasMore = page.hasMore
        } catch {
            guard gen == generation else { return }
            errorText = HostErrorText.human(error.localizedDescription, action: "红果加载")
        }
        loading = false
    }

    private func search() async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { await loadFirst(); return }
        generation += 1
        let gen = generation
        searching = true
        loading = true
        errorText = nil
        do {
            let page = try await HongguoService.client().search(kw)
            guard gen == generation else { return }
            rows = deduped(page.items)
            nextCursor = page.cursor
            hasMore = page.hasMore
            if rows.isEmpty { errorText = "没搜到「\(kw)」" }
        } catch {
            guard gen == generation else { return }
            errorText = HostErrorText.human(error.localizedDescription, action: "红果搜索")
        }
        loading = false
    }

    private func loadMore() async {
        guard hasMore, !nextCursor.isEmpty, !loading else { return }
        let gen = generation
        let cursor = nextCursor
        loading = true
        do {
            if searching {
                let page = try await HongguoService.client().search(
                    keyword, options: SearchOptions(cursor: cursor))
                guard gen == generation else { return }
                rows = deduped(rows + page.items)
                nextCursor = page.cursor; hasMore = page.hasMore
            } else if mode == "filter" {
                let page = try await HongguoService.client().shortFilter(
                    ShortFilterQuery(
                        selections: selections.isEmpty ? nil : selections,
                        cursor: cursor))
                guard gen == generation else { return }
                rows = deduped(rows + page.items)
                nextCursor = page.cursor; hasMore = page.hasMore
            } else if mode == "rank" {
                let r = try await HongguoService.client().shortRank(
                    ShortRankQuery(cursor: cursor))
                guard gen == generation else { return }
                applyRank(r, append: true)
            } else {
                let page = try await HongguoService.client().discover(
                    DiscoverOptions(cursor: cursor))
                guard gen == generation else { return }
                rows = deduped(rows + page.items)
                nextCursor = page.cursor; hasMore = page.hasMore
            }
        } catch {
            guard gen == generation else { return }
            // 翻页失败不清空已加载列表，只提示
            errorText = rows.isEmpty ? "翻页失败，下拉刷新重试" : nil
            if !rows.isEmpty {
                RexActionRunner.toast("红果翻页失败，下拉刷新重试")
            }
        }
        loading = false
    }
}

private struct HongguoCard: View {
    let item: SeriesSummary
    var rank: Int? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterImage(urlString: item.coverUrl, module: nil)
            .frame(height: 148)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
            .overlay(alignment: .topLeading) {
                if let rank, rank > 0 {
                    Text("#\(rank)")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Theme.accent, in: Capsule())
                        .padding(6)
                }
            }
            Text(item.title)
                .font(.subheadline.bold())
                .lineLimit(2)
                .foregroundStyle(.primary)
            if item.episodeCount > 0 {
                Text("共\(item.episodeCount)集")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct HongguoDetailView: View {
    let summary: SeriesSummary
    @State private var series: Series?
    @State private var episodes: [Episode] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var playItem: HongguoPlayItem?
    @State private var resolvingTitle: String?
    @State private var playError: String?
    @State private var resolveGen = 0

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 14) {
                        PosterImage(urlString: summary.coverUrl, module: nil)
                        .frame(width: 96, height: 136)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(summary.title).font(.title3.bold())
                            if summary.episodeCount > 0 {
                                Text("共\(summary.episodeCount)集")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let s = series, !s.description.isEmpty {
                                Text(s.description)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(5)
                            }
                        }
                        Spacer()
                    }
                    if let errorText {
                        VStack(spacing: 10) {
                            Text(errorText).font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 30)
                    } else if loading {
                        ProgressView("选集加载中…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else {
                        Text("选集").font(.headline)
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 64), spacing: 10)],
                            spacing: 10
                        ) {
                            ForEach(Array(episodes.enumerated()), id: \.element.id) { idx, ep in
                                Button {
                                    beginPlay(index: idx)
                                } label: {
                                    Text("\(ep.number)")
                                        .font(.subheadline.bold())
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.m))
                                        .foregroundStyle(ep.playable ? .primary : .secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle(summary.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .fullScreenCover(item: Binding(
            get: {
                if let playItem { return playItem }
                if let resolvingTitle {
                    return HongguoPlayItem(url: "", title: resolvingTitle,
                                           index: 0, labels: [], urls: [])
                }
                if let playError {
                    return HongguoPlayItem(url: "", title: playError,
                                           index: 0, labels: [], urls: [])
                }
                return nil
            },
            set: {
                if $0 == nil {
                    playItem = nil
                    resolvingTitle = nil
                    playError = nil
                    resolveGen += 1
                }
            }
        )) { p in
            if p.url.isEmpty {
                PlayerLoadingView(
                    title: playError == nil ? p.title : summary.title,
                    stage: playError ?? "正在找播放地址…",
                    poster: summary.coverUrl, posterBaseURL: nil,
                    timeout: 30,
                    onCancel: { resolvingTitle = nil; playError = nil; resolveGen += 1 },
                    onRetry: { beginPlay(index: p.index) })
                .presentationBackground(.black)
            } else {
                NavigationStack {
                    DirectPlayerPage(
                        title: p.title, urlString: p.url,
                        episodeTitles: episodes.map { "\(summary.title) · 第\($0.number)集" },
                        startEpisode: p.index,
                        variantLabels: p.labels, variantURLs: p.urls,
                        startVariant: p.urls.firstIndex { $0 == p.url } ?? 0,
                        progressKey: "hongguo|\(summary.id)",
                        historyId: "hongguo|\(summary.id)",
                        historyTitle: summary.title,
                        historyPoster: summary.coverUrl,
                        historyModuleId: "hongguo",
                        historyItemId: summary.id,
                        preferPortrait: true,
                        resolveEpisodeURL: { idx in
                            guard episodes.indices.contains(idx) else { return nil }
                            do {
                                let r = try await HongguoService.playableURL(
                                    episodeId: episodes[idx].id)
                                return DirectResolvedURL(
                                    url: r.url, variantLabels: r.labels,
                                    variantURLs: r.urls)
                            } catch {
                                RexActionRunner.toast(
                                    "红果切集失败：\(error.localizedDescription)")
                                return nil
                            }
                        })
                }
                .presentationBackground(.black)
            }
        }
    }

    private func load() async {
        loading = true
        errorText = nil
        do {
            async let s = HongguoService.client().getSeries(summary.id)
            var all: [Episode] = []
            var cursor = ""
            while true {
                let page = try await HongguoService.client().listEpisodes(
                    summary.id, options: EpisodeOptions(cursor: cursor))
                all += page.items
                if !page.hasMore || page.cursor.isEmpty { break }
                cursor = page.cursor
            }
            series = try await s
            episodes = all.sorted { $0.number < $1.number }
            if episodes.isEmpty { errorText = "这部剧暂时没有可播分集" }
        } catch {
            errorText = HostErrorText.human(error.localizedDescription, action: "红果详情")
        }
        loading = false
    }

    private func beginPlay(index: Int) {
        guard episodes.indices.contains(index) else { return }
        resolveGen += 1
        let gen = resolveGen
        playError = nil
        resolvingTitle = "\(summary.title) · 第\(episodes[index].number)集"
        Task {
            do {
                let r = try await HongguoService.playableURL(
                    episodeId: episodes[index].id)
                guard gen == resolveGen else { return }
                resolvingTitle = nil
                playItem = HongguoPlayItem(
                    url: r.url,
                    title: "\(summary.title) · 第\(episodes[index].number)集",
                    index: index, labels: r.labels, urls: r.urls)
            } catch {
                guard gen == resolveGen else { return }
                resolvingTitle = nil
                playError = HostErrorText.human(
                    error.localizedDescription, action: "红果取流")
            }
        }
    }
}

private struct HongguoPlayItem: Identifiable {
    var id: String { url + "|" + title }
    var url: String
    var title: String
    var index: Int
    var labels: [String]
    var urls: [String]
}
