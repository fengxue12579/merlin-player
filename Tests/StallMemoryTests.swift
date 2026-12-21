import XCTest

// StallMemory：坏内核记忆与下次起始内核映射（1.1.20 卡顿档位记忆）。
// 注：实现直写 UserDefaults.standard 且过期时间/cap 无注入点，
// 30 天过期与 200 条淘汰暂不可测（见 P0-8 报告边界），此处只测映射与清除口径，
// 用例用唯一 line key 并在 tearDown 清理，不污染模拟器里其它数据。
final class StallMemoryTests: XCTestCase {

    private var lines: [String] = []

    private func uniqueLine(_ tag: String) -> String {
        let line = StallMemory.lineKey("test", tag, UUID().uuidString)
        lines.append(line)
        return line
    }

    override func tearDown() {
        lines.forEach { StallMemory.clear(line: $0) }
        lines = []
        super.tearDown()
    }

    func testLineKeyJoinsWithPipe() {
        XCTAssertEqual(StallMemory.lineKey("mod", "site", "line", "1080"),
                       "mod|site|line|1080")
    }

    func testPreferredKernelOnlyWhenSelectedIsBad() {
        // 只跳坏内核、不改选定：原本选定（默认 Aether）没坏过时，
        // 只坏 remux/avplayer/fsplayer 都不换（回 nil 走原选定），
        // 不得把默认顶成 FS（run330 监工 FAIL 纠正口径）。
        for bad in ["remux", "avplayer", "fsplayer"] {
            let line = uniqueLine("only-\(bad)")
            StallMemory.record(line: line, badKernel: bad)
            XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "aether"),
                         "only \(bad) bad, selected aether must stay")
            XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "auto"))
        }
        // 选定本身坏过才换，成对回退：Aether/重封装->FS、FS/AV->Aether
        let cases: [(bad: String, preferred: String)] = [
            ("aether", "fsplayer"),
            ("remux", "fsplayer"),
            ("fsplayer", "aether"),
            ("avplayer", "aether"),
        ]
        for (bad, preferred) in cases {
            let line = uniqueLine(bad)
            StallMemory.record(line: line, badKernel: bad)
            XCTAssertEqual(StallMemory.badKernel(line: line), bad)
            XCTAssertEqual(StallMemory.preferredKernel(line: line, selected: bad), preferred)
        }
        // auto 实际起始 Aether：Aether 坏过时 auto 同样跳 FS
        let autoLine = uniqueLine("auto")
        StallMemory.record(line: autoLine, badKernel: "aether")
        XCTAssertEqual(StallMemory.preferredKernel(line: autoLine, selected: "auto"),
                       "fsplayer")
    }

    func testPreferredKernelMultiBad() {
        // 多槽并存不乒乓：选定 FS 坏、Aether 也坏回 nil
        // （AV/重封装只作会话降档/手动，不作起始替代，
        // 2026-12-22 自动识别被绕过实锤），再记坏仍 nil
        let line = uniqueLine("multi")
        StallMemory.record(line: line, badKernel: "fsplayer")
        StallMemory.record(line: line, badKernel: "aether")
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "fsplayer"))
        StallMemory.record(line: line, badKernel: "remux")
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "fsplayer"))
        StallMemory.record(line: line, badKernel: "avplayer")
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "fsplayer"))
        // 选定不在坏集合时多槽也不换：只坏 FS+Aether、选定 AV 不动
        let line2 = uniqueLine("multi-keep")
        StallMemory.record(line: line2, badKernel: "fsplayer")
        StallMemory.record(line: line2, badKernel: "aether")
        XCTAssertNil(StallMemory.preferredKernel(line: line2, selected: "avplayer"))
    }

    func testNoMemoryNoPreference() {
        let line = uniqueLine("none")
        XCTAssertNil(StallMemory.badKernel(line: line))
        XCTAssertNil(StallMemory.preferredKernel(line: line, selected: "aether"))
    }

    func testRecordRejectsUnknownKernelAndEmptyLine() {
        let line = uniqueLine("unknown")
        StallMemory.record(line: line, badKernel: "mpv")
        XCTAssertNil(StallMemory.badKernel(line: line))
        StallMemory.record(line: "", badKernel: "aether")
        XCTAssertNil(StallMemory.badKernel(line: ""))
    }

    func testClearOnlyWhenKernelMatches() {
        let line = uniqueLine("clear")
        StallMemory.record(line: line, badKernel: "aether")
        StallMemory.clear(line: line, ifBadKernel: "fsplayer") // 手动切到别的内核不清
        XCTAssertEqual(StallMemory.badKernel(line: line), "aether")
        StallMemory.clear(line: line, ifBadKernel: "aether") // 切回坏内核才清
        XCTAssertNil(StallMemory.badKernel(line: line))
    }
}
