import Foundation
import Darwin

// MARK: - libtorrent 引擎封装（1.2.4 片B）
// GitHub 核实（2026-12-22，铁律14）：无成熟可用 iOS SPM 包——
// XITRIX/LibTorrent-Swift 无 Package.swift（xcodeproj+make.sh+
// submodule，iTorrent 整 App 用，libtorrent 2.0.11）；
// jowtheshiba/SwiftyLibTorrent 靠系统 libtorrent（macOS/Linux，
// iOS 链接不支持）；tryAGI/LibtorrentSDK 0.2.14 product
// LibtorrentSDK 但平台地板 iOS 26.1/swift-tools 6.3，本工程
// 部署目标 17.4 用不了；SwiftyLab/Skein TorrentKit 地板 iOS 26
// 且须本地 make openssl。故走 CI 自建 xcframework：
// magnet-trial/build-libtorrent-xcframework.sh 编 libtorrent
// v2.0.11 + magnet-trial/bridge/MagnetBridge.mm（C ABI）成
// Vendor/MagnetBridge.xcframework，父级在 project.yml 按
// NodeMobile 同形态 embed（需求见片B报告）。
// Swift 侧 dlopen 桥：xcframework 未装入时 App 照常编译运行，
// 磁力入口明示引擎未装；装入后零改动接通。不走 115。

enum MagnetEngineError: Error, LocalizedError {
    case unavailable(String)
    case metadataTimeout
    case noVideoFile([String])
    case bridge(String)
    var errorDescription: String? {
        switch self {
        case .unavailable(let why): return why
        case .metadataTimeout:
            return "磁力元数据超时（peer 太少或 tracker 不通），换一条磁力试试"
        case .noVideoFile(let names):
            return "种子里没有可播视频文件（共 \(names.count) 个文件）"
        case .bridge(let msg): return "磁力引擎错误：\(msg)"
        }
    }
}

/// MagnetBridge C ABI 函数表（与 magnet-trial/bridge/MagnetBridge.h
/// 逐项对位，改一处须同步另一处）
private struct MagnetBridgeAPI {
    typealias SessionCreate = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?;
    typealias SessionDestroy = @convention(c) (UnsafeMutableRawPointer?) -> Void;
    typealias AddMagnet = @convention(c) ( UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32;
    typealias WaitMetadata = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32) -> Int32;
    typealias FileCount = @convention(c) ( UnsafeMutableRawPointer?, Int32) -> Int32;
    typealias FileInfo = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32, UnsafeMutablePointer<CChar>?, Int32, UnsafeMutablePointer<Int64>?, UnsafeMutablePointer<Int64>?) -> Int32;
    typealias PieceLength = @convention(c) ( UnsafeMutableRawPointer?, Int32) -> Int64;
    typealias SetFilePriority = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32, Int32) -> Void;
    typealias SetPieceDeadline = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32) -> Void;
    typealias ClearDeadlines = @convention(c) ( UnsafeMutableRawPointer?, Int32) -> Void;
    typealias ReadRange = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32, Int64, Int64, UnsafeMutableRawPointer?) -> Int64;
    typealias Progress = @convention(c) ( UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<Double>?, UnsafeMutablePointer<Int64>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int64>?) -> Void;
    typealias Remove = @convention(c) ( UnsafeMutableRawPointer?, Int32, Int32) -> Void;
    typealias LastError = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?;

    let sessionCreate: SessionCreate
    let sessionDestroy: SessionDestroy
    let addMagnet: AddMagnet
    let waitMetadata: WaitMetadata
    let fileCount: FileCount
    let fileInfo: FileInfo
    let pieceLength: PieceLength
    let setFilePriority: SetFilePriority
    let setPieceDeadline: SetPieceDeadline
    let clearDeadlines: ClearDeadlines
    let readRange: ReadRange
    let progress: Progress
    let remove: Remove
    let lastError: LastError

    static func load() -> MagnetBridgeAPI? {
        let candidates = [
            Bundle.main.privateFrameworksPath.map {
                $0 + "/MagnetBridge.framework/MagnetBridge"
            },
            Bundle.main.bundlePath
                + "/Frameworks/MagnetBridge.framework/MagnetBridge",
        ].compactMap { $0 }
        var handle: UnsafeMutableRawPointer?
        for path in candidates {
            handle = dlopen(path, RTLD_NOW | RTLD_LOCAL)
            if handle != nil { break }
        }
        guard let handle else { return nil }
        func sym<T>(_ name: String, as type: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let create = sym("mb_session_create",
                               as: SessionCreate.self),
              let destroy = sym("mb_session_destroy",
                                as: SessionDestroy.self),
              let add = sym("mb_add_magnet", as: AddMagnet.self),
              let wait = sym("mb_wait_metadata",
                             as: WaitMetadata.self),
              let count = sym("mb_file_count", as: FileCount.self),
              let info = sym("mb_file_info", as: FileInfo.self),
              let plen = sym("mb_piece_length",
                             as: PieceLength.self),
              let fpri = sym("mb_set_file_priority",
                             as: SetFilePriority.self),
              let deadline = sym("mb_set_piece_deadline",
                                 as: SetPieceDeadline.self),
              let clear = sym("mb_clear_piece_deadlines",
                              as: ClearDeadlines.self),
              let read = sym("mb_read_file_range",
                             as: ReadRange.self),
              let prog = sym("mb_progress", as: Progress.self),
              let remove = sym("mb_remove", as: Remove.self),
              let err = sym("mb_last_error", as: LastError.self)
        else { return nil }
        return MagnetBridgeAPI(
            sessionCreate: create, sessionDestroy: destroy,
            addMagnet: add, waitMetadata: wait, fileCount: count,
            fileInfo: info, pieceLength: plen, setFilePriority: fpri,
            setPieceDeadline: deadline, clearDeadlines: clear,
            readRange: read, progress: prog, remove: remove,
            lastError: err)
    }
}

final class MagnetEngine: MagnetEngineProtocol, @unchecked Sendable {
    static let shared = MagnetEngine()
    private let api: MagnetBridgeAPI?
    private var session: UnsafeMutableRawPointer?
    private var torrentId: Int32 = -1
    private(set) var currentLink: MagnetLink?
    private(set) var selectedFile: MagnetFile?
    private(set) var pieceLength: Int64 = 0
    private let lock = NSLock()
    /// 元数据等待上限（冷门种 peer 慢，给足但不无限等）
    var metadataTimeoutSeconds: TimeInterval = 120

    private init() { api = MagnetBridgeAPI.load() }

    var isAvailable: Bool { api != nil }
    var unavailableReason: String? {
        api == nil
            ? "磁力引擎未装入：libtorrent xcframework 待 CI 自建"
                + "（magnet-trial/build-libtorrent-xcframework.sh），"
                + "当前不能本地磁力播放"
            : nil
    }

    private var cacheRoot: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(
            "MagnetCache", isDirectory: true)
    }
    private func ensureSession() throws -> UnsafeMutableRawPointer {
        guard let api else {
            throw MagnetEngineError.unavailable(
                unavailableReason ?? "磁力引擎未装入")
        }
        if let session { return session }
        try? FileManager.default.createDirectory(
            at: cacheRoot, withIntermediateDirectories: true)
        guard let s = cacheRoot.path.withCString({
            api.sessionCreate($0)
        }) else {
            throw MagnetEngineError.bridge(lastErrorText())
        }
        session = s
        return s
    }
    private func lastErrorText() -> String {
        guard let api, let session,
              let c = api.lastError(session) else { return "未知错误" }
        return String(cString: c)
    }

    func addMagnet(_ link: MagnetLink,
                   onProgress: @escaping (MagnetProgress) -> Void)
        async throws -> [MagnetFile] {
        lock.lock()
        let session: UnsafeMutableRawPointer
        do { session = try ensureSession() }
        catch { lock.unlock(); throw error }
        // 同 hash 重入复用在途任务，不重复 add
        if currentLink?.infoHash == link.infoHash, torrentId >= 0,
           let api, api.fileCount(session, torrentId) > 0 {
            let files = fileList(session: session)
            lock.unlock()
            return files
        }
        if torrentId >= 0 {
            api?.remove(session, torrentId, 0)
            torrentId = -1
        }
        currentLink = link
        selectedFile = nil
        let saveDir = cacheRoot.appendingPathComponent(
            link.infoHash, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: saveDir, withIntermediateDirectories: true)
        let id = link.magnetURI.withCString { uri in
            saveDir.path.withCString { dir in
                api!.addMagnet(session, uri, dir)
            }
        }
        guard id >= 0 else {
            let msg = lastErrorText()
            lock.unlock()
            throw MagnetEngineError.bridge(msg)
        }
        torrentId = id
        lock.unlock()
        // 等元数据：桥内分片等待，Swift 侧轮询进度回报 UI
        let deadline = Date().addingTimeInterval(
            metadataTimeoutSeconds)
        while Date() < deadline {
            let r = api!.waitMetadata(session, id, 1000)
            onProgress(progress())
            if r == 1 {
                lock.lock()
                pieceLength = api!.pieceLength(session, id)
                let files = fileList(session: session)
                lock.unlock()
                return files
            }
            if r < 0 {
                throw MagnetEngineError.bridge(lastErrorText())
            }
            try Task.checkCancellation()
        }
        throw MagnetEngineError.metadataTimeout
    }

    private func fileList(session: UnsafeMutableRawPointer)
        -> [MagnetFile] {
        guard let api, torrentId >= 0 else { return [] }
        let count = api.fileCount(session, torrentId)
        var out: [MagnetFile] = []
        for i in 0..<max(count, 0) {
            var buf = [CChar](repeating: 0, count: 4096)
            var size: Int64 = 0, offset: Int64 = 0
            let ok = buf.withUnsafeMutableBufferPointer { bp in
                api.fileInfo(session, torrentId, i, bp.baseAddress,
                             Int32(bp.count), &size, &offset)
            }
            guard ok == 1 else { continue }
            out.append(MagnetFile(
                index: Int(i), path: String(cString: buf),
                size: size, offset: offset))
        }
        return out
    }

    func selectFile(_ file: MagnetFile, in files: [MagnetFile],
                    pieceLength: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let api, let session, torrentId >= 0 else { return }
        selectedFile = file
        if pieceLength > 0 { self.pieceLength = pieceLength }
        for f in files {
            // 选中视频最高优先；字幕低优先顺带下；其余不下，
            // 带宽全给正片（顺序播放口径）
            let prio: Int32 = f.index == file.index ? 7
                : (f.isSubtitle ? 1 : 0)
            api.setFilePriority(session, torrentId,
                                Int32(f.index), prio)
        }
        var scheduler = MagnetPieceScheduler(
            pieceLength: self.pieceLength, fileSize: file.size,
            fileOffset: file.offset)
        scheduler.start()
        applyDeadlinesLocked(scheduler)
    }

    func applyDeadlines(_ scheduler: MagnetPieceScheduler) {
        lock.lock(); defer { lock.unlock() }
        applyDeadlinesLocked(scheduler)
    }
    private func applyDeadlinesLocked(
        _ scheduler: MagnetPieceScheduler) {
        guard let api, let session, torrentId >= 0 else { return }
        api.clearDeadlines(session, torrentId)
        for (piece, ms) in scheduler.deadlines {
            api.setPieceDeadline(
                session, torrentId, Int32(piece), Int32(ms),
                Int32(scheduler.priorities[piece] ?? 4))
        }
    }

    func readBytes(fileIndex: Int,
                   range: ClosedRange<Int64>) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let api, let session, torrentId >= 0 else { return nil }
        let length = range.upperBound - range.lowerBound + 1
        guard length > 0, length <= 64 * 1024 * 1024 else { return nil }
        var data = Data(count: Int(length))
        let read = data.withUnsafeMutableBytes { bp in
            api.readRange(session, torrentId, Int32(fileIndex),
                          range.lowerBound, length, bp.baseAddress)
        }
        return read == length ? data : nil
    }

    func progress() -> MagnetProgress {
        lock.lock(); defer { lock.unlock() }
        guard let api, let session, torrentId >= 0
        else { return MagnetProgress() }
        var fraction = 0.0, rate: Int64 = 0, downloaded: Int64 = 0
        var peers: Int32 = 0
        api.progress(session, torrentId, &fraction, &rate,
                     &peers, &downloaded)
        return MagnetProgress(fraction: fraction,
                              downloadRate: rate,
                              peers: Int(peers),
                              downloadedBytes: downloaded)
    }

    func stop(deleteFiles: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let api, let session, torrentId >= 0 else { return }
        api.remove(session, torrentId, deleteFiles ? 1 : 0)
        torrentId = -1
        currentLink = nil
        selectedFile = nil
    }
}

// MARK: - 播放服务（公开接口供 Views2/App 调用）
struct MagnetPlayback {
    let url: URL
    let file: MagnetFile
    let link: MagnetLink
}

/// 一次 prepare = 解析后全链：add magnet -> 元数据 ->
/// 选最大视频 -> deadline 调度 -> 本地 Range URL。
/// 调用方把 url 交现有播放器（AE/FS playURL 路）即可；
/// 退出播放调 stop() 关 Range 服务（下载任务保留续传，
/// stop(deleteFiles:) 才删缓存）。
final class MagnetPlaybackService: @unchecked Sendable {
    static let shared = MagnetPlaybackService()
    private let engine = MagnetEngine.shared
    private var server: MagnetRangeServer?
    private var scheduler: MagnetPieceScheduler?
    private var lastSeekAt = Date.distantPast
    private let lock = NSLock()
    private init() {}

    var isEngineAvailable: Bool { engine.isAvailable }

    /// link 形态全认：magnet: 原链 / avdb:mag:<mid>:<40hex>；
    /// ed2k 与 avdb 32 位 hash 明示不支持（不走 115）。
    func prepare(link rawLink: String,
                 onProgress: @escaping (MagnetProgress) -> Void
                    = { _ in }) async throws -> MagnetPlayback {
        try await prepare(MagnetLink.parse(rawLink),
                          onProgress: onProgress)
    }

    func prepare(_ link: MagnetLink,
                 onProgress: @escaping (MagnetProgress) -> Void
                    = { _ in }) async throws -> MagnetPlayback {
        guard engine.isAvailable else {
            throw MagnetEngineError.unavailable(
                engine.unavailableReason ?? "磁力引擎未装入")
        }
        let files = try await engine.addMagnet(
            link, onProgress: onProgress)
        guard let file = MagnetFile.largestVideo(in: files) else {
            throw MagnetEngineError.noVideoFile(files.map(\.path))
        }
        engine.selectFile(file, in: files,
                          pieceLength: engine.pieceLength)
        lock.lock()
        server?.stop()
        let srv = MagnetRangeServer()
        srv.fileSize = file.size
        srv.fileName = file.fileName
        scheduler = MagnetPieceScheduler(
            pieceLength: engine.pieceLength, fileSize: file.size,
            fileOffset: file.offset)
        scheduler?.start()
        srv.readBytes = { [weak self] range in
            self?.engine.readBytes(fileIndex: file.index,
                                   range: range)
        }
        srv.onWant = { [weak self] range in
            self?.want(range)
        }
        server = srv
        lock.unlock()
        try srv.start()
        guard let url = srv.streamURL else {
            throw MagnetEngineError.bridge("本地磁力服务无端口")
        }
        NSLog("[Magnet] prepare hash=%@ file=%@ size=%lld url=%@",
              link.infoHash, file.fileName, file.size,
              url.absoluteString)
        return MagnetPlayback(url: url, file: file, link: link)
    }

    /// Range 缺片回调：seek 窗口重排 deadline，1 秒节流
    /// 防播放器并发 range 把调度打抖。
    private func want(_ range: ClosedRange<Int64>) {
        lock.lock()
        guard Date().timeIntervalSince(lastSeekAt) > 1,
              var sched = scheduler else {
            lock.unlock(); return
        }
        lastSeekAt = Date()
        sched.seek(byteOffset: range.lowerBound)
        scheduler = sched
        lock.unlock()
        engine.applyDeadlines(sched)
    }

    func progress() -> MagnetProgress { engine.progress() }

    func stop(deleteFiles: Bool = false) {
        lock.lock()
        server?.stop()
        server = nil
        scheduler = nil
        lock.unlock()
        if deleteFiles { engine.stop(deleteFiles: true) }
    }
}
