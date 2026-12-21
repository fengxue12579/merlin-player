import Foundation
import SwiftUI
import Network

// MARK: - 磁力最小试验入 App（2026-12-22）
// 已入：磁力解析、片调度模型、本地 Range 服务、粘贴入口。
// 未入：libtorrent 引擎（CI 自建 xcframework 后接 MagnetEngine 协议），
// 当前粘贴只解析并明示引擎未接，不假装能播。关闭 0，真机待验。

struct MagnetLink: Equatable {
    enum HashKind: String { case btihV1Hex, btihV1Base32, btmhV2 }
    let infoHash: String
    let hashKind: HashKind
    let name: String?
    let trackers: [String]
    enum ParseError: Error, LocalizedError {
        case notMagnet, noInfoHash, badHash
        var errorDescription: String? {
            switch self {
            case .notMagnet: return "不是磁力链接"
            case .noInfoHash: return "磁力链接缺 info hash"
            case .badHash: return "info hash 格式不对"
            }
        }
    }
    static func parse(_ uri: String) throws -> MagnetLink {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?"),
              let comps = URLComponents(string: trimmed) else { throw ParseError.notMagnet }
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
                        infoHash = data.map { String(format: "%02x", $0) }.joined(); kind = .btihV1Base32
                    } else { throw ParseError.badHash }
                } else if low.hasPrefix("urn:btmh:") {
                    let raw = String(value.dropFirst(9))
                    guard raw.count >= 68, raw.allSatisfy(\.isHexDigit) else { throw ParseError.badHash }
                    infoHash = raw.lowercased(); kind = .btmhV2
                }
            case "dn": name = value
            case "tr": trackers.append(value)
            default: break
            }
        }
        guard let infoHash, let kind else { throw ParseError.noInfoHash }
        return MagnetLink(infoHash: infoHash, hashKind: kind, name: name, trackers: trackers)
    }
    private static func base32Decode(_ s: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0, out = Data()
        for ch in s.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx; bits += 5
            if bits >= 8 { out.append(UInt8((value >> (bits - 8)) & 0xff)); bits -= 8 }
        }
        return out.count == 20 ? out : nil
    }
}

/// deadline 窗口调度（libtorrent set_piece_deadline 模型，不用 sequential_download）
struct MagnetPieceScheduler {
    let pieceLength: Int64, fileSize: Int64, firstPiece: Int, lastPiece: Int
    var headPieces = 8, tailPieces = 4, window = 16
    private(set) var deadlines: [Int: Int] = [:]
    private(set) var priorities: [Int: Int] = [:]
    init(pieceLength: Int64, fileSize: Int64, fileOffset: Int64 = 0) {
        self.pieceLength = pieceLength; self.fileSize = fileSize
        firstPiece = Int(fileOffset / pieceLength)
        lastPiece = Int((fileOffset + fileSize - 1) / pieceLength)
    }
    mutating func start() {
        deadlines.removeAll(); priorities.removeAll()
        for i in 0..<headPieces { let p = firstPiece + i; guard p <= lastPiece else { break }; deadlines[p] = i * 30; priorities[p] = 7 }
        for i in 0..<tailPieces { let p = lastPiece - i; guard p >= firstPiece, deadlines[p] == nil else { continue }; deadlines[p] = 1000 + i * 100; priorities[p] = 5 }
    }
    mutating func seek(byteOffset: Int64) {
        let center = firstPiece + Int(byteOffset / pieceLength)
        deadlines.removeAll(); priorities.removeAll()
        for i in 0..<window { let p = center + i; guard p <= lastPiece else { break }; deadlines[p] = i * 30; priorities[p] = i < 3 ? 7 : 4 }
    }
}

enum MagnetRangeError: Error { case unsatisfiable }
func magnetParseHTTPRange(_ header: String?, size: Int64) throws -> ClosedRange<Int64>? {
    guard let header else { return nil }
    let parts = header.trimmingCharacters(in: .whitespaces)
        .replacingOccurrences(of: "bytes=", with: "")
        .split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 else { throw MagnetRangeError.unsatisfiable }
    if parts[0].isEmpty {
        guard let n = Int64(parts[1]), n > 0 else { throw MagnetRangeError.unsatisfiable }
        return max(0, size - n)...(size - 1)
    }
    guard let start = Int64(parts[0]), start < size else { throw MagnetRangeError.unsatisfiable }
    let end = parts[1].isEmpty ? size - 1 : min(Int64(parts[1]) ?? -1, size - 1)
    guard end >= start else { throw MagnetRangeError.unsatisfiable }
    return start...end
}

/// 引擎协议：libtorrent xcframework 落地后实现此协议，UI/Range 层不改。
protocol MagnetEngine: AnyObject {
    func addMagnet(_ link: MagnetLink, completion: @escaping (Result<[MagnetFile], Error>) -> Void)
    func applyDeadlines(_ scheduler: MagnetPieceScheduler)
    func readBytes(fileIndex: Int, range: ClosedRange<Int64>) -> Data?
}
struct MagnetFile: Identifiable, Equatable {
    let index: Int, path: String, size: Int64
    var id: Int { index }
    var isVideo: Bool { ["mkv","mp4","avi","mov","ts","webm","m4v"].contains((path as NSString).pathExtension.lowercased()) }
}

/// 本地 Range 服务：127.0.0.1 随机端口，HEAD 只回元数据，GET 缺片回 503 触发调度。
final class MagnetRangeServer {
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    var fileSize: Int64 = 0
    var readBytes: ((ClosedRange<Int64>) -> Data?)?
    var onWant: ((ClosedRange<Int64>) -> Void)?
    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.port = l.port?.rawValue ?? 0 }
        }
        l.start(queue: .global(qos: .userInitiated))
    }
    func stop() { listener?.cancel(); listener = nil; port = 0 }
    var streamURL: URL? { port > 0 ? URL(string: "http://127.0.0.1:\(port)/stream") : nil }
    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else { conn.cancel(); return }
            let lines = req.components(separatedBy: "\r\n")
            let isHead = lines.first?.hasPrefix("HEAD") ?? false
            let rangeHeader = lines.first { $0.lowercased().hasPrefix("range:") }
                .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            self.respond(conn, isHead: isHead, rangeHeader: rangeHeader)
        }
    }
    private func respond(_ conn: NWConnection, isHead: Bool, rangeHeader: String?) {
        func send(_ status: String, _ headers: [String], _ body: Data = Data()) {
            var head = "HTTP/1.1 \(status)\r\n" + headers.joined(separator: "\r\n") + "\r\n\r\n"
            var payload = Data(head.utf8); payload.append(body)
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
        guard fileSize > 0 else { send("503 Service Unavailable", ["Content-Length: 0"]); return }
        let range: ClosedRange<Int64>?
        do { range = try magnetParseHTTPRange(rangeHeader, size: fileSize) }
        catch { send("416 Range Not Satisfiable", ["Content-Range: bytes */\(fileSize)", "Content-Length: 0"]); return }
        let r = range ?? 0...(fileSize - 1)
        let length = r.upperBound - r.lowerBound + 1
        var headers = ["Accept-Ranges: bytes", "Content-Length: \(length)", "Content-Type: application/octet-stream"]
        if range != nil { headers.append("Content-Range: bytes \(r.lowerBound)-\(r.upperBound)/\(fileSize)") }
        if isHead { send(range == nil ? "200 OK" : "206 Partial Content", headers); return }
        guard let body = readBytes?(r), Int64(body.count) == length else {
            onWant?(r); send("503 Service Unavailable", ["Content-Length: 0", "Retry-After: 1"]); return
        }
        send(range == nil ? "200 OK" : "206 Partial Content", headers, body)
    }
}

// MARK: - 粘贴入口（最小试验）
struct MagnetTrialView: View {
    @State private var text = ""
    @State private var result = ""
    var body: some View {
        Form {
            Section("粘贴磁力链接") {
                TextField("magnet:?xt=urn:btih:...", text: $text, axis: .vertical).lineLimit(3...6)
                Button("解析") {
                    do {
                        let link = try MagnetLink.parse(text)
                        result = "解析成功\n名称：\(link.name ?? "（无）")\nHash：\(link.infoHash)\n类型：\(link.hashKind.rawValue)\nTracker：\(link.trackers.count) 个\n\n引擎未接：libtorrent 待 CI 自建 xcframework，当前不能下载播放。"
                    } catch { result = "解析失败：\(error.localizedDescription)" }
                }
            }
            if !result.isEmpty { Section("结果") { Text(result).font(.footnote) } }
        }
        .navigationTitle("磁力播放（试验）")
    }
}
