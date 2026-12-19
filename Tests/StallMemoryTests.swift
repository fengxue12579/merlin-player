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

    func testPreferredKernelMapping() {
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
            XCTAssertEqual(StallMemory.preferredKernel(line: line), preferred)
        }
    }

    func testNoMemoryNoPreference() {
        let line = uniqueLine("none")
        XCTAssertNil(StallMemory.badKernel(line: line))
        XCTAssertNil(StallMemory.preferredKernel(line: line))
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
