import XCTest

// Models.swift 容错解码：模块回包形态千奇百怪，这里钉死已实锤的容忍口径，
// 防「改一处解码、某站详情/列表全空」类回归（BUG-20 迷你影视详情空 list 同类）。
final class ModelsTests: XCTestCase {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: FlexString

    func testFlexStringCoercesNumberAndBool() throws {
        XCTAssertEqual(try decode(FlexString.self, "\"abc\"").value, "abc")
        XCTAssertEqual(try decode(FlexString.self, "123").value, "123")
        XCTAssertEqual(try decode(FlexString.self, "1.5").value, "1.5")
        XCTAssertEqual(try decode(FlexString.self, "true").value, "true")
    }

    // MARK: RegexCache

    func testRegexCacheMatchesAndFirstRange() {
        XCTAssertTrue(RegexCache.matches(#"\d+"#, in: "第12集"))
        XCTAssertFalse(RegexCache.matches(#"\d+"#, in: "无数字"))
        let range = RegexCache.firstRange(#"\d+"#, in: "第12集")
        XCTAssertEqual(range.map { String("第12集"[$0]) }, "12")
    }

    func testRegexCacheInvalidPatternFailsClosed() {
        XCTAssertNil(RegexCache.regex("["))
        XCTAssertFalse(RegexCache.matches("[", in: "x"))
        XCTAssertNil(RegexCache.firstRange("[", in: "x"))
    }

    // MARK: Category（filters/filter 别名、options 的 n/v 形态、二级 children）

    func testCategoryFilterAliasAndOptionNVForm() throws {
        let cat = try decode(Category.self, """
        {"id": 7, "name": "电影", "filter": [
          {"key": "area", "name": "地区", "value": [{"n": "大陆", "v": "cn"}]}
        ]}
        """)
        XCTAssertEqual(cat.id, "7") // 数字 id 容错转字符串
        XCTAssertEqual(cat.filters?.first?.options.first?.value, "cn")
        XCTAssertEqual(cat.filters?.first?.options.first?.name, "大陆")
    }

    func testCategoryChildrenAliasAndEmptyFiltersNil() throws {
        let cat = try decode(Category.self, """
        {"name": "电视剧", "filters": [],
         "subcategories": [{"id": "sub1", "name": "国产剧"}]}
        """)
        XCTAssertEqual(cat.id, "电视剧") // id 缺失回退 name
        XCTAssertNil(cat.filters) // 空 filters 归一为 nil，UI 不渲染空筛选行
        XCTAssertEqual(cat.children?.first?.id, "sub1")
    }

    // MARK: Item / ListResult

    func testItemNumericIdAndListPageString() throws {
        let list = try decode(ListResult.self, """
        {"page": "3", "items": [{"id": 42, "title": "片名"}]}
        """)
        XCTAssertEqual(list.page, 3)
        XCTAssertEqual(list.items.first?.id, "42")
    }

    func testListResultMissingFieldsDefault() throws {
        let list = try decode(ListResult.self, "{}")
        XCTAssertEqual(list.page, 1)
        XCTAssertTrue(list.items.isEmpty)
    }

    // MARK: DetailResult（评分别名、still 兜底链、Source id 回退）

    func testDetailRatingAliasesSkipZero() throws {
        let detail = try decode(DetailResult.self, """
        {"id": "d1", "title": "剧", "rating": 0, "score": "8.5",
         "douban_score": 7.9, "sources": []}
        """)
        XCTAssertEqual(detail.rating, 8.5) // rating=0 视为无分，落到 score
        XCTAssertEqual(detail.doubanRating, 7.9)
    }

    func testEpisodeStillFallbackChain() throws {
        let detail = try decode(DetailResult.self, """
        {"id": "d1", "title": "剧", "sources": [
          {"name": "线路一", "episodes": [
            {"name": "第1集", "still": "  ", "thumbnail": "https://x/t.jpg"},
            {"name": "第2集", "poster": "https://x/p.jpg"}
          ]}
        ]}
        """)
        let source = try XCTUnwrap(detail.sources.first)
        XCTAssertEqual(source.id, "线路一") // Source id 缺失回退 name
        XCTAssertEqual(source.episodes[0].id, "第1集") // Episode id 缺失回退 name
        XCTAssertEqual(source.episodes[0].still, "https://x/t.jpg") // 空白 still 跳过
        XCTAssertEqual(source.episodes[1].still, "https://x/p.jpg")
    }

    // MARK: ResolveResult（danmaku 四形态、headers 数字值）

    func testResolveDanmakuForms() throws {
        let forms: [(String, String?)] = [
            (#"{"url":"u","danmaku":"https://x/d.xml"}"#, "https://x/d.xml"),
            (#"{"url":"u","danmaku":["https://x/a.xml"]}"#, "https://x/a.xml"),
            (#"{"url":"u","danmaku":[{"api":"https://x/b"}]}"#, "https://x/b"),
            (#"{"url":"u","danmaku":{"url":"https://x/c"}}"#, "https://x/c"),
            (#"{"url":"u"}"#, nil),
        ]
        for (json, expected) in forms {
            XCTAssertEqual(try decode(ResolveResult.self, json).danmaku, expected, json)
        }
    }

    func testResolveHeadersNumericValues() throws {
        let r = try decode(ResolveResult.self, #"{"url":"u","headers":{"X-Num":123}}"#)
        XCTAssertEqual(r.headers?["X-Num"], "123")
    }

    // MARK: 直播判定（真实字段优先，集数不参与）

    func testResolveLiveExplicitFlagNormalizesType() throws {
        // 主播名不含「直播」、type 报 video，显式 isLive 必须成立并折进 type
        let r = try decode(ResolveResult.self,
                           #"{"url":"https://x/a.m3u8","type":"video","isLive":true}"#)
        XCTAssertTrue(r.isLiveContent)
        XCTAssertEqual(r.type, "live")
        let r2 = try decode(ResolveResult.self,
                            #"{"url":"https://x/a.m3u8","is_live":"1"}"#)
        XCTAssertTrue(r2.isLiveContent)
    }

    func testResolveLiveStreamFormAndDuration() throws {
        // .flv/rtmp 流形态兜底；时长 >0 压流形态（点播 flv 文件不误判）
        XCTAssertTrue(try decode(ResolveResult.self,
                                 #"{"url":"https://x/room.flv?token=1"}"#).isLiveContent)
        XCTAssertTrue(try decode(ResolveResult.self,
                                 #"{"url":"rtmp://x/live/room"}"#).isLiveContent)
        XCTAssertFalse(try decode(ResolveResult.self,
                                  #"{"url":"https://x/movie.flv","duration":5400}"#).isLiveContent)
        // 裸 m3u8 不猜；m3u8+duration 哨兵 0 认直播
        XCTAssertFalse(try decode(ResolveResult.self,
                                  #"{"url":"https://x/a.m3u8"}"#).isLiveContent)
        XCTAssertTrue(try decode(ResolveResult.self,
                                 #"{"url":"https://x/a.m3u8","duration":0}"#).isLiveContent)
        // 显式 false 压流形态；type=web 不被归一覆盖
        XCTAssertFalse(try decode(ResolveResult.self,
                                  #"{"url":"https://x/room.flv","isLive":false}"#).isLiveContent)
        let web = try decode(ResolveResult.self,
                             #"{"url":"https://x/page","type":"web","isLive":true}"#)
        XCTAssertEqual(web.type, "web")
    }

    func testDetailLiveNotByEpisodeCount() throws {
        // 多线路多「集」的直播间：显式 isLive 成立（旧守卫 epCount>1 套选集）
        let live = try decode(DetailResult.self, """
        {"id":"d1","title":"主播名","isLive":true,"sources":[
          {"name":"线路一","episodes":[{"name":"房间A"},{"name":"房间B"}]},
          {"name":"线路二","episodes":[{"name":"房间A"},{"name":"房间B"}]}]}
        """)
        XCTAssertTrue(live.isLiveContent)
        XCTAssertEqual(live.status, "直播") // 归一进 status 供详情页现行判据
        // 单集电影不因 epCount==1 误判直播
        let movie = try decode(DetailResult.self, """
        {"id":"d2","title":"直播间里的故事","sources":[
          {"name":"高清","episodes":[{"name":"正片"}]}]}
        """)
        XCTAssertFalse(movie.isLiveContent)
        // 显式 false 压线路名兜底
        let vod = try decode(DetailResult.self, """
        {"id":"d3","title":"剧","isLive":false,"sources":[
          {"name":"直播线路","episodes":[{"name":"第1集"}]}]}
        """)
        XCTAssertFalse(vod.isLiveContent)
    }

    func testLiveFlvRemuxGuardExpiredCapAndStageText() {
        // 半糖直播 FLV+粘性 remux：非显性手动一律挡重封装
        XCTAssertTrue(LiveClassifier.remuxBlockedForLive(
            isLive: true, url: "http://x/live/123.flv", explicitManual: false))
        XCTAssertTrue(LiveClassifier.remuxBlockedForLive(
            isLive: true, url: "rtmp://x/live/room", explicitManual: false))
        XCTAssertFalse(LiveClassifier.remuxBlockedForLive(
            isLive: true, url: "http://x/live/123.flv", explicitManual: true))
        XCTAssertFalse(LiveClassifier.remuxBlockedForLive(
            isLive: true, url: "https://x/live.m3u8", explicitManual: false))
        XCTAssertFalse(LiveClassifier.remuxBlockedForLive(
            isLive: false, url: "https://x/movie.flv", explicitManual: false))
        // 过期重取同集封顶 1 次
        XCTAssertTrue(LiveClassifier.expiredRefetchAllowed(count: 0))
        XCTAssertFalse(LiveClassifier.expiredRefetchAllowed(count: 1))
        // 内部话不上屏
        XCTAssertEqual(PlayerStageText.human("探测流形态…"), "正在准备播放…")
        XCTAssertEqual(PlayerStageText.human("重封装中（HEVC-in-TS）…"), "正在准备播放…")
        XCTAssertEqual(PlayerStageText.human("预缓冲 3/12 秒…"), "正在准备播放…")
        XCTAssertEqual(PlayerStageText.human("链接已过期，重新取链…"), "正在重新连接…")
        XCTAssertEqual(PlayerStageText.human("正在准备播放…"), "正在准备播放…")
    }

    func testItemLiveFlagNormalizesStatus() throws {
        let item = try decode(Item.self,
                              #"{"id":"i1","title":"主播名","type":"live"}"#)
        XCTAssertTrue(item.isLiveContent)
        XCTAssertEqual(item.status, "直播")
    }

    // MARK: Rex 数据契约（1.2.0 全表归一/诊断/上下文）

    func testRexItemFullTableNormalization() throws {
        let item = try decode(Item.self, """
        {"id": 9, "type": "tmdb", "title": "剧", "subtitle": "副题",
         "posterPath": "/p.jpg", "backdropPaths": ["/b1.jpg", "/b1.jpg", "/b2.jpg"],
         "description": "简介", "releaseDate": "2026-01-01", "mediaType": "tv",
         "rating": "8.1", "genreItems": [{"id": 18, "title": "剧情"}],
         "peoples": [{"id": 1, "title": "演员甲", "avatar": "a.jpg", "role": "主角"}],
         "playerType": "app", "customHeaders": {"Referer": "https://x"},
         "externalSubtitles": [{"url": "https://x/s.vtt", "title": "中文", "lang": "zh"}],
         "relatedItems": [{"id": "r1", "title": "相似"}]}
        """)
        XCTAssertEqual(item.poster, "/p.jpg")
        XCTAssertEqual(item.backdrop, "/b1.jpg")
        XCTAssertEqual(item.backdropPaths, ["/b1.jpg", "/b2.jpg"])
        XCTAssertEqual(item.summary, "简介")
        XCTAssertEqual(item.genres, ["剧情"])
        XCTAssertEqual(item.peoples?.first?.name, "演员甲")
        XCTAssertEqual(item.peoples?.first?.character, "主角")
        XCTAssertEqual(item.playerType, .app)
        XCTAssertEqual(item.externalSubtitles?.first?.lang, "zh")
        XCTAssertEqual(item.relatedItems?.first?.title, "相似")
        XCTAssertTrue(item.droppedFields.isEmpty)
    }

    func testRexDetailEpisodeItemsSynthesizeSourceAndDiagnostics() throws {
        let detail = try decode(DetailResult.self, """
        {"id": "d1", "title": "剧", "mediaType": "tv", "tmdbId": 123,
         "backdropPaths": ["https://x/b.jpg"],
         "peoples": [{"title": "演员甲", "role": "主角"}],
         "relatedItems": [{"id": "r1", "title": "相似"}],
         "episodeItems": [
           {"id": "e1", "title": "第一集", "overview": "集简介",
            "airDate": "2026-01-02", "runtime": 45, "season": 1, "episode": 1,
            "still": "https://x/still.jpg"}
         ],
         "continuousPlay": true, "playerType": "system"}
        """)
        XCTAssertEqual(detail.sources.count, 1)
        XCTAssertEqual(detail.sources.first?.episodes.first?.name, "第一集")
        XCTAssertEqual(detail.sources.first?.episodes.first?.overview, "集简介")
        XCTAssertEqual(detail.cast?.first?.name, "演员甲")
        XCTAssertEqual(detail.allStills, ["https://x/b.jpg", "https://x/still.jpg"])
        XCTAssertEqual(detail.continuousPlay, true)
        XCTAssertEqual(detail.playerType, .system)
        let ctx = detail.playbackContext(episode: detail.sources.first?.episodes.first)
        XCTAssertEqual(ctx.tmdbId, "123")
        XCTAssertEqual(ctx.season, "1")
        XCTAssertEqual(ctx.episode, "1")
        XCTAssertNil(ctx.params(includeTitle: false)["title"])
        XCTAssertEqual(ctx.params(includeTitle: true)["title"], "剧")
    }


    // MARK: 1.2.2 childItems/link-only 合成线路（真机一堆暂无播放源）

    func testDetailChildItemsPlayableLinesSynthesizeSources() throws {
        // Rex 线路形态：childItems 同 id 多线（共用详情 link 作 id）、
        // type:url + videoUrl + headers/playerType 逐线保留，不按 id 去重丢线
        let detail = try decode(DetailResult.self, """
        {"id": "m1", "type": "url", "title": "片", "link": "mod:m1",
         "childItems": [
           {"id": "mod:m1", "link": "mod:m1", "type": "url",
            "title": "原画", "videoUrl": "https://x/orig.m3u8",
            "playerType": "app",
            "customHeaders": {"Referer": "https://x/"}},
           {"id": "mod:m1", "link": "mod:m1", "type": "url",
            "title": "1080P", "videoUrl": "https://x/1080.m3u8"}
         ]}
        """)
        XCTAssertEqual(detail.sources.count, 2)
        XCTAssertEqual(detail.sources.first?.name, "原画")
        XCTAssertEqual(detail.sources.last?.name, "1080P")
        XCTAssertEqual(detail.sources.first?.episodes.first?.videoUrl,
                       "https://x/orig.m3u8")
        XCTAssertEqual(detail.sources.first?.episodes.first?.link, "mod:m1")
        XCTAssertEqual(detail.sources.first?.customHeaders?["Referer"],
                       "https://x/")
        XCTAssertEqual(detail.sources.first?.playerType, .app)
        XCTAssertTrue(detail.hasPlayableEpisodes)
    }

    func testDetailChildItemsLinkOnlyAndNavigationNotSynthesized() throws {
        // child 线只有 link 无 videoUrl（取流认 link）也合成
        let linked = try decode(DetailResult.self, """
        {"id": "m2", "type": "url", "title": "片", "link": "mod:m2",
         "childItems": [{"id": "mod:m2", "link": "mod:m2",
                         "type": "url", "title": "正片"}]}
        """)
        XCTAssertEqual(linked.sources.count, 1)
        XCTAssertEqual(linked.sources.first?.episodes.first?.link, "mod:m2")
        XCTAssertNil(linked.sources.first?.episodes.first?.videoUrl)
        // 下级 childItems（type:detail 分类/季）不合成播放源
        let nav = try decode(DetailResult.self, """
        {"id": "cat", "title": "分类", "link": "mod:cat",
         "childItems": [{"id": "v1", "type": "detail", "title": "某片",
                         "link": "mod:v1"}]}
        """)
        XCTAssertTrue(nav.sources.isEmpty)
        XCTAssertFalse(nav.hasPlayableEpisodes)
    }

    func testDetailLinkOnlySynthesizesSource() throws {
        // SOOP/Stripchat 形态：type:url 详情只带 link，
        // loadResource 认 link，合成单线不显暂无播放源
        let live = try decode(DetailResult.self, """
        {"id": "soop:uid:123", "type": "url", "mediaType": "movie",
         "title": "直播间", "link": "soop:uid:123",
         "playerType": "app", "isLive": true}
        """)
        XCTAssertEqual(live.sources.count, 1)
        XCTAssertEqual(live.sources.first?.name, "直播")
        XCTAssertEqual(live.sources.first?.episodes.first?.link,
                       "soop:uid:123")
        let ctx = live.playbackContext(
            episode: live.sources.first?.episodes.first)
        XCTAssertEqual(ctx.link, "soop:uid:123")
        // 无 type 只带 link 的单片同样合成（取流失败人话报错，
        // 好过死按钮暂无播放源）
        let plain = try decode(DetailResult.self, """
        {"id": "p1", "title": "单片", "link": "mod:p1"}
        """)
        XCTAssertEqual(plain.sources.count, 1)
        XCTAssertEqual(plain.sources.first?.name, "播放资源")
        // 导航型详情（person）只带 link 不合成
        let person = try decode(DetailResult.self, """
        {"id": "a1", "type": "person", "mediaType": "person",
         "title": "演员", "link": "mod:a1"}
        """)
        XCTAssertTrue(person.sources.isEmpty)
        // KBJ Panda 形态：type:detail 直播间只带 link、
        // childItems 空，须合成单线（真机 0 线路实锤，
        // detail 不是导航型）
        let panda = try decode(DetailResult.self, """
        {"id": "kbj:1", "type": "detail", "title": "直播间",
         "link": "kbj:1", "isLive": true}
        """)
        XCTAssertEqual(panda.sources.count, 1)
        XCTAssertEqual(panda.sources.first?.episodes.first?.link,
                       "kbj:1")
        // type:detail 带导航 childItems：自身 link 仍出线，
        // 子条目行并存下钻（全量自查 6，0 线路根因二）
        let drill = try decode(DetailResult.self, """
        {"id": "d9", "type": "detail", "title": "剧", "link": "mod:d9",
         "childItems": [{"id": "v1", "type": "detail",
                         "title": "某集", "link": "mod:v1"}]}
        """)
        XCTAssertEqual(drill.sources.count, 1)
        XCTAssertEqual(drill.sources.first?.episodes.first?.link,
                       "mod:d9")
        // 无 type 目录页带下级仍不合成
        let dir = try decode(DetailResult.self, """
        {"id": "d10", "title": "目录", "link": "mod:d10",
         "childItems": [{"id": "v2", "type": "detail",
                         "title": "某集", "link": "mod:v2"}]}
        """)
        XCTAssertTrue(dir.sources.isEmpty)
    }

    func testDetailSynthesizePriorityAndExistingSourcesKept() throws {
        // episodeItems 优先于 childItems 线路
        let both = try decode(DetailResult.self, """
        {"id": "b1", "type": "url", "title": "剧", "link": "mod:b1",
         "episodeItems": [{"id": "e1", "title": "第1集"}],
         "childItems": [{"id": "mod:b1", "link": "mod:b1",
                         "type": "url", "title": "原画",
                         "videoUrl": "https://x/o.m3u8"}]}
        """)
        XCTAssertEqual(both.sources.count, 1)
        XCTAssertEqual(both.sources.first?.episodes.first?.name, "第1集")
        // 已有可播 sources 不被 child/link 覆盖
        let real = try decode(DetailResult.self, """
        {"id": "r1", "type": "url", "title": "片", "link": "mod:r1",
         "sources": [{"id": "s1", "name": "百度",
                      "episodes": [{"id": "e1", "name": "正片"}]}],
         "childItems": [{"id": "mod:r1", "link": "mod:r1",
                         "type": "url", "title": "原画",
                         "videoUrl": "https://x/o.m3u8"}]}
        """)
        XCTAssertEqual(real.sources.count, 1)
        XCTAssertEqual(real.sources.first?.name, "百度")
        // sources 全线空集 + link-only：合成替换空线
        let emptyLine = try decode(DetailResult.self, """
        {"id": "e9", "type": "url", "title": "片", "link": "mod:e9",
         "sources": [{"id": "s1", "name": "空线", "episodes": []}]}
        """)
        XCTAssertEqual(emptyLine.sources.count, 1)
        XCTAssertEqual(emptyLine.sources.first?.episodes.first?.link,
                       "mod:e9")
        // videoUrl 直达（无 child/link 线路）合成单线
        let direct = try decode(DetailResult.self, """
        {"id": "v9", "title": "直达", "videoUrl": "https://x/v.mp4"}
        """)
        XCTAssertEqual(direct.sources.first?.episodes.first?.videoUrl,
                       "https://x/v.mp4")
    }

    func testRexDroppedFieldDiagnosticAndResolveAliases() throws {
        let detail = try decode(DetailResult.self, """
        {"id": "d1", "title": "剧", "relatedItems": "不是数组", "sources": []}
        """)
        XCTAssertTrue(detail.droppedFields.contains("relatedItems"))
        XCTAssertTrue(detail.droppedFields.contains("type")) // type 缺失记诊断（F4）
        XCTAssertTrue(detail.contractDiagnostics.contains { $0.field == "relatedItems" })
        let r = try decode(ResolveResult.self, """
        {"name": "4K", "url": "https://x/v.m3u8", "playerType": "system",
         "customHeaders": {"Referer": "https://x"},
         "externalSubtitles": [{"url": "https://x/s.vtt", "title": "中文", "lang": "zh"}],
         "variants": [{"name": "1080P", "url": "https://x/1080.m3u8",
                       "description": "高清", "playerType": "app"}]}
        """)
        XCTAssertEqual(r.playerType, .system)
        XCTAssertEqual(r.headers?["Referer"], "https://x")
        XCTAssertEqual(r.subtitles?.first?.label, "中文")
        XCTAssertEqual(r.subtitles?.first?.lang, "zh")
        XCTAssertEqual(r.variants?.first?.label, "1080P")
        XCTAssertEqual(r.variants?.first?.playerType, .app)
    }

    func testModuleValidatorAndI18n() {
        let bad: [String: Any] = [
            "id": "x", "modules": [
                ["id": "res", "functionName": "res", "type": "stream"],
                ["id": "s", "functionName": "s", "type": "search"],
            ],
            "globalParams": [["name": "k", "title": "密钥", "type": "password", "value": 123]],
        ]
        let issues = ModuleValidator.validate(metadata: bad).map { $0.field }
        XCTAssertTrue(issues.contains("title"))
        XCTAssertTrue(issues.contains("loadResource"))
        XCTAssertTrue(issues.contains("search"))
        XCTAssertTrue(issues.contains("param.k.value"))
        let dicts = ["zh-Hant": ["首页": "首頁"], "zh": ["首页": "主页"]]
        XCTAssertEqual(ModuleI18n.translate("首页", language: "zh-TW", dictionaries: dicts), "首頁")
        XCTAssertEqual(ModuleI18n.translate("首页", language: "zh_CN", dictionaries: dicts), "主页")
        XCTAssertEqual(ModuleI18n.translate("未知", language: "en", dictionaries: dicts), "未知")
    }

    // MARK: JSONValue

    func testJSONValueRoundTripAndFoundation() throws {
        let value = try decode(JSONValue.self, #"{"a":[1,"x",true,null]}"#)
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), value)
        let foundation = try XCTUnwrap(value.foundation as? [String: Any])
        let array = try XCTUnwrap(foundation["a"] as? [Any])
        XCTAssertEqual(array.count, 4)
        XCTAssertTrue(array[3] is NSNull)
    }
    // MARK: 监工1.2.0退修 F1 数组形态 / F4-F7 / actions / videoUrl

    func testRexArrayFormsHomeDetailResource() throws {
        // example-module.js 形态：loadHome/loadDetail/loadResource 全回数组
        let home = try decode(HomeResult.self, """
        [{"id":"1","type":"url","title":"示例片","subtitle":"2026",
          "posterPath":"https://example.com/p.jpg",
          "backdropPaths":["https://example.com/b.jpg"],
          "description":"简介","link":"https://example.com/detail/1"}]
        """)
        XCTAssertEqual(home.items.first?.title, "示例片")
        XCTAssertEqual(home.items.first?.poster, "https://example.com/p.jpg")
        XCTAssertTrue(home.categories.isEmpty)
        let list = try decode(ListResult.self,
                              #"[{"id":"1","type":"url","title":"片"}]"#)
        XCTAssertEqual(list.items.count, 1)
        XCTAssertEqual(list.page, 1)
        let detail = try decode(DetailResult.self, """
        [{"id":"1","type":"url","title":"示例片",
          "episodeItems":[{"id":"e1","title":"第1集"}],
          "relatedItems":[],"peoples":[]}]
        """)
        XCTAssertEqual(detail.title, "示例片")
        XCTAssertEqual(detail.sources.first?.episodes.first?.name, "第1集")
        XCTAssertFalse(detail.droppedFields.contains("relatedItems")) // 空不误报
        let res = try decode(ResolveResult.self, """
        [{"name":"1080P","url":"https://example.com/v.m3u8",
          "description":"高清","customHeaders":{},"playerType":""},
         {"name":"720P","url":"https://example.com/720.m3u8","playerType":"app"}]
        """)
        XCTAssertEqual(res.url, "https://example.com/v.m3u8")
        XCTAssertEqual(res.variants?.count, 2)
        XCTAssertEqual(res.variants?.last?.label, "720P")
        XCTAssertNil(res.playerType) // playerType:"" 未声明（F6）
        XCTAssertEqual(res.variants?.last?.playerType, .app)
    }

    func testRexArrayEmptyDetailResourceHumanError() {
        XCTAssertThrowsError(try decode(DetailResult.self, "[]")) { error in
            XCTAssertTrue("\(error)".contains("loadDetail"))
        }
        XCTAssertThrowsError(try decode(ResolveResult.self, "[]")) { error in
            XCTAssertTrue("\(error)".contains("loadResource"))
        }
        // 首页空数组是合法无内容，不抛
        XCTAssertNoThrow(try decode(HomeResult.self, "[]"))
    }

    func testItemIdTypeMissingDiagnosticsAndMediaTypeNotType() throws {
        let item = try decode(Item.self,
                              #"{"title":"无id无type","mediaType":"tv"}"#)
        XCTAssertFalse(item.id.isEmpty) // 临时 id 仍合成保身份
        XCTAssertTrue(item.droppedFields.contains("id"))
        XCTAssertTrue(item.droppedFields.contains("type"))
        XCTAssertNil(item.type) // mediaType 不进 type（F4）
        XCTAssertEqual(item.mediaType, "tv")
        XCTAssertTrue(item.contractDiagnostics.contains { $0.field == "id" })
        XCTAssertTrue(item.contractDiagnostics.contains { $0.field == "type" })
        // droppedFields 编解码往返不丢（F5 入 CodingKeys）
        let data = try JSONEncoder().encode(item)
        let back = try JSONDecoder().decode(Item.self, from: data)
        XCTAssertTrue(back.droppedFields.contains("id"))
        XCTAssertEqual(back.id, item.id)
    }

    func testScalarShapeWrongDiagnosticsAndNullNotDropped() throws {
        let item = try decode(Item.self, """
        {"id":"1","type":"url","title":"片","rating":"abc",
         "playerType":"weird","customHeaders":"不是对象",
         "relatedItems":null,"season":"x"}
        """)
        for field in ["rating", "playerType", "customHeaders", "season"] {
            XCTAssertTrue(item.droppedFields.contains(field), field)
        }
        XCTAssertFalse(item.droppedFields.contains("relatedItems")) // null 不误报
        XCTAssertNil(item.rating)
        XCTAssertNil(item.playerType)
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","relatedItems":[],
         "rating":"abc","playerType":"weird","sources":[]}
        """)
        XCTAssertTrue(detail.droppedFields.contains("rating"))
        XCTAssertTrue(detail.droppedFields.contains("playerType"))
        XCTAssertFalse(detail.contractDiagnostics.contains {
            $0.field == "relatedItems"
        }) // 空 relatedItems 不报缺失
    }

    func testPlayerTypeParseEmptyNilAutoExplicit() {
        XCTAssertNil(PlayerTypeHint.parse(""))
        XCTAssertNil(PlayerTypeHint.parse("  "))
        XCTAssertNil(PlayerTypeHint.parse(nil))
        XCTAssertEqual(PlayerTypeHint.parse("auto"), .auto)
        XCTAssertEqual(PlayerTypeHint.parse("system"), .system)
        XCTAssertNil(PlayerTypeHint.parse("weird"))
    }

    func testAVFailureFallbackRouteNeverStrikes() {
        // AV 起始失败先 AE（默认 AE 口径的回退序）
        XCTAssertEqual(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: false, hdrRoutedFS: false,
            aetherFailed: false, fsFailed: false, remuxFailed: false), "aether")
        // AE 已失败过试 FS，不弹回 AE 互踢也不罢工
        XCTAssertEqual(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: false, hdrRoutedFS: false,
            aetherFailed: true, fsFailed: false, remuxFailed: false), "fsplayer")
        // AE/FS 都失败过试重封装
        XCTAssertEqual(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: false, hdrRoutedFS: false,
            aetherFailed: true, fsFailed: true, remuxFailed: false), "remux")
        // 直播不进重封装，AE/FS 都失败过才停错误页
        XCTAssertNil(KernelFallbackRoute.afterAVFailure(
            isLive: true, hasSeparateAudio: false, hdrRoutedFS: false,
            aetherFailed: true, fsFailed: true, remuxFailed: false))
        // 分离音轨先重封装合流；HDR 转 SDR 先 FS
        XCTAssertEqual(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: true, hdrRoutedFS: false,
            aetherFailed: false, fsFailed: false, remuxFailed: false), "remux")
        XCTAssertEqual(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: false, hdrRoutedFS: true,
            aetherFailed: false, fsFailed: false, remuxFailed: false), "fsplayer")
        // 三者都失败过回 nil 防环
        XCTAssertNil(KernelFallbackRoute.afterAVFailure(
            isLive: false, hasSeparateAudio: false, hdrRoutedFS: false,
            aetherFailed: true, fsFailed: true, remuxFailed: true))
    }

    func testCrashClampBoundaries() throws {
        // flexInt 2^63 边界：旧版 v<=Double(Int.max) 时 Int(2^63) trap
        let item = try decode(Item.self, """
        {"id":"1","type":"url","title":"片",
         "season":9223372036854775808,"episode":1e30,"runtime":-9223372036854775808}
        """)
        XCTAssertNil(item.season)
        XCTAssertNil(item.episode)
        XCTAssertEqual(item.runtime, Int.min)
        // playbackContext duration 1e30 不崩且钳制
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","duration":1e30,"sources":[]}
        """)
        XCTAssertEqual(detail.playbackContext().runtime, "31536000")
        let nanDetail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","duration":"nan","sources":[]}
        """)
        XCTAssertEqual(nanDetail.playbackContext().runtime, "")
    }

    func testItemActionsFullTableRoundTripAndDetailVideoUrl() throws {
        let item = try decode(Item.self, """
        {"id":"1","type":"url","title":"片","actions":[
          {"id":"fav","title":"收藏","functionName":"toggleFav","icon":"heart","n":3}]}
        """)
        XCTAssertEqual(item.actions?.first?.id, "fav")
        XCTAssertEqual(item.actions?.first?.functionName, "toggleFav")
        XCTAssertEqual(item.actions?.first?.extra["icon"], .string("heart"))
        let data = try JSONEncoder().encode(item)
        let back = try JSONDecoder().decode(Item.self, from: data)
        XCTAssertEqual(back.actions, item.actions) // 全表往返不丢未知字段
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧",
         "videoUrl":"https://x/direct.m3u8","sources":[]}
        """)
        XCTAssertEqual(detail.videoUrl, "https://x/direct.m3u8")
        let dData = try JSONEncoder().encode(detail)
        XCTAssertEqual(try JSONDecoder().decode(DetailResult.self, from: dData)
            .videoUrl, "https://x/direct.m3u8")
    }

    func testPosterResolverRelativeBase() {
        XCTAssertEqual(PosterURLResolver.resolve("/p.jpg",
                                                 base: "https://example.com/api/"),
                       "https://example.com/p.jpg")
        XCTAssertEqual(PosterURLResolver.resolve("img/p.jpg",
                                                 base: "https://example.com/api/"),
                       "https://example.com/api/img/p.jpg")
        XCTAssertEqual(PosterURLResolver.resolve("https://cdn.x/p.jpg",
                                                 base: "https://example.com"),
                       "https://cdn.x/p.jpg")
        XCTAssertEqual(PosterURLResolver.resolve("/p.jpg", base: nil), "/p.jpg")
        XCTAssertNil(PosterURLResolver.resolve("", base: "https://example.com"))
        // TMDB 原始路径：CDN 目录拼接，不被 RFC 相对解析丢尺寸段
        XCTAssertEqual(PosterURLResolver.resolve(
            "/abc.jpg", base: PosterURLResolver.tmdbImageBase),
            "https://image.tmdb.org/t/p/w500/abc.jpg")
        XCTAssertEqual(PosterURLResolver.resolve(
            "https://cdn.x/p.jpg", base: PosterURLResolver.tmdbImageBase),
            "https://cdn.x/p.jpg")
    }

    func testImageBaseURLSourcePriority() {
        // 落盘 metadata 声明优先于已存参数与声明默认值
        XCTAssertEqual(JSModule.resolveImageBase(
            stored: "https://meta.example.com/",
            savedConfig: ["baseUrl": "https://saved.example.com/"],
            declarationJSONs: [#"{"globalParams":[{"name":"baseUrl","value":"https://decl.example.com/"}]}"#]),
            "https://meta.example.com/")
        // 畸形落盘不遮蔽已存参数值
        XCTAssertEqual(JSModule.resolveImageBase(
            stored: "not a url",
            savedConfig: ["imageBaseUrl": "https://saved.example.com/img/"],
            declarationJSONs: [nil]),
            "https://saved.example.com/img/")
        // 声明默认值：globalParams 首 placeholders（官方 input 默认）
        XCTAssertEqual(JSModule.resolveImageBase(
            stored: nil, savedConfig: [:],
            declarationJSONs: [#"{"globalParams":[{"name":"baseUrl","type":"input","placeholders":[{"value":"https://decl.example.com/"}]}]}"#]),
            "https://decl.example.com/")
        // configSchema 数组条目 key 命中
        XCTAssertEqual(JSModule.resolveImageBase(
            stored: nil, savedConfig: [:],
            declarationJSONs: [#"[{"key":"baseURL","default":"https://cfg.example.com/"}]"#]),
            "https://cfg.example.com/")
        // 全无声明=nil，不拼 link 域名不猜站方域名
        XCTAssertNil(JSModule.resolveImageBase(
            stored: nil, savedConfig: ["other": "https://x.example.com"],
            declarationJSONs: [#"{"globalParams":[{"name":"token","value":"https://x.example.com"}]}"#]))
        // JSModule 落盘字段往返 + 旧盘缺键解码
        let m = JSModule(id: "m1", name: "M", version: "1", icon: nil,
                         code: "", sourceURL: nil, configSchemaJSON: nil,
                         capabilities: nil, envPaths: nil, readme: nil,
                         subscriptionId: nil, subscriptionName: nil,
                         subscriptionURL: nil,
                         baseUrl: "https://meta.example.com/")
        XCTAssertEqual(m.imageBaseURL, "https://meta.example.com/")
    }

    func testModuleValidatorJSONEntryAndJSModuleDiagnostics() throws {
        let bad = Data(#"{"id":"x","modules":[]}"#.utf8)
        XCTAssertFalse(ModuleValidator.validate(jsonData: bad).isEmpty)
        XCTAssertEqual(ModuleValidator.validate(jsonData: Data("nope".utf8))
            .first?.field, "WidgetMetadata")
        var module = JSModule(id: "m1", name: "模块", version: "1.0.0",
                              code: "")
        XCTAssertTrue(module.contractDiagnostics.isEmpty) // 旧 Hamo 不误报
        module.requiredVersion = "0.0.6"
        module.actionsJSON = #"{"globalActions":[{"id":"a"}]}"#
        let fields = module.contractDiagnostics.map { $0.field }
        XCTAssertTrue(fields.contains("globalActions.functionName"))
        XCTAssertEqual(module.displayName(
            language: "zh-TW",
            i18nJSON: #"{"zh-Hant":{"模块":"模組"}}"#), "模組")
        // 落盘词典版（片⑤集成）：i18nJSON 存 JSModule 后直调
        module.i18nJSON = #"{"zh-Hant":{"模块":"模組"}}"#
        XCTAssertEqual(module.displayName(language: "zh-TW"), "模組")
        XCTAssertEqual(module.displayName(language: "en"), "模块")
    }

    func testVariantsSameIdDifferentUrlKept() throws {
        // 同 id（label 兜底相同）不同 url 是不同档逐条保留，
        // 只去完全相同条目，重复 id 消歧（片④边界/片⑤集成）
        let json = """
        {"url":"https://x/a.m3u8","variants":[
          {"label":"4K","url":"https://x/a.m3u8"},
          {"label":"4K","url":"https://x/b.m3u8"},
          {"label":"4K","url":"https://x/a.m3u8"}]}
        """
        let r = try JSONDecoder().decode(
            ResolveResult.self, from: Data(json.utf8))
        XCTAssertEqual(r.variants?.map { $0.url },
                       ["https://x/a.m3u8", "https://x/b.m3u8"])
        XCTAssertEqual(r.variants?.map { $0.id }, ["4K", "4K#2"])
        // Rex 数组形态同口径
        let arr = """
        [{"name":"4K","url":"https://x/a.m3u8"},
         {"name":"4K","url":"https://x/b.m3u8"}]
        """
        let r2 = try JSONDecoder().decode(
            ResolveResult.self, from: Data(arr.utf8))
        XCTAssertEqual(r2.variants?.count, 2)
        XCTAssertEqual(Set(r2.variants?.map { $0.id } ?? []).count, 2)
    }

    // MARK: 审计退修片①二轮 P1/P2

    func testAuditP1DetailIsLiveNotDroppedAndRatingInf() throws {
        // isLive 明明给了不许误报 dropped（旧版诊断在赋值前读 nil）
        let live = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"主播","isLive":true,"sources":[]}
        """)
        XCTAssertTrue(live.isLiveContent)
        XCTAssertFalse(live.droppedFields.contains("isLive"))
        let vod = try decode(DetailResult.self, """
        {"id":"d2","type":"url","title":"剧","isLive":false,"sources":[]}
        """)
        XCTAssertFalse(vod.droppedFields.contains("isLive"))
        // rating inf/1e999 不上屏，落别名或 nil 并记 dropped
        let inf = try decode(DetailResult.self, """
        {"id":"d3","type":"url","title":"剧","rating":"inf","score":"8.5",
         "doubanRating":"1e999","sources":[]}
        """)
        XCTAssertEqual(inf.rating, 8.5)
        XCTAssertNil(inf.doubanRating)
        XCTAssertTrue(inf.droppedFields.contains("doubanRating"))
    }

    func testAuditP1StringListObjectForms() throws {
        // 对象形态死分支：genres/backdropPaths/actors 对象数组全认
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧",
         "genres":[{"title":"剧情"},{"name":"悬疑"}],
         "backdropPaths":[{"url":"https://x/b1.jpg"},{"path":"https://x/b2.jpg"}],
         "actors":[{"name":"演员甲"},{"title":"演员乙"}],
         "sources":[]}
        """)
        XCTAssertEqual(detail.genres, ["剧情", "悬疑"])
        XCTAssertEqual(detail.backdropPaths,
                       ["https://x/b1.jpg", "https://x/b2.jpg"])
        XCTAssertEqual(detail.actors, ["演员甲", "演员乙"])
        XCTAssertFalse(detail.droppedFields.contains("genres"))
        XCTAssertFalse(detail.droppedFields.contains("actors"))
        // 混排 + 单对象形态
        let item = try decode(Item.self, """
        {"id":"1","type":"url","title":"片",
         "genres":["剧情",{"title":"悬疑"}],
         "backdropPaths":{"url":"https://x/b.jpg"}}
        """)
        XCTAssertEqual(item.genres, ["剧情", "悬疑"])
        XCTAssertEqual(item.backdropPaths, ["https://x/b.jpg"])
        // 空集合不误报 dropped、不遮蔽 genreItems 兜底
        let empty = try decode(Item.self, """
        {"id":"2","type":"url","title":"片","genres":[],
         "genreItems":[{"id":1,"title":"剧情"}],"backdropPaths":[]}
        """)
        XCTAssertEqual(empty.genres, ["剧情"])
        XCTAssertFalse(empty.droppedFields.contains("genres"))
        XCTAssertFalse(empty.droppedFields.contains("backdropPaths"))
        // 对象无可用键 = 形态错记 dropped，不静默吞
        let bad = try decode(Item.self, """
        {"id":"3","type":"url","title":"片","genres":[{"id":7}]}
        """)
        XCTAssertTrue(bad.droppedFields.contains("genres"))
    }

    func testPeopleCleanerLabelAndEmptyArrayCaliber() throws {
        // #414：标签带分隔符才剥，演员甲是真名不剥成甲
        let labeled = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧",
         "actors":["演员：张三","导演 李四","演员甲"],
         "sources":[]}
        """)
        XCTAssertEqual(labeled.actors, ["张三", "李四", "演员甲"])
        // 空集合不误报 dropped（peoples/backdropPaths 同口径）
        let empty = try decode(Item.self, """
        {"id":"1","type":"url","title":"片","peoples":[],
         "backdropPaths":[]}
        """)
        XCTAssertFalse(empty.droppedFields.contains("peoples"))
        XCTAssertFalse(empty.droppedFields.contains("backdropPaths"))
        // 非空全废仍记 dropped，不静默吞
        let bad = try decode(Item.self, """
        {"id":"2","type":"url","title":"片",
         "peoples":[{"name":"[a=cr:{x}]"}],
         "backdropPaths":["[a=cr:{x}]"]}
        """)
        XCTAssertTrue(bad.droppedFields.contains("peoples"))
        XCTAssertTrue(bad.droppedFields.contains("backdropPaths"))
        // Detail peoples 同口径：空集合不误报、非空全废记 dropped
        let detailEmpty = try decode(DetailResult.self, """
        {"id":"d2","type":"url","title":"剧","peoples":[],"sources":[]}
        """)
        XCTAssertFalse(detailEmpty.droppedFields.contains("peoples"))
        let detailBad = try decode(DetailResult.self, """
        {"id":"d3","type":"url","title":"剧",
         "peoples":[{"name":"[a=cr:{x}]"}],"sources":[]}
        """)
        XCTAssertTrue(detailBad.droppedFields.contains("peoples"))
    }

    func testPeopleCleanerCatBBCodeActorDirector() {
        // 猫源真机形态：BBCode 段内 JSON 含逗号，旧拆分切碎上屏
        let actor = #"[a=cr:{"id":"s-1-pifu","name":"皮弗"}]皮弗[/a],[a=cr:{"id":"s-2-zhangsan","name":"张三"}]张三[/a]"#
        XCTAssertEqual(PeopleCleaner.names(from: actor), ["皮弗", "张三"])
        // 导演单段：显示名含空格整名保留，不显原始代码
        let director = #"[a=cr:{"id":"s-5-Giacomo+Ciarrapico","name":"Giacomo Ciarrapico"}]Giacomo Ciarrapico[/a]"#
        XCTAssertEqual(PeopleCleaner.names(from: director),
                       ["Giacomo Ciarrapico"])
        // json 后缺 ] 的变体 + 显示名缺失时 json name 兜底
        XCTAssertEqual(
            PeopleCleaner.names(
                from: #"[a=cr:{"id":"s-3-lisi","name":"李四"}[/a]"#),
            ["李四"])
        // 有 BBCode 段但无真名：回空，绝不拆碎片上屏
        XCTAssertEqual(PeopleCleaner.names(from: "[a=cr:{x}][/a]"), [])
        // 普通分隔串不回归
        XCTAssertEqual(PeopleCleaner.names(from: "张三、李四/王五"),
                       ["张三", "李四", "王五"])
    }

    func testAuditP1ContractDiagnosticsNoFakeModulesAndParseFailure() {
        var module = JSModule(id: "m1", name: "模块", version: "1.0.0",
                              code: "")
        module.requiredVersion = "0.0.6"
        module.paramsJSON = #"{"globalParams":[]}"#
        // modules 未落盘不报假「入口列表缺失」
        XCTAssertFalse(module.contractDiagnostics.contains {
            $0.field == "modules"
        })
        // 落盘 JSON 损坏明示，不静默
        module.paramsJSON = "{损坏"
        XCTAssertTrue(module.contractDiagnostics.contains {
            $0.field == "paramsJSON"
        })
        module.actionsJSON = #"["不是对象"]"#
        XCTAssertTrue(module.contractDiagnostics.contains {
            $0.field == "actionsJSON"
        })
        // Validator 形态错与缺失分开
        let issues = ModuleValidator.validate(metadata: [
            "id": 123, "title": "t", "version": "1",
            "requiredVersion": "0.0.6", "modules": "不是数组",
            "globalParams": ["name": "k"],
        ])
        XCTAssertTrue(issues.contains {
            $0.field == "id" && $0.issue.contains("形态错误")
        })
        XCTAssertTrue(issues.contains {
            $0.field == "modules" && $0.issue.contains("形态错误")
        })
        XCTAssertTrue(issues.contains {
            $0.field == "globalParams" && $0.issue.contains("形态错误")
        })
    }

    func testModuleValidatorNullCollectionsTreatedAsMissing() {
        // 海角爱诊断误报：合并声明无 globalActions/globalParams
        // 时落盘 null，旧版 dictList 把 NSNull 报形态错误。
        // null 视为缺失：三集合全 null 不报形态错误；完整校验
        // 下 modules null 只报入口缺失（缺失≠形态错误）。
        let metadata: [String: Any] = [
            "id": "haijiao", "title": "海角爱", "version": "1",
            "requiredVersion": "0.0.6", "modules": NSNull(),
            "globalActions": NSNull(), "globalParams": NSNull(),
        ]
        let issues = ModuleValidator.validate(metadata: metadata)
        XCTAssertFalse(issues.contains { $0.issue.contains("形态错误") })
        XCTAssertEqual(issues.map { $0.field }, ["modules"])
        XCTAssertTrue(ModuleValidator.validate(
            metadata: metadata, requireModules: false).isEmpty)
        // 落盘 JSON null 同口径：诊断台不报形态错误/入口缺失
        var module = JSModule(id: "haijiao", name: "海角爱",
                              version: "1", code: "")
        module.requiredVersion = "0.0.6"
        module.paramsJSON = #"{"globalParams":null,"modules":null}"#
        module.actionsJSON = #"{"globalActions":null}"#
        XCTAssertTrue(module.contractDiagnostics.isEmpty)
        // 真形态错误仍报（对象冒充数组不被 null 容忍吞掉）
        let bad = ModuleValidator.validate(metadata: [
            "id": "x", "title": "t", "version": "1",
            "requiredVersion": "0.0.6", "modules": NSNull(),
            "globalActions": ["id": "a"],
        ])
        XCTAssertTrue(bad.contains {
            $0.field == "globalActions" && $0.issue.contains("形态错误")
        })
    }

    func testAuditP1ResolveEmptyURLVariantsAudioAndPromotion() throws {
        // keyed 主 url 空、variants 有可播档：首档提升主 url
        let promoted = try decode(ResolveResult.self, """
        {"url":"","variants":[
          {"label":"空档","url":""},
          {"label":"1080P","url":"https://x/1080.m3u8","playerType":"app"}]}
        """)
        XCTAssertEqual(promoted.url, "https://x/1080.m3u8")
        XCTAssertEqual(promoted.variants?.count, 1)
        XCTAssertEqual(promoted.playerType, .app)
        XCTAssertTrue(promoted.droppedFields.contains("variants"))
        // 全空档蒙混不过守卫
        XCTAssertThrowsError(try decode(ResolveResult.self, """
        {"url":"","variants":[{"label":"空档","url":""}]}
        """))
        // 只剩 audio（无视频）蒙混不过
        XCTAssertThrowsError(try decode(ResolveResult.self, """
        {"url":"","audio":{"url":"https://x/a.m4a"}}
        """))
        // audio 空 url 假轨丢弃记诊断，主 url 正常放行
        let fakeAudio = try decode(ResolveResult.self, """
        {"url":"https://x/v.m3u8","audio":{"url":""}}
        """)
        XCTAssertNil(fakeAudio.audio)
        XCTAssertTrue(fakeAudio.droppedFields.contains("audio"))
    }

    func testAuditP2AliasEmptySetsSubtitleDedupeNegativeContext() throws {
        // 别名空集合不遮蔽真值
        let cat = try decode(Category.self, """
        {"id":"c1","name":"电影","filters":[],
         "filter":[{"key":"area","name":"地区",
                    "options":[],"value":[{"n":"大陆","v":"cn"}]}],
         "children":[],"subcategories":[{"id":"sub1","name":"国产剧"}]}
        """)
        XCTAssertEqual(cat.filters?.first?.options.first?.value, "cn")
        XCTAssertEqual(cat.children?.first?.id, "sub1")
        let r = try decode(ResolveResult.self, """
        {"url":"https://x/v.m3u8","customHeaders":{},
         "headers":{"Referer":"https://x"},
         "subtitles":[
           {"url":"","title":"空"},
           {"url":"https://x/s.vtt","title":"中文","lang":"zh"},
           {"url":"https://x/s.vtt","title":"中文","lang":"zh"},
           {"url":"https://x/s.vtt","title":"English","lang":"en"}]}
        """)
        XCTAssertEqual(r.headers?["Referer"], "https://x")
        // 空 url 丢、完全相同去重、同 url 不同语言保留且 id 不撞
        XCTAssertEqual(r.subtitles?.count, 2)
        XCTAssertEqual(Set(r.subtitles?.map { $0.id } ?? []).count, 2)
        // 负数上下文不进 params
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","season":-1,"episode":-2,
         "runtime":-5,"sources":[]}
        """)
        let params = detail.playbackContext().params(includeTitle: true)
        XCTAssertNil(params["season"])
        XCTAssertNil(params["episode"])
        XCTAssertNil(params["runtime"])
    }

    func testAuditEpisodeSourceDisambiguation() throws {
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","sources":[
          {"id":"line","name":"线路A","episodes":[
            {"id":"e1","name":"第1集"},{"id":"e1","name":"第1集备"}]},
          {"id":"line","name":"线路B","episodes":[
            {"id":"e1","name":"第1集"}]}]}
        """)
        XCTAssertEqual(detail.sources.map { $0.id }, ["line", "line#2"])
        XCTAssertEqual(detail.sources.first?.episodes.map { $0.id },
                       ["e1", "e1#2"])
    }

    // 1.2.2 Rex 四件纯判定：customHeaders 附图合并/指纹、
    // person 入口声明判定、人物条目/peoples 判定
    func testRexFourImageHeadersAndPersonJudgement() throws {
        let merged = ImageHeaderPolicy.merged(
            custom: ["Referer": "https://a/", "Cookie": "x=1",
                     "X-Empty": "  "],
            embedded: ["referer": "https://b/"])
        XCTAssertEqual(merged["referer"], "https://b/")
        XCTAssertNil(merged["Referer"])
        XCTAssertEqual(merged["Cookie"], "x=1")
        XCTAssertNil(merged["X-Empty"])
        XCTAssertEqual(ImageHeaderPolicy.fingerprint(merged),
                       "Cookie=x=1&referer=https://b/")
        XCTAssertTrue(JSModule.personEntryDeclared(
            paramsJSON: "{\"modules\":[{\"id\":\"p\",\"type\":\"person\"}]}",
            actionsJSON: nil))
        XCTAssertFalse(JSModule.personEntryDeclared(
            paramsJSON: "{\"modules\":[{\"id\":\"v\",\"type\":\"video\"}]}",
            actionsJSON: "{\"modules\":[{\"id\":\"e\"}]}"))
        XCTAssertFalse(JSModule.personEntryDeclared(
            paramsJSON: "坏JSON", actionsJSON: nil))
        let person = try decode(Item.self, """
        {"id":"p1","type":"url","mediaType":"person","title":"演员甲",
         "link":"person:1","customHeaders":{"Referer":"https://x/"}}
        """)
        XCTAssertTrue(person.isPersonItem)
        XCTAssertEqual(person.customHeaders?["Referer"], "https://x/")
        let detail = try decode(DetailResult.self, """
        {"id":"d1","type":"url","title":"剧","sources":[],
         "peoples":[{"id":"p2","title":"演员乙","mediaType":"person",
                      "link":"person:2",
                      "customHeaders":{"Referer":"https://y/"}}]}
        """)
        XCTAssertTrue(detail.cast?.first?.isPersonMember == true)
        XCTAssertEqual(detail.cast?.first?.link, "person:2")
        XCTAssertEqual(detail.cast?.first?.customHeaders?["Referer"],
                       "https://y/")
    }

    // MARK: RexEnumChild（溏心次元分类空：枚举越界回落+二级 chip 子 id）
    func testRexEnumChildSanitizeAndRoundTrip() {
        // 越界（入口 id 冒充枚举值/旧保存值）回落首选项
        XCTAssertEqual(RexEnumChild.sanitized(
            "loadCategory", options: ["all", "movie"]), "all")
        XCTAssertEqual(RexEnumChild.sanitized(
            nil, options: ["all", "movie"]), "all")
        // 值域内原样、空选项不造值
        XCTAssertEqual(RexEnumChild.sanitized(
            "movie", options: ["all", "movie"]), "movie")
        XCTAssertEqual(RexEnumChild.sanitized("x", options: []), "x")
        // 子 id 往返：值含分隔符尾巴不丢、普通 id 不误认
        let id = RexEnumChild.childId(
            entryId: "category", param: "cat", value: "a/b")
        let parsed = RexEnumChild.parse(id)
        XCTAssertEqual(parsed?.entryId, "category")
        XCTAssertEqual(parsed?.param, "cat")
        XCTAssertEqual(parsed?.value, "a/b")
        XCTAssertNil(RexEnumChild.parse("category"))
        XCTAssertNil(RexEnumChild.parse(""))
    }

    func testSubFilterCategoryDecode() throws {
        // entryCategories sub筛选行形态:children一级+filters子分类
        let json = """
        {"id":"hguo","name":"黄果短剧",
         "children":[{"id":"c1","name":"AI短剧"}],
         "filters":[{"key":"sub","name":"子分类","options":[
           {"value":"","name":"默认"},
           {"value":"latest","name":"最新更新"}]}]}
        """
        let cat = try JSONDecoder().decode(
            Category.self, from: Data(json.utf8))
        XCTAssertEqual(cat.children?.count, 1)
        XCTAssertEqual(cat.filters?.first?.key, "sub")
        XCTAssertEqual(cat.filters?.first?.options.count, 2)
        XCTAssertEqual(cat.filters?.first?.options.last?.value,
                       "latest")
        // sub越界回落首项空串(默认),不把入口id喂模块
        XCTAssertEqual(RexEnumChild.sanitized(
            "hguo", options: ["", "latest"]), "")
    }

    func testStripchatCoverChainLabelDedupeVariantHeight() throws {
        // 封面链：去空去重保序，详情过期图后有列表新图
        XCTAssertEqual(ResourceLabelPolicy.coverChain(
            ["https://a/snap.jpg", "", "https://a/snap.jpg",
             "https://b/list.jpg", nil]),
            ["https://a/snap.jpg", "https://b/list.jpg"])
        XCTAssertEqual(PeopleCleaner.cleanAvatarChain(
            ["https://a/1.jpg", "https://a/1.jpg", "https://a/2.jpg"]),
            ["https://a/1.jpg", "https://a/2.jpg"])
        // 标签去重：单组通用组头抑制，多组/真名保留
        XCTAssertFalse(ResourceLabelPolicy.showsGroupHeader(
            sectionTitle: "播放资源", major: "播放资源", groupCount: 1))
        XCTAssertTrue(ResourceLabelPolicy.showsGroupHeader(
            sectionTitle: "播放资源", major: "播放资源", groupCount: 2))
        XCTAssertTrue(ResourceLabelPolicy.showsGroupHeader(
            sectionTitle: "播放资源", major: "百度网盘", groupCount: 1))
        XCTAssertEqual(ResourceLabelPolicy.cardTitle(
            sourceName: "播放资源", episodeName: "正片", index: 0),
            "线路 1")
        XCTAssertEqual(ResourceLabelPolicy.cardTitle(
            sourceName: "百度 4K", episodeName: "正片", index: 0),
            "百度 4K")
        // 最高档数值字段保留：height/bandwidth/resolution 不丢
        let json = """
        [{"name":"原画","url":"https://x/top.m3u8","height":1440,
          "bandwidth":8000000},
         {"name":"480p","url":"https://x/480.m3u8",
          "resolution":"854x480"}]
        """
        let r = try JSONDecoder().decode(
            ResolveResult.self, from: Data(json.utf8))
        XCTAssertEqual(r.variants?.count, 2)
        XCTAssertEqual(r.variants?.first?.height, 1440)
        XCTAssertEqual(r.variants?.first?.bandwidth, 8000000)
        XCTAssertEqual(r.variants?.last?.height, 480)
    }

// 自动识别默认 AE/FS：卡顿坏账不得把起始顶成重封装/AV，
    // AE/FS 全坏回 nil 按 AE 起始，会话内降档才落重封装
    func testStallMemoryNeverStartsRemuxOrAV() {
        let line = "gate-g103|stall"
        StallMemory.clear(line: line)
        defer { StallMemory.clear(line: line) }
        StallMemory.record(line: line, badKernel: "aether")
        XCTAssertEqual(StallMemory.preferredKernel(line: line, selected: "auto"),
                       "fsplayer")
        StallMemory.record(line: line, badKernel: "fsplayer")
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "auto"))
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "fsplayer"))
    }

    // Da小影详情暂无播放源（2026-12-22）：detail 回包数组/异名键/
    // 业务错误/数字 id 四形态 + 诊断脱敏，纯解析单源 CatDetailPlay
    func testCatDetailPlayArrayAliasBusinessErrorNumericId() {
        // 数组形态：逐项一线路 join $$$
        let arr: [String: Any] = ["list": [[
            "vod_name": "古乐风华录",
            "vod_play_from": ["线路一", "线路二"],
            "vod_play_url": ["第1集$https://a/1.m3u8", "第1集$https://b/1.m3u8"],
        ]]]
        let hit1 = CatDetailPlay.findPlay(in: arr)
        XCTAssertEqual(hit1?.1,
                       "第1集$https://a/1.m3u8$$$第1集$https://b/1.m3u8")
        XCTAssertEqual(hit1.flatMap { CatDetailPlay.playFrom(in: $0.0) },
                       "线路一$$$线路二")
        // 异名键：play_url 字符串 / episodes 集对象数组
        XCTAssertEqual(
            CatDetailPlay.findPlay(in: ["data": ["play_url": "正片$https://a/x.m3u8"]])?.1,
            "正片$https://a/x.m3u8")
        XCTAssertEqual(
            CatDetailPlay.findPlay(in: ["episodes": [
                ["name": "第1集", "url": "https://a/1.m3u8"],
                ["title": "第2集", "link": "https://a/2.m3u8"],
            ]])?.1,
            "第1集$https://a/1.m3u8#第2集$https://a/2.m3u8")
        XCTAssertEqual(
            CatDetailPlay.findPlay(in: ["episodes": ["第1集$u1", "第2集$u2"]])?.1,
            "第1集$u1#第2集$u2")
        // 空 list + 业务错误原样；成功词不误报；有播放串不报错误
        XCTAssertNil(CatDetailPlay.findPlay(in: ["list": [Any]()]))
        XCTAssertEqual(
            CatDetailPlay.businessError(in: ["list": [Any](),
                                             "message": "需要登录后观看"]),
            "需要登录后观看")
        XCTAssertNil(CatDetailPlay.businessError(
            in: ["message": "ok", "list": [Any]()]))
        XCTAssertNil(CatDetailPlay.businessError(
            in: ["message": "需要登录",
                 "vod_play_url": "正片$https://a/x.m3u8"]))
        // 数字 id 变体：纯数字才有、去重
        XCTAssertEqual(CatDetailPlay.numericIds(from: ["123", "abc", "123", ""]),
                       [123])
        XCTAssertEqual(CatDetailPlay.numericIds(from: ["a:b"]), [])
        // 诊断脱敏：token 键值与 URL 查询串抹掉，截 400
        let diag = CatDetailPlay.diagnostic(
            raw: "{\"token\":\"secret123\",\"u\":\"https://a/x.m3u8?sign=abc\"}")
        XCTAssertFalse(diag.contains("secret123"))
        XCTAssertFalse(diag.contains("sign=abc"))
        XCTAssertTrue(diag.contains("https://a/x.m3u8?***"))
    }

    // G116 演员 TMDB 错配:唯一精确直达/单条模糊不冒充/
    // 多位精确作品消歧/别名精确
    func testPersonNameMatchExactFuzzyAndWorkDisambiguation() {
        typealias C = PersonNameMatch.Candidate
        XCTAssertEqual(PersonNameMatch.decide(
            query: "张 三", workTitle: nil,
            candidates: [C(id: 1, names: ["张三"], knownForTitles: []),
                         C(id: 2, names: ["张三丰"], knownForTitles: [])]),
            .direct(1))
        XCTAssertEqual(PersonNameMatch.decide(
            query: "张三", workTitle: nil,
            candidates: [C(id: 2, names: ["张三丰"], knownForTitles: [])]),
            .choose([2]))
        XCTAssertEqual(PersonNameMatch.decide(
            query: "李四", workTitle: "某剧",
            candidates: [C(id: 3, names: ["李四"], knownForTitles: ["别剧"]),
                         C(id: 4, names: ["李四"], knownForTitles: ["某剧"])]),
            .direct(4))
        XCTAssertEqual(PersonNameMatch.decide(
            query: "San Zhang", workTitle: nil,
            candidates: [C(id: 5, names: ["张三", "San Zhang"],
                           knownForTitles: [])]),
            .direct(5))
        XCTAssertEqual(PersonNameMatch.decide(
            query: "王五", workTitle: nil, candidates: []), .none)
    }

    func testMouflonLocalDecryptShapeAndRewritePredicate() {
        // 合成 Mouflon 清单：enc = reverse(base64(真token xor SHA256(pdkey)))
        let pdkey = "testpdkey1234567"
        let hash = MouflonLocal.sha256Bytes(pdkey)
        func enc(_ plain: String) -> String {
            let x = Array(plain.utf8).enumerated().map { $0.element ^ hash[$0.offset % 32] }
            return String(Data(x).base64EncodedString().reversed())
        }
        let text = """
        #EXTM3U
        #EXT-X-MOUFLON:PSCH:v2:TestPkey12345678
        #EXT-X-MEDIA-SEQUENCE:42
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-MOUFLON:URI:https://media-hls.doppiocdn.com/b-hls-1/9/9_100_\(enc("tokA"))_200.mp4
        #EXTINF:2.0,
        media.mp4
        #EXT-X-MOUFLON:URI:https://media-hls.doppiocdn.com/b-hls-1/9/9_101_\(enc("tokB"))_201.mp4
        #EXTINF:2.0,
        media.mp4
        """
        XCTAssertEqual(MouflonLocal.extractPsch(text), ["TestPkey12345678"])
        let decoded = MouflonLocal.decode(text, pdkey: pdkey)
        XCTAssertNotNil(decoded)
        XCTAssertFalse(decoded?.contains("MOUFLON") ?? true)
        XCTAssertFalse(decoded?.contains("media.mp4\n") ?? true)
        let shaped = MouflonLocal.shape(
            decoded ?? "",
            base: URL(string: "https://media-hls.doppiocdn.com/b-hls-1/9/9_1080p.m3u8")!)
        XCTAssertTrue(shaped?.contains("#EXT-X-MEDIA-SEQUENCE:42") ?? false)
        XCTAssertTrue(shaped?.contains("_tokA_") ?? false)
        XCTAssertTrue(shaped?.contains("_tokB_") ?? false)
        // MAP 相对址绝对化，不解析到 127.0.0.1
        XCTAssertTrue(shaped?.contains(
            "URI=\"https://media-hls.doppiocdn.com/b-hls-1/9/init.mp4\"") ?? false)
        // 错钥匙全有全无回 nil，不出半截清单
        XCTAssertNil(MouflonLocal.decode(text, pdkey: "wrongkey00000000"))
        // 改写判定：只劫 doppiocdn 清单，worker/grow 不动
        XCTAssertTrue(MouflonLocal.isMouflonURL(
            "https://media-hls.doppiocdn.com/b-hls-1/9/9_1080p.m3u8?playlistType=standard&psch=v2&pkey=x"))
        XCTAssertFalse(MouflonLocal.isMouflonURL(
            "https://media-hls.growcdnssedge.com/b-hls-1/9/9_480p.m3u8"))
        XCTAssertFalse(MouflonLocal.isMouflonURL(
            "https://sc-proxy.example/dproxy/media-hls.doppiocdn.com/b-hls-1/9/9_1080p.m3u8"))
        XCTAssertTrue(MouflonLocal.withPsch(
            "https://media-hls.doppiocdn.com/b-hls-1/9/9_1080p.m3u8?playlistType=lowLatency",
            pkey: "pk").contains("playlistType=standard&psch=v2&pkey=pk"))
        XCTAssertTrue(MouflonLocal.isSnapshotOrAdvert(
            "#EXTM3U\n#EXT-X-MOUFLON-ADVERT\n#EXTINF:2,\nx.mp4"))
    }
}
