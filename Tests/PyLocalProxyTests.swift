import XCTest

// Python 源消费接线纯逻辑单测（2026-12-22）：localProxy URL
// 识别/改写/清单重写/Range 切片 + py 站映射键。
// 前置（父级收口）：project.yml MerlinPlayerTests sources 须加
//   - path: Sources/PythonSpiderHost.swift
// 其外部符号（CatSite/CatList/CatItem/CatClient.PlayResult/
// CatSiteView/AetherExternalSubtitle）由 Tests/SupportStubs.swift
// 最小桩补齐；LiveClassifier 在已编入的 Models.swift。
final class PyLocalProxyTests: XCTestCase {

    // MARK: - 识别

    func testRecognizesTVBoxProxyForms() {
        XCTAssertTrue(PyProxyURL.isLocalProxyURL(
            "http://127.0.0.1:9978/proxy?do=py&url=https%3A%2F%2Fx%2Fa.m3u8"))
        XCTAssertTrue(PyProxyURL.isLocalProxyURL(
            "http://localhost:9978/proxy?do=py&type=media"))
        XCTAssertTrue(PyProxyURL.isLocalProxyURL(
            "http://127.0.0.1/proxy?u=abc"))
        XCTAssertTrue(PyProxyURL.isLocalProxyURL("/proxy?do=py&u=abc"))
        XCTAssertTrue(PyProxyURL.isLocalProxyURL(
            "http://[::1]:9978/proxy?do=py"))
    }

    func testRejectsNonProxyAndExternalURLs() {
        // 猫源 Node 路径不劫持
        XCTAssertFalse(PyProxyURL.isLocalProxyURL(
            "http://127.0.0.1:9988/spider/key/3/home"))
        XCTAssertFalse(PyProxyURL.isLocalProxyURL(
            "http://127.0.0.1:9988/website/danmu/fe"))
        // 外部站 /proxy 路径不劫持
        XCTAssertFalse(PyProxyURL.isLocalProxyURL(
            "https://example.com/proxy?url=x"))
        // 直链与空串
        XCTAssertFalse(PyProxyURL.isLocalProxyURL("https://cdn.example.com/a.m3u8"))
        XCTAssertFalse(PyProxyURL.isLocalProxyURL(""))
        XCTAssertFalse(PyProxyURL.isLocalProxyURL("/proxyabc?x=1"))
    }

    // MARK: - 改写

    func testRewritePreservesRawQuery() {
        let raw = "http://127.0.0.1:9978/proxy?do=py&url=https%3A%2F%2Fx%2Fa.m3u8%3Ft%3D1%26s%3D2"
        XCTAssertEqual(
            PyProxyURL.rewritten(raw, serverBase: "http://127.0.0.1:54321",
                                 token: "tok-1"),
            "http://127.0.0.1:54321/pyproxy/tok-1?do=py&url=https%3A%2F%2Fx%2Fa.m3u8%3Ft%3D1%26s%3D2")
        XCTAssertEqual(
            PyProxyURL.rewritten("/proxy?u=abc",
                                 serverBase: "http://127.0.0.1:54321/",
                                 token: "tok-1"),
            "http://127.0.0.1:54321/pyproxy/tok-1?u=abc")
        XCTAssertNil(PyProxyURL.rewritten(
            "https://cdn.example.com/a.m3u8",
            serverBase: "http://127.0.0.1:54321", token: "tok-1"))
    }

    func testQueryParamsDecoding() {
        let params = PyProxyURL.queryParams(
            from: "/pyproxy/tok?do=py&url=https%3A%2F%2Fx%2Fa.m3u8&type=media&flag")
        XCTAssertEqual(params["do"], "py")
        XCTAssertEqual(params["url"], "https://x/a.m3u8")
        XCTAssertEqual(params["type"], "media")
        XCTAssertEqual(params["flag"], "")
        // 同名后者覆盖（TVBox HashMap 口径）
        XCTAssertEqual(
            PyProxyURL.queryParams(from: "http://127.0.0.1:9978/proxy?a=1&a=2")["a"],
            "2")
    }

    // MARK: - 清单重写

    func testRewritePlaylistSegmentsAndKeyURI() {
        let playlist = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:9978/proxy?do=py&type=key&u=k1"
        #EXTINF:6.0,
        http://127.0.0.1:9978/proxy?do=py&type=media&url=seg1
        #EXTINF:6.0,
        https://cdn.example.com/seg2.ts
        #EXT-X-ENDLIST
        """
        let out = PyProxyURL.rewritePlaylist(
            playlist, serverBase: "http://127.0.0.1:54321", token: "tok-1")
        XCTAssertTrue(out.contains(
            "URI=\"http://127.0.0.1:54321/pyproxy/tok-1?do=py&type=key&u=k1\""))
        XCTAssertTrue(out.contains(
            "http://127.0.0.1:54321/pyproxy/tok-1?do=py&type=media&url=seg1"))
        // 直连分片与标签原样
        XCTAssertTrue(out.contains("https://cdn.example.com/seg2.ts"))
        XCTAssertFalse(out.contains("9978"))
    }

    // MARK: - Range 切片

    func testRangeSlice() {
        let body = Data("0123456789".utf8)
        XCTAssertNil(PyProxyURL.slice(body: body, rangeHeader: nil))
        let mid = PyProxyURL.slice(body: body, rangeHeader: "bytes=2-5")
        XCTAssertEqual(mid?.status, 206)
        XCTAssertEqual(mid.map { String(decoding: $0.body, as: UTF8.self) },
                       "2345")
        XCTAssertEqual(mid?.contentRange, "bytes 2-5/10")
        let open = PyProxyURL.slice(body: body, rangeHeader: "bytes=8-")
        XCTAssertEqual(open.map { String(decoding: $0.body, as: UTF8.self) },
                       "89")
        let suffix = PyProxyURL.slice(body: body, rangeHeader: "bytes=-3")
        XCTAssertEqual(suffix.map { String(decoding: $0.body, as: UTF8.self) },
                       "789")
        // 越界/非法回 416，不切出假数据
        XCTAssertEqual(PyProxyURL.slice(body: body,
                                        rangeHeader: "bytes=99-100")?.status,
                       416)
        XCTAssertEqual(PyProxyURL.slice(body: body,
                                        rangeHeader: "bytes=5-2")?.status,
                       416)
    }

    // MARK: - py 站映射键

    func testPySpiderSiteKeyRoundTrip() {
        let file = PySpiderFile(
            fileName: "demo.py",
            url: URL(fileURLWithPath: "/tmp/demo.py"),
            size: 1, modified: nil, enabled: true)
        let site = PySpiderSite.site(for: file)
        XCTAssertEqual(site.key, "py:demo.py")
        XCTAssertEqual(site.api, "py://demo.py")
        XCTAssertEqual(site.name, "demo")
        XCTAssertEqual(PySpiderSite.fileName(fromKey: site.key), "demo.py")
        XCTAssertNil(PySpiderSite.fileName(fromKey: "catkey"))
        XCTAssertNil(PySpiderSite.fileName(fromKey: "py:"))
    }
}
