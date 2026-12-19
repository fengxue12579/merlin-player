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
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "S01E05"), 5)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "EP 7"), 7)
        XCTAssertEqual(DanmakuTitle.episodeNumber(in: "12"), 12)
        XCTAssertNil(DanmakuTitle.episodeNumber(in: "正片"))
    }

    func testNormalizedSeasonEquivalence() {
        // 第二季 / S02 / Season 2 必须同形，否则同番不同写法匹配不上
        let a = DanmakuTitle.normalized("斗破苍穹 第二季")
        XCTAssertNotEqual(a, DanmakuTitle.normalized("斗破苍穹 第三季"))
        // 已知 bug（P0-8 写用例时发现，2026-12-19）：searchKeyword 的集尾正则
        // 中 E/P 均可选，会把 "S02"/"Season 2" 的尾数字当集号吃掉，
        // normalized 随后取不到季号，三种写法不同形。
        // 修法见 P0-8 报告（集尾正则要求 E/EP 前缀）；修好后此 expectFailure
        // 会变红，届时删掉包装即可。
        XCTExpectFailure("S02/Season 2 季标记被 searchKeyword 集尾正则吃掉") {
            XCTAssertEqual(a, DanmakuTitle.normalized("斗破苍穹 S02"))
            XCTAssertEqual(a, DanmakuTitle.normalized("斗破苍穹 Season 2"))
        }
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

    func testParseGarbageReturnsEmpty() {
        XCTAssertTrue(DanmakuLoader.parse(Data("not danmaku".utf8)).isEmpty)
        XCTAssertTrue(DanmakuLoader.parse(Data()).isEmpty)
    }
}
