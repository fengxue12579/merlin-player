import XCTest

// ModuleStore.compareVersions：订阅/导入版本择优的地基（旧不盖新）。
// 比较错一格的表现是「更新订阅后模块被降版/同版刷掉代码」，故进门禁。
// ModuleStore 是 @MainActor 类，静态方法随之隔离，用例类标 @MainActor。
@MainActor
final class ModuleVersionTests: XCTestCase {

    private func cmp(_ a: String, _ b: String) -> Int {
        ModuleStore.compareVersions(a, b)
    }

    func testNumericSegmentsNotLexicographic() {
        XCTAssertEqual(cmp("1.10.0", "1.9.9"), 1) // 不能按字符串比
        XCTAssertEqual(cmp("1.9.9", "1.10.0"), -1)
        XCTAssertEqual(cmp("2.0", "1.999"), 1)
    }

    func testVPrefixAndMissingSegments() {
        XCTAssertEqual(cmp("v1.2.3", "1.2.3"), 0)
        XCTAssertEqual(cmp("1.2", "1.2.0"), 0) // 缺段补 0
        XCTAssertEqual(cmp("1.2.1", "1.2"), 1)
        XCTAssertEqual(cmp("", "0.0.0"), 0)
    }

    func testPrereleaseOrdering() {
        XCTAssertEqual(cmp("1.0.0", "1.0.0-beta"), 1) // 正式版 > 预发布
        XCTAssertEqual(cmp("1.0.0-beta", "1.0.0"), -1)
        XCTAssertEqual(cmp("1.0.0-beta", "1.0.0-rc"), -1)
        XCTAssertEqual(cmp("1.0.1-beta", "1.0.0"), 1) // 主版本先比
    }

    func testImportResultSummaryCounts() {
        var result = ModuleImportResult(title: "订阅X")
        result.installed = 2
        result.updated = 1
        result.skipped = ["旧模块"]
        result.failures = ["坏模块"]
        XCTAssertTrue(result.summary.contains("新增 2 个"))
        XCTAssertTrue(result.summary.contains("更新 1 个"))
        XCTAssertTrue(result.summary.contains("跳过旧版/同版 1 个"))
        XCTAssertTrue(result.summary.contains("失败 1 个"))
    }
}
