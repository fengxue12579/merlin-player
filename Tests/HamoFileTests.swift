import XCTest

// HamoFile：$file 本地缓存的隔离键与扩展名白名单。
// 只测纯口径 + save/read/remove 往返（写模拟器 Application Support，
// 用唯一 moduleId 隔离）；LRU 2GB 淘汰不可在单测里真实触发，见报告边界。
final class HamoFileTests: XCTestCase {

    private let moduleId = "test-\(UUID().uuidString)"
    private let version = "0.0.1"

    override func tearDown() {
        HamoFile.remove(moduleId: moduleId, version: version, key: "k1", ext: "mp4")
        super.tearDown()
    }

    func testSHA256KnownVector() {
        // NIST 已知向量：SHA256("abc")
        XCTAssertEqual(HamoFile.sha256("abc"),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testExtensionWhitelistCaseInsensitive() {
        XCTAssertNotNil(HamoFile.fileURL(moduleId: moduleId, version: version,
                                         key: "k1", ext: "MP4"))
        XCTAssertNil(HamoFile.fileURL(moduleId: moduleId, version: version,
                                      key: "k1", ext: "exe"))
        XCTAssertNil(HamoFile.fileURL(moduleId: moduleId, version: version,
                                      key: "k1", ext: ""))
    }

    func testSaveReadRemoveRoundTrip() {
        XCTAssertNil(HamoFile.cachedURL(moduleId: moduleId, version: version,
                                       key: "k1", ext: "mp4"))
        let payload = Data("hello".utf8)
        XCTAssertNotNil(HamoFile.save(moduleId: moduleId, version: version,
                                      key: "k1", ext: "mp4", data: payload))
        XCTAssertEqual(HamoFile.read(moduleId: moduleId, version: version,
                                     key: "k1", ext: "mp4"), payload)
        XCTAssertNotNil(HamoFile.cachedURL(moduleId: moduleId, version: version,
                                           key: "k1", ext: "mp4"))
        HamoFile.remove(moduleId: moduleId, version: version, key: "k1", ext: "mp4")
        XCTAssertNil(HamoFile.read(moduleId: moduleId, version: version,
                                    key: "k1", ext: "mp4"))
    }

    func testSaveRejectsOversize() {
        let oversize = Data(count: HamoFile.maxBytes + 1)
        XCTAssertNil(HamoFile.save(moduleId: moduleId, version: version,
                                   key: "k1", ext: "mp4", data: oversize))
    }

    func testModuleIsolationByDirectory() {
        let a = HamoFile.dir(moduleId: "mod-a", version: version)
        let b = HamoFile.dir(moduleId: "mod-b", version: version)
        let aNextVersion = HamoFile.dir(moduleId: "mod-a", version: "0.0.2")
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, aNextVersion) // 版本进隔离键，升版不读旧缓存
    }
}
