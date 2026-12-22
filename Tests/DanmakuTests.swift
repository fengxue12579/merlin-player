import XCTest

// DanmakuTitle / DanmakuLoader.parse：弹幕自动匹配的标题清洗与双格式解析。
// 这两处改坏的表现是「弹幕恒 0 条 / 匹配到错番」，真机才看得见，故进门禁。
final class DanmakuTitleTests: XCTestCase {

    func testSearchKeywordStripsNoise() {
        // \u{3010} \u{3011} 为全角方括号注
        XCTAssertEqual(DanmakuTitle.searchKeyword("斗破苍穹\u{3010}4K蓝光\u{3011}第12集"),
                       "斗破苍穹")
        XCTAssertEqual(DanmakuTitle.searchKeyword("某剧 · 第3集"), "某剧")
        XCTAssertEqual(DanmakuTitle.searchKeyword("某剧 2024"), "某剧") // 尾随年份
        // run332 报告的失败形态：无分隔符的集数尾巴也必须剥（空格/贴字两形）
        XCTAssertEqual(DanmakuTitle.searchKeyword("某剧 第11集"), "某剧")
        XCTAssertEqual(DanmakuTitle.searchKeyword("某剧第11集"), "某剧")
    }

    // 翻拍同名剧年份消歧：悠长假期2026（港版）vs 1996 日版，
    // clean 剥年份保搜索，年份提示另留作选定/记忆消歧
    func testYearHintRemakeDisambiguation() {
        XCTAssertEqual(DanmakuTitle.searchKeyword("悠长假期2026"),
                       "悠长假期")
        XCTAssertEqual(DanmakuTitle.yearHint(in: "悠长假期2026"), 2026)
        XCTAssertEqual(DanmakuTitle.yearHint(in: "悠长假期 (1996)"), 1996)
        XCTAssertNil(DanmakuTitle.yearHint(in: "悠长假期"))
        let variants = DanmakuTitle.searchKeywords("悠长假期2026")
        XCTAssertEqual(variants.first, "悠长假期")
        XCTAssertTrue(variants.contains("悠长假期 2026"))
        XCTAssertTrue(variants.contains("悠长假期2026"))
        XCTAssertTrue(DanmakuTitle.yearCompatible(
            candidateTitle: "悠長假期 (2026)", hint: 2026))
        XCTAssertFalse(DanmakuTitle.yearCompatible(
            candidateTitle: "悠长假期 (1996)", hint: 2026))
        // 候选无年份不否决、目标无年份不否决
        XCTAssertTrue(DanmakuTitle.yearCompatible(
            candidateTitle: "悠长假期", hint: 2026))
        XCTAssertTrue(DanmakuTitle.yearCompatible(
            candidateTitle: "悠长假期 (1996)", hint: nil))
    }

    func testSearchKeywordKeepsSeasonMark() {
        XCTAssertEqual(DanmakuTitle.searchKeyword("斗破苍穹 第二季 第5集"),
                       "斗破苍穹 第二季")
    }

    func testSeasonNumberForms() {
        XCTAssertEqual(DanmakuTitle.seasonNumber(in: "斗破苍穹 第二季"), 2)
        XCTAssertEqual(DanmakuTitle.seasonNumber(in: "斗破苍穹 第十二季"), 12)
        XCTAssertEqual(DanmakuTitle.seasonNumber(in: "Show Season 3"), 3)
        XCTAssertEqual(DanmakuTitle.seasonNumber(in: "Show S02"), 2)
        XCTAssertNil(DanmakuTitle.seasonNumber(in: "斗破苍穹"))
    }

    func testEpisodeNumberForms() {
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第十二集"), 12)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第一百零五话"), 105)
        // run335：集号正则字符类曾漏「零」，含零形态恒 nil；同类形态锁死
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第105集"), 105)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第十一集"), 11)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第二十一话"), 21)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第一百一十集"), 110)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "第一百零一集"), 101)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "S01E05"), 5)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "EP 7"), 7)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "12"), 12)
        XCTAssertNil(DanmakuTitle.episodeNumber(in: "正片"))
    }

    func testNormalizedSeasonEquivalence() {
        // 第二季 / S02 / Season 2 必须同形，否则同番不同写法匹配不上
        let a = DanmakuTitle.normalized("斗破苍穹 第二季")
        XCTAssertNotEqual(a, DanmakuTitle.normalized("斗破苍穹 第三季"))
        // 集尾正则 bug 已修（run330 实锤：原 XCTExpectFailure 无失败变红），
        // S02/Season 2 季标记不再被吃掉，三种写法同形，直接断言防回归。
        XCTAssertEqual(a, DanmakuTitle.normalized("斗破苍穹 S02"))
        XCTAssertEqual(a, DanmakuTitle.normalized("斗破苍穹 Season 2"))
    }
}

final class DanmakuLoaderParseTests: XCTestCase {

    func testParseXMLSortedAndEntities() {
        let xml = """
        <i><d p="12.5,1,25,16777215,0,0,0,0">后 &amp; 实体</d>\
        <d p="1.0,5,25,16711680,0,0,0,0">先</d>\
        <d p="3.0,1,25,16777215,0,0,0,0"></d></i>
        """
        let items = DanmakuLoader.parse(Data(xml.utf8))
        XCTAssertEqual(items.count, 2) // 空文本条目丢弃
        XCTAssertEqual(items.first?.text, "先") // 按 time 升序
        XCTAssertEqual(items.first?.mode, 5)
        XCTAssertEqual(items.last?.text, "后 & 实体")
        XCTAssertEqual(items.last?.time, 12.5)
    }

    func testParseJSONDanmukuTuples() {
        let json = ##"{"danmuku":[[2.0,1,16777215,"uid","乙"],[1.0,1,"#FF0000","uid","甲"]]}"##
        let items = DanmakuLoader.parse(Data(json.utf8))
        XCTAssertEqual(items.map(\.text), ["甲", "乙"])
    }

    func testParseJSONObjectRows() {
        let json = #"{"comments":[{"time":1.5,"text":"对象形态","mode":4}]}"#
        let items = DanmakuLoader.parse(Data(json.utf8))
        XCTAssertEqual(items.first?.text, "对象形态")
        XCTAssertEqual(items.first?.mode, 4)
    }

    func testParseRexStandardCommentsPM() {
        // Rex 三段标准形态 {comments:[{p:"time,mode,size,color",m:"文本"}]}
        let json = #"{"comments":[{"p":"2.5,5,25,16711680","m":"顶部"},{"p":"1.0,1,25,16777215","m":"滚动"}]}"#
        let items = DanmakuLoader.parse(Data(json.utf8))
        XCTAssertEqual(items.map(\.text), ["滚动", "顶部"])
        XCTAssertEqual(items.last?.mode, 5)
        XCTAssertEqual(items.last?.time, 2.5)
    }

    func testParseGarbageReturnsEmpty() {
        XCTAssertTrue(DanmakuLoader.parse(Data("not danmaku".utf8)).isEmpty)
        XCTAssertTrue(DanmakuLoader.parse(Data()).isEmpty)
    }
    // 监工 F7 崩溃钳制边界：1e30/NaN/负数不 trap、钳到合法域
    func testParseCrashClampBoundaries() {
        let json = ##"{"danmuku":[[1e30,1e30,1e30,"uid","甲"],[-5,-3,-1,"uid","乙"],["nan","inf","nan","uid","丙"]]}"##
        let items = DanmakuLoader.parse(Data(json.utf8))
        XCTAssertEqual(items.count, 2) // nan time 条目丢弃不崩
        XCTAssertEqual(items.first?.time, 0) // 负数钳 0 且排序靠前
        XCTAssertEqual(items.first?.mode, 1)
        XCTAssertEqual(items.last?.time, 604_800)
        XCTAssertEqual(items.last?.mode, 6)
        XCTAssertEqual(items.last?.colorValue, 0xFF_FFFF)
        let obj = #"{"comments":[{"p":"1e30,99,1e30,99999999999","m":"丁","mode":1e30}]}"#
        let objItems = DanmakuLoader.parse(Data(obj.utf8))
        XCTAssertEqual(objItems.first?.time, 604_800)
        XCTAssertEqual(objItems.first?.mode, 6)
        XCTAssertEqual(objItems.first?.size, 200)
        XCTAssertEqual(objItems.first?.colorValue, 0xFF_FFFF)
        XCTAssertEqual(DanmakuLoader.clampedMode(.nan), 1)
        XCTAssertEqual(DanmakuLoader.clampedColor(nil), 16777215)
        XCTAssertNil(DanmakuSearch.safeInt(NSNumber(value: 1e30)))
        XCTAssertEqual(DanmakuSearch.safeInt(NSNumber(value: 42)), 42)
    }

    // 监工 F2：bangumiId 另存不顶替 animeId
    func testDanmakuAnimeBangumiIdSeparate() {
        let anime = DanmakuAnime(animeId: 11, title: "番", base: "https://x",
                                 bangumiId: 99)
        XCTAssertEqual(anime.animeId, 11) // 取集恒用 animeId
        XCTAssertEqual(anime.bangumiId, 99)
        // 复合 identity：跨源同 animeId 不撞
        let other = DanmakuAnime(animeId: 11, title: "番", base: "https://y")
        XCTAssertNotEqual(anime.id, other.id)
        XCTAssertEqual(anime.id, "https://x|11")
    }

    // 审计退修：空 danmuku 不遮蔽 comments、explicit 字段、十进制颜色
    func testParseEmptyDanmukuExplicitFieldsDecimalColor() {
        let json = ##"{"danmuku":[],"comments":[{"time":1.0,"text":"甲","mode":5,"color":"16711680","size":30},{"time":2.0,"text":"","m":"乙","color":"#00FF00"}]}"##
        let items = DanmakuLoader.parse(Data(json.utf8))
        XCTAssertEqual(items.map(\.text), ["甲", "乙"])
        XCTAssertEqual(items.first?.mode, 5)
        XCTAssertEqual(items.first?.size, 30)
        XCTAssertEqual(items.first?.colorValue, 16711680) // 十进制红
        XCTAssertEqual(items.last?.colorValue, 0x00FF00) // #hex 绿
        XCTAssertEqual(DanmakuLoader.colorValue("16711680"), 16711680)
        XCTAssertEqual(DanmakuLoader.colorValue("#123456"), 0x123456)
        XCTAssertEqual(DanmakuLoader.colorValue("FF0000"), 0xFF0000)
    }

    // 审计退修：模糊匹配长度门槛 + 双轨
    func testFuzzyMatchLengthGateAndDualTrack() {
        let targets = DanmakuTitle.normalizedTargets("斗破苍穹")
        XCTAssertTrue(DanmakuTitle.isExactMatch(
            candidateTitle: "斗破苍穹", targets: targets))
        // 1~2 字短名包含不自动选
        XCTAssertFalse(DanmakuTitle.isContainsMatch(
            candidateTitle: "斗", targets: targets))
        XCTAssertFalse(DanmakuTitle.isContainsMatch(
            candidateTitle: "斗破", targets: targets))
        XCTAssertEqual(DanmakuTitle.fuzzyScore(
            candidateTitle: "斗破", targets: targets), 0)
        // 双轨：候选全名轨（冒号副标题）与目标全名轨对上
        let fullTargets = DanmakuTitle.normalizedTargets("某剧：最终章")
        XCTAssertTrue(DanmakuTitle.isExactMatch(
            candidateTitle: "某剧：最终章", targets: fullTargets))
    }

    // 审计退修：标题清洗首段空/括号内整名不丢
    func testTitleCleanEmptyFirstSegmentAndBracketTitle() {
        XCTAssertEqual(DanmakuTitle.searchKeyword("·斗破苍穹"), "斗破苍穹")
        XCTAssertEqual(DanmakuTitle.searchKeyword("【斗破苍穹】"), "斗破苍穹")
        XCTAssertEqual(DanmakuTitle.searchKeyword("：斗破苍穹"), "斗破苍穹")
    }

    // 审计退修：bases 缓存有效期 + init 钳制
    func testBasesCacheAndSettingClamp() {
        let cache = DanmakuSearch.BasesCache(
            bases: ["https://x"], expiresAt: Date().addingTimeInterval(60))
        XCTAssertTrue(cache.valid(now: Date()))
        XCTAssertFalse(cache.valid(now: Date().addingTimeInterval(120)))
        XCTAssertFalse(DanmakuSearch.BasesCache().valid(now: Date()))
        XCTAssertEqual(DanmakuController.clampedSetting(
            Double.infinity, range: 10...24, fallback: 15.5), 15.5)
        XCTAssertEqual(DanmakuController.clampedSetting(
            1e30, range: 10...24, fallback: 15.5), 24)
        XCTAssertEqual(DanmakuController.clampedSetting(
            -5 as Int, range: 0...3, fallback: 1), 0)
        XCTAssertEqual(DanmakuController.clampedSetting(
            nil as Int?, range: 0...3, fallback: 1), 1)
    }

    // 集数映射：特别篇不占正片序位、多季同集号按季消歧、EP0不钳第1集
    func testEpisodeMappingSpecialSeasonAndZero() {
        let titles = ["特别篇", "第1集", "第2集"]
        XCTAssertEqual(DanmakuEpisodeMapping.pickIndex(
            titles: titles, declared: [0, 1, 2],
            episode: 1, season: nil), 1)
        XCTAssertEqual(DanmakuEpisodeMapping.pickIndex(
            titles: titles, declared: [0, 1, 2],
            episode: 0, season: nil), 0)
        XCTAssertNil(DanmakuEpisodeMapping.pickIndex(
            titles: ["第1集"], declared: [1],
            episode: 0, season: nil))
        let merged = ["S01E01", "S01E02", "S02E01", "S02E02"]
        XCTAssertEqual(DanmakuEpisodeMapping.pickIndex(
            titles: merged, declared: [1, 2, 1, 2],
            episode: 1, season: 2), 2)
        // 无集号纯集名：剔总集篇后按正片序位
        XCTAssertEqual(DanmakuEpisodeMapping.pickIndex(
            titles: ["总集篇", "序章", "决战"],
            declared: [nil, nil, nil], episode: 2, season: nil), 2)
    }

    // 局域网弹幕基址回环兜底:私网IP改127.0.0.1同端口,公网不改
    func testLoopbackVariantPrivateOnly() {
        XCTAssertEqual(DanmakuSearch.loopbackVariant(
            "http://192.168.31.77:9999"), "http://127.0.0.1:9999")
        XCTAssertEqual(DanmakuSearch.loopbackVariant(
            "http://10.0.0.5:9999"), "http://127.0.0.1:9999")
        XCTAssertNil(DanmakuSearch.loopbackVariant(
            "https://danmu.example.com"))
        XCTAssertNil(DanmakuSearch.loopbackVariant(
            "http://8.8.8.8:9999"))
        // 回环优先于局域网原址：原址发夹连不上不再先等
        // 8 秒超时才轮到回环（旧序原址在前）
        XCTAssertEqual(DanmakuSearch.withLoopbackFallbacks(
            ["http://192.168.31.77:9999"]),
            ["http://127.0.0.1:9999", "http://192.168.31.77:9999"])
    }

    // 回环全链：多基址成对展开保面板序、公网不改写、
    // 取集/正文/分段端点同口径、基址全空直试内置回环
    func testLoopbackPriorityAndEndpointCoverage() {
        XCTAssertEqual(DanmakuSearch.withLoopbackFallbacks(
            ["https://danmu.example.com",
             "http://192.168.31.77:9999",
             "http://10.0.0.5:9999"]),
            ["https://danmu.example.com",
             "http://127.0.0.1:9999", "http://192.168.31.77:9999",
             "http://10.0.0.5:9999"])
        // 已有回环址不重复展开
        XCTAssertEqual(DanmakuSearch.withLoopbackFallbacks(
            ["http://127.0.0.1:9999", "http://192.168.31.77:9999"]),
            ["http://127.0.0.1:9999", "http://192.168.31.77:9999"])
        // 取集：带命中源只查该源回环/原址对，不跨源
        XCTAssertEqual(DanmakuSearch.episodeTargets(
            base: "http://192.168.31.77:9999", bases: [],
            userConfigured: true),
            ["http://127.0.0.1:9999", "http://192.168.31.77:9999"])
        XCTAssertEqual(DanmakuSearch.episodeTargets(
            base: "https://danmu.example.com", bases: [],
            userConfigured: true),
            ["https://danmu.example.com"])
        // 基址探测全空且非手填：直试内置回环不被负缓存堵死；
        // 手填口径不擅自加源
        XCTAssertEqual(DanmakuSearch.searchTargets(
            bases: [], userConfigured: false),
            ["http://127.0.0.1:9999"])
        XCTAssertEqual(DanmakuSearch.searchTargets(
            bases: [], userConfigured: true), [])
        // 正文 URL：私网回环优先同路径，公网原样
        XCTAssertEqual(DanmakuSearch.commentURLVariants(
            "http://192.168.31.77:9999/api/v2/comment/1?format=xml"),
            ["http://127.0.0.1:9999/api/v2/comment/1?format=xml",
             "http://192.168.31.77:9999/api/v2/comment/1?format=xml"])
        XCTAssertEqual(DanmakuSearch.commentURLVariants(
            "https://danmu.example.com/x.xml"),
            ["https://danmu.example.com/x.xml"])
        // 分段正文拼址同回环口径，公网不改写
        XCTAssertEqual(DanmakuSearch.segmentCommentURL(
            base: "http://192.168.31.77:9999", episodeId: 7,
            segmentTime: 60),
            "http://127.0.0.1:9999/api/v2/comment/7?format=xml&segmentTime=60")
        XCTAssertEqual(DanmakuSearch.segmentCommentURL(
            base: "https://danmu.example.com", episodeId: 7,
            segmentTime: 60),
            "https://danmu.example.com/api/v2/comment/7?format=xml&segmentTime=60")
    }
}
