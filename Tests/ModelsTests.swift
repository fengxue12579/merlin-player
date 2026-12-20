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

    func testItemLiveFlagNormalizesStatus() throws {
        let item = try decode(Item.self,
                              #"{"id":"i1","title":"主播名","type":"live"}"#)
        XCTAssertTrue(item.isLiveContent)
        XCTAssertEqual(item.status, "直播")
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
}
