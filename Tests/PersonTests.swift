import XCTest

// 演员相关作品来源判定纯逻辑（PersonRelatedWorks，暂置
// Danmaku.swift 进单测闭包，见该段放置说明）：person 入口
// 本源优先、站内搜索本源次之、TMDB 只作资料补充不冒充。
final class PersonRelatedWorksTests: XCTestCase {

    func testSourcePriorityModuleOverTMDB() {
        XCTAssertEqual(PersonRelatedWorks.source(
            personCreditsCount: 3, searchCount: 5, tmdbCount: 9),
            .modulePerson)
        XCTAssertEqual(PersonRelatedWorks.source(
            personCreditsCount: 0, searchCount: 5, tmdbCount: 9),
            .moduleSearch)
        XCTAssertEqual(PersonRelatedWorks.source(
            personCreditsCount: 0, searchCount: 0, tmdbCount: 9),
            .tmdbSupplement)
        XCTAssertEqual(PersonRelatedWorks.source(
            personCreditsCount: 0, searchCount: 0, tmdbCount: 0),
            .none)
    }

    // 名字变体可解释：桃木乃香奈→桃乃木香奈（第2/3字互换），
    // 2 字名不互换，变体说明只在真换名时给
    func testNameVariantsExplainable() {
        let variants = PersonRelatedWorks.nameVariants("桃木乃香奈")
        XCTAssertEqual(variants.first, "桃木乃香奈")
        XCTAssertTrue(variants.contains("桃乃木香奈"))
        XCTAssertEqual(PersonRelatedWorks.nameVariants("玫瑰"),
                       ["玫瑰"])
        XCTAssertEqual(PersonRelatedWorks.nameVariants("  "), [])
        XCTAssertNil(PersonRelatedWorks.variantNote(
            original: "深田咏美", used: "深田咏美"))
        XCTAssertTrue(PersonRelatedWorks.variantNote(
            original: "桃木乃香奈", used: "桃乃木香奈")?
            .contains("桃乃木香奈") == true)
        XCTAssertTrue(PersonRelatedWorks.isExactName(
            "三上 悠亚", "三上悠亚"))
        XCTAssertFalse(PersonRelatedWorks.isExactName(
            "桃木乃香奈", "桃乃木香奈"))
    }

    // 站内搜索结果归一：剔人物条目防死循环、去重；
    // 带演职精确命中时只留命中集，无演职信搜索相关性
    func testWorksFilterPersonDedupAndCastMatch() {
        var person = Item(id: "p1", title: "深田咏美")
        person.mediaType = "person"
        var hit = Item(id: "w1", title: "MIDV-113")
        hit.peoples = [DetailResult.CastMember(name: "深田咏美")]
        var miss = Item(id: "w2", title: "无关作品")
        miss.peoples = [DetailResult.CastMember(name: "三上悠亚")]
        let dup = Item(id: "w1", title: "MIDV-113")
        XCTAssertEqual(PersonRelatedWorks.works(
            from: [person, hit, miss, dup],
            actorName: "深田咏美").map { $0.id }, ["w1"])
        // 无演职信息整表保留（作品名不含演员名不误滤）
        let plain = [Item(id: "a", title: "作品甲"),
                     Item(id: "b", title: "作品乙")]
        XCTAssertEqual(PersonRelatedWorks.works(
            from: plain, actorName: "深田咏美").count, 2)
        // personCredits 权威表不按演职子集裁剪
        XCTAssertEqual(PersonRelatedWorks.works(
            from: [hit, miss], actorName: "深田咏美",
            preferCastMatched: false).count, 2)
    }
}
