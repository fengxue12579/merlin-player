import Foundation
import SwiftUI
import Network
import AVKit

// MARK: - 磁力本地播放（1.2.4 片B）
// 链：magnet:/avdb:mag: link -> MagnetLink.parse -> MagnetEngine
// (libtorrent，MagnetEngine.swift，dlopen MagnetBridge.xcframework)
// -> 选最大视频文件 -> deadline 顺序调度 -> 本地 Range 服务
// -> http://127.0.0.1:<port>/stream/<文件名> 交 AE/FS 现有 playURL 路。
// 引擎 xcframework 由 CI 自建（magnet-trial/build-libtorrent-xcframework.sh），
// 未装入时明示不可用，不假装能播、不回退 115。未真机，关闭 0。

struct MagnetLink: Equatable {
    enum HashKind: String { case btihV1Hex, btihV1Base32, btmhV2 }
    let uri: String
    let infoHash: String
    let hashKind: HashKind
    let name: String?
    let trackers: [String]
    enum ParseError: Error, LocalizedError {
        case notMagnet, noInfoHash, badHash, ed2kUnsupported
        var errorDescription: String? {
            switch self {
            case .notMagnet: return "不是磁力链接"
            case .noInfoHash: return "磁力链接缺 info hash"
            case .badHash: return "info hash 格式不对"
            case .ed2kUnsupported:
                return "ed2k 链接不支持本地磁力播放，请换一条 magnet 磁力"
            }
        }
    }
    /// 归一磁力 URI：avdb:mag: 合成链与原链统一以此喂引擎，
    /// trackers 原样保留（Sukebei/LTX 带 tr 的链不丢 tracker）。
    var magnetURI: String { uri }
    static func parse(_ uri: String) throws -> MagnetLink {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("ed2k://") {
            throw ParseError.ed2kUnsupported
        }
        // AVDB 选集 link avdb:mag:<mid>:<hash>：40 位 hex 是 btih，
        // 32 位 hex 是 ed2k 记录（AVDB-Hamo.js loadResourceMagSelected
        // 同口径），宿主直走本地磁力不走 115，ed2k 明示不支持。
        if let route = MagnetRoute.classify(trimmed) {
            switch route {
            case .magnet(let normalized, _) where normalized != trimmed:
                return try parse(normalized)
            case .ed2kUnsupported:
                throw ParseError.ed2kUnsupported
            case .magnet:
                break
            }
        }
        guard trimmed.lowercased().hasPrefix("magnet:?"),
              let comps = URLComponents(string: trimmed)
        else { throw ParseError.notMagnet }
        var infoHash: String?, kind: HashKind?, name: String?
        var trackers: [String] = []
        for item in comps.queryItems ?? [] {
            let value = item.value ?? ""
            switch item.name {
            case "xt":
                let low = value.lowercased()
                if low.hasPrefix("urn:btih:") {
                    let raw = String(value.dropFirst(9))
                    if raw.count == 40, raw.allSatisfy(\.isHexDigit) {
                        infoHash = raw.lowercased(); kind = .btihV1Hex
                    } else if raw.count == 32, let data = base32Decode(raw) {
                        infoHash = data.map { String(format: "%02x", $0) }
                            .joined()
                        kind = .btihV1Base32
                    } else { throw ParseError.badHash }
                } else if low.hasPrefix("urn:btmh:") {
                    let raw = String(value.dropFirst(9))
                    guard raw.count >= 68, raw.allSatisfy(\.isHexDigit)
                    else { throw ParseError.badHash }
                    infoHash = raw.lowercased(); kind = .btmhV2
                }
            case "dn": name = value
            case "tr": trackers.append(value)
            default: break
            }
        }
        guard let infoHash, let kind else { throw ParseError.noInfoHash }
        return MagnetLink(uri: trimmed, infoHash: infoHash,
                          hashKind: kind, name: name, trackers: trackers)
    }
    private static func base32Decode(_ s: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0, out = Data()
        for ch in s.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx; bits += 5
            if bits >= 8 {
                out.append(UInt8((value >> (bits - 8)) & 0xff)); bits -= 8
            }
        }
        return out.count == 20 ? out : nil
    }
}

/// deadline 窗口调度（libtorrent set_piece_deadline 模型，
/// 不用 sequential_download，与 deadline 冲突）
struct MagnetPieceScheduler {
    let pieceLength: Int64, fileSize: Int64, firstPiece: Int, lastPiece: Int
    var headPieces = 8, tailPieces = 4, window = 16
    private(set) var deadlines: [Int: Int] = [:]
    private(set) var priorities: [Int: Int] = [:]
    init(pieceLength: Int64, fileSize: Int64, fileOffset: Int64 = 0) {
        let pl = max(pieceLength, 1)
        self.pieceLength = pl; self.fileSize = fileSize
        firstPiece = Int(fileOffset / pl)
        lastPiece = Int((fileOffset + max(fileSize, 1) - 1) / pl)
    }
    mutating func start() {
        deadlines.removeAll(); priorities.removeAll()
        for i in 0..<headPieces {
            let p = firstPiece + i
            guard p <= lastPiece else { break }
            deadlines[p] = i * 30; priorities[p] = 7
        }
        for i in 0..<tailPieces {
            let p = lastPiece - i
            guard p >= firstPiece, deadlines[p] == nil else { continue }
            deadlines[p] = 1000 + i * 100; priorities[p] = 5
        }
    }
    mutating func seek(byteOffset: Int64) {
        let center = firstPiece + Int(max(byteOffset, 0) / pieceLength)
        deadlines.removeAll(); priorities.removeAll()
        // 尾片常驻低优先（moov 索引），seek 后不清掉
        for i in 0..<tailPieces {
            let p = lastPiece - i
            guard p >= firstPiece else { continue }
            deadlines[p] = 1000 + i * 100; priorities[p] = 5
        }
        for i in 0..<window {
            let p = center + i
            guard p <= lastPiece else { break }
            deadlines[p] = i * 30; priorities[p] = i < 3 ? 7 : 4
        }
    }
}

enum MagnetRangeError: Error { case unsatisfiable }
func magnetParseHTTPRange(_ header: String?, size: Int64) throws
    -> ClosedRange<Int64>? {
    guard let header else { return nil }
    let parts = header.trimmingCharacters(in: .whitespaces)
        .replacingOccurrences(of: "bytes=", with: "")
        .split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 else { throw MagnetRangeError.unsatisfiable }
    if parts[0].isEmpty {
        guard let n = Int64(parts[1]), n > 0
        else { throw MagnetRangeError.unsatisfiable }
        return max(0, size - n)...(size - 1)
    }
    guard let start = Int64(parts[0]), start < size
    else { throw MagnetRangeError.unsatisfiable }
    let end = parts[1].isEmpty ? size - 1
        : min(Int64(parts[1]) ?? -1, size - 1)
    guard end >= start else { throw MagnetRangeError.unsatisfiable }
    return start...end
}

struct MagnetFile: Identifiable, Equatable {
    let index: Int, path: String, size: Int64, offset: Int64
    var id: Int { index }
    var fileName: String { (path as NSString).lastPathComponent }
    var isVideo: Bool {
        ["mkv", "mp4", "avi", "mov", "ts", "m2ts", "webm", "m4v",
         "wmv", "flv", "mpg", "mpeg", "rmvb"]
            .contains((path as NSString).pathExtension.lowercased())
    }
    var isSubtitle: Bool {
        ["srt", "ass", "ssa", "vtt"]
            .contains((path as NSString).pathExtension.lowercased())
    }
    /// 选最大视频文件（画质优先口径：同种子内最大视频即正片，
    /// sample/预告小文件不抢）；无视频回 nil 明示。
    static func largestVideo(in files: [MagnetFile]) -> MagnetFile? {
        files.filter(\.isVideo).max { $0.size < $1.size }
    }
}

struct MagnetProgress: Equatable {
    var fraction: Double = 0
    var downloadRate: Int64 = 0
    var peers: Int = 0
    var downloadedBytes: Int64 = 0
}

/// 引擎协议：MagnetEngine（libtorrent 桥）实现此协议，
/// UI/Range/服务层只认协议不认桥细节。
protocol MagnetEngineProtocol: AnyObject {
    var isAvailable: Bool { get }
    var unavailableReason: String? { get }
    func addMagnet(_ link: MagnetLink,
                   onProgress: @escaping (MagnetProgress) -> Void)
        async throws -> [MagnetFile]
    func selectFile(_ file: MagnetFile, in files: [MagnetFile],
                    pieceLength: Int64)
    func applyDeadlines(_ scheduler: MagnetPieceScheduler)
    func readBytes(fileIndex: Int, range: ClosedRange<Int64>) -> Data?
    func progress() -> MagnetProgress
    func stop(deleteFiles: Bool)
}

/// 本地 Range 服务：127.0.0.1 随机端口。HEAD 只回元数据；
/// GET 缺片先触发调度并等片（播放器对 503 不重试，等片比
/// 立即 503 更能起播），等满上限仍缺才 503。单响应封顶
/// 4MiB 分段回 206，防整文件 range 把内存/等片拖死。
final class MagnetRangeServer {
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    var fileSize: Int64 = 0
    var fileName: String = "stream.mkv"
    var readBytes: ((ClosedRange<Int64>) -> Data?)?
    var onWant: ((ClosedRange<Int64>) -> Void)?
    var waitSeconds: TimeInterval = 25
    static let maxChunk: Int64 = 4 * 1024 * 1024
    private let queue = DispatchQueue(
        label: "merlin.magnet.range", qos: .userInitiated,
        attributes: .concurrent)

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.port = l.port?.rawValue ?? 0 }
        }
        l.start(queue: queue)
        // 端口就绪等待（NWListener ready 异步，调用方拿 URL 前须等）
        let deadline = Date().addingTimeInterval(3)
        while port == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard port > 0 else {
            throw NSError(domain: "MagnetRange", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "本地磁力服务启动失败"])
        }
    }
    func stop() { listener?.cancel(); listener = nil; port = 0 }
    var streamURL: URL? {
        guard port > 0 else { return nil }
        let name = fileName.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? "stream.mkv"
        return URL(string: "http://127.0.0.1:\(port)/stream/\(name)")
    }
    private var contentType: String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        default: return "application/octet-stream"
        }
    }
    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] data, _, _, _ in
            guard let self, let data,
                  let req = String(data: data, encoding: .utf8)
            else { conn.cancel(); return }
            let lines = req.components(separatedBy: "\r\n")
            let isHead = lines.first?.hasPrefix("HEAD") ?? false
            let rangeHeader = lines
                .first { $0.lowercased().hasPrefix("range:") }
                .map {
                    String($0.dropFirst(6))
                        .trimmingCharacters(in: .whitespaces)
                }
            self.respond(conn, isHead: isHead, rangeHeader: rangeHeader,
                         deadline: Date().addingTimeInterval(
                            self.waitSeconds))
        }
    }
    private func respond(_ conn: NWConnection, isHead: Bool,
                         rangeHeader: String?, deadline: Date) {
        func send(_ status: String, _ headers: [String],
                  _ body: Data = Data()) {
            let head = "HTTP/1.1 \(status)\r\n"
                + headers.joined(separator: "\r\n") + "\r\n\r\n"
            var payload = Data(head.utf8); payload.append(body)
            conn.send(content: payload,
                      completion: .contentProcessed { _ in conn.cancel() })
        }
        guard fileSize > 0 else {
            send("503 Service Unavailable", ["Content-Length: 0"]); return
        }
        let range: ClosedRange<Int64>?
        do { range = try magnetParseHTTPRange(rangeHeader, size: fileSize) }
        catch {
            send("416 Range Not Satisfiable",
                 ["Content-Range: bytes */\(fileSize)",
                  "Content-Length: 0"])
            return
        }
        var r = range ?? 0...(fileSize - 1)
        if r.upperBound - r.lowerBound + 1 > Self.maxChunk {
            r = r.lowerBound...(r.lowerBound + Self.maxChunk - 1)
        }
        let length = r.upperBound - r.lowerBound + 1
        var headers = ["Accept-Ranges: bytes",
                       "Content-Length: \(length)",
                       "Content-Type: \(contentType)"]
        if range != nil || length < fileSize {
            headers.append(
                "Content-Range: bytes \(r.lowerBound)-\(r.upperBound)/\(fileSize)")
        }
        let status = (range == nil && length == fileSize)
            ? "200 OK" : "206 Partial Content"
        if isHead { send(status, headers); return }
        if let body = readBytes?(r), Int64(body.count) == length {
            send(status, headers, body); return
        }
        onWant?(r)
        guard Date() < deadline else {
            send("503 Service Unavailable",
                 ["Content-Length: 0", "Retry-After: 1"])
            return
        }
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.respond(conn, isHead: isHead,
                          rangeHeader: rangeHeader, deadline: deadline)
        }
    }
}

// MARK: - 粘贴入口（试验页，解析后可播）
/// 公开接口供 Views2 调用：onPlay 注入时把本地 Range URL 交
/// 宿主播放器（AE/FS）；未注入时试验页内 AVKit 兜底播
/// （MKV/HEVC 在 AVPlayer 可能黑屏，正式路走 onPlay）。
struct MagnetTrialView: View {
    var onPlay: ((URL, String) -> Void)? = nil
    @State private var text = ""
    @State private var result = ""
    @State private var busy = false
    @State private var player: AVPlayer?
    @State private var showPlayer = false
    var body: some View {
        Form {
            Section("粘贴磁力链接") {
                TextField("magnet:?xt=urn:btih:...", text: $text,
                          axis: .vertical)
                    .lineLimit(3...6)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button(busy ? "连接中…" : "解析并播放") {
                    Task { await play() }
                }
                .disabled(busy
                    || text.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
                if !MagnetEngine.shared.isAvailable {
                    Text(MagnetEngine.shared.unavailableReason
                        ?? "磁力引擎未装入")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !result.isEmpty {
                Section("结果") { Text(result).font(.footnote) }
            }
        }
        .navigationTitle("磁力播放（试验）")
        .sheet(isPresented: $showPlayer) {
            if let player { VideoPlayer(player: player) }
        }
        .onDisappear {
            if !showPlayer { MagnetPlaybackService.shared.stop() }
        }
    }
    private func play() async {
        busy = true
        defer { busy = false }
        do {
            let link = try MagnetLink.parse(text)
            result = "解析成功：\(link.name ?? link.infoHash)\n"
                + "Tracker \(link.trackers.count) 个，连接 peer 中…"
            let playback = try await MagnetPlaybackService.shared
                .prepare(link) { p in
                    Task { @MainActor in
                        result = "下载中 \(Int(p.fraction * 100))% · "
                            + "\(p.peers) peer · "
                            + "\(p.downloadRate / 1024) KB/s"
                    }
                }
            result = "已选最大视频：\(playback.file.fileName)\n"
                + "大小 \(playback.file.size / 1_048_576) MB\n"
                + "本地地址：\(playback.url.absoluteString)"
            if let onPlay {
                onPlay(playback.url, playback.file.fileName)
            } else {
                player = AVPlayer(url: playback.url)
                showPlayer = true
                player?.play()
            }
        } catch {
            result = "失败：\(error.localizedDescription)"
        }
    }
}
