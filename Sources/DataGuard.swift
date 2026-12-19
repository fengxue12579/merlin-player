import Foundation
import os

/// P0-6 数据文件双槽备份存储。
///
/// 形态：主文件（如 modules.json）+ 备份文件（modules.json.bak，上一版好数据）。
/// - 新格式带 schema version 的信封 {schemaVersion, savedAt, payload}；
///   旧格式（裸数组，schema v0）可直接读，下次保存自动升级为信封。
/// - 高于本版支持的 schemaVersion 视为不可读（防降级覆盖新数据），不猜不改。
/// - 加载只读：主文件损坏时用备份恢复到内存，绝不在加载阶段覆盖/删除任何文件；
///   双槽都坏时由调用方进入恢复模式（暂停保存），原文件原样保留。
/// - 保存：编码后先回读校验 → 写临时文件并 fsync → 主文件好则轮换进备份槽、
///   主文件坏则先隔离留档（*.corrupt-<时间>-<随机>，保留原字节）且不动备份槽 →
///   原子替换主文件 → 落盘后回读校验。任一步失败抛错且不破坏现有好数据，
///   调用方必须把失败变成可见状态（日志 + Published 错误），禁止 try? 吞掉。
enum DataGuard {
    /// 当前信封 schema 版本。改 payload 结构时递增并在此处加迁移分支。
    static let currentSchemaVersion = 1
    static let logger = Logger(subsystem: "MerlinPlayer", category: "DataGuard")
}

enum DataGuardError: LocalizedError {
    case emptyFile(String)
    case unsupportedSchema(found: Int, supported: Int)
    case unrecognizedFormat(String)
    case refusedEmptyOverwrite(String)
    case verifyFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyFile(let name):
            return "\(name) 是空文件"
        case .unsupportedSchema(let found, let supported):
            return "数据 schemaVersion \(found) 高于本版支持的 \(supported)（可能由更新版本写入），拒绝覆盖"
        case .unrecognizedFormat(let name):
            return "\(name) 格式无法识别（既非带 schema 的信封，也非旧版裸数组）"
        case .refusedEmptyOverwrite(let name):
            return "拒绝用空数据覆盖已有的 \(name)（防解码失败后误清空落盘）"
        case .verifyFailed(let name):
            return "\(name) 写入后回读校验失败，磁盘保留上一版备份"
        }
    }
}

final class GuardedFileStore<Payload: Codable & Collection> {
    let name: String
    let primaryURL: URL
    let backupURL: URL

    private struct Envelope: Codable {
        var schemaVersion: Int
        var savedAt: Date
        var payload: Payload
    }
    private struct SchemaProbe: Decodable {
        var schemaVersion: Int?
    }

    enum LoadResult {
        /// 主文件完好。
        case loaded(Payload)
        /// 主文件缺失/损坏，已用备份槽上一版恢复到内存；磁盘文件未动。
        case recoveredFromBackup(Payload, primaryError: String)
        /// 双槽都不存在（干净安装或尚未迁移），调用方可走旧格式迁移。
        case empty
        /// 双槽都不可读（或主坏且无备份）。原文件保留，调用方须暂停保存防覆盖。
        case corrupt(primaryError: String, backupError: String?)
    }

    init(name: String, fileName: String) {
        self.name = name
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.primaryURL = docs.appendingPathComponent(fileName)
        self.backupURL = docs.appendingPathComponent(fileName + ".bak")
    }

    init(name: String, primaryURL: URL) {
        self.name = name
        self.primaryURL = primaryURL
        self.backupURL = primaryURL.appendingPathExtension("bak")
    }

    // MARK: - 解码（信封 v1 / 旧裸数组 v0）

    private func decode(_ data: Data) throws -> Payload {
        guard !data.isEmpty else { throw DataGuardError.emptyFile(name) }
        let decoder = JSONDecoder()
        // 顶层带 schemaVersion 的一律按信封严判：版本不对/载荷坏都不回退旧格式猜测
        if let probe = try? decoder.decode(SchemaProbe.self, from: data),
           let version = probe.schemaVersion {
            guard version >= 1 else { throw DataGuardError.unrecognizedFormat(name) }
            guard version <= DataGuard.currentSchemaVersion else {
                throw DataGuardError.unsupportedSchema(found: version,
                                                       supported: DataGuard.currentSchemaVersion)
            }
            return try decoder.decode(Envelope.self, from: data).payload
        }
        // 旧格式：裸数组（modules.json / UserDefaults 里的 history 都是此形态）
        return try decoder.decode(Payload.self, from: data)
    }

    private func decodeFile(_ url: URL) throws -> Payload {
        try decode(Data(contentsOf: url))
    }

    private func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - 加载（只读，永不写盘）

    func load() -> LoadResult {
        let fm = FileManager.default
        let hasPrimary = fm.fileExists(atPath: primaryURL.path)
        let hasBackup = fm.fileExists(atPath: backupURL.path)
        if !hasPrimary && !hasBackup { return .empty }

        var primaryError = "主文件缺失"
        if hasPrimary {
            do {
                return .loaded(try decodeFile(primaryURL))
            } catch {
                primaryError = error.localizedDescription
                DataGuard.logger.error("\(self.name, privacy: .public) 主文件解码失败：\(primaryError, privacy: .public)")
            }
        }
        if hasBackup {
            do {
                let payload = try decodeFile(backupURL)
                DataGuard.logger.error("\(self.name, privacy: .public) 已用备份槽恢复上一版（\(payload.count) 条），损坏主文件保留未覆盖")
                return .recoveredFromBackup(payload, primaryError: primaryError)
            } catch {
                let backupError = error.localizedDescription
                DataGuard.logger.error("\(self.name, privacy: .public) 备份槽也解码失败：\(backupError, privacy: .public)，双槽原文件保留")
                return .corrupt(primaryError: primaryError, backupError: backupError)
            }
        }
        return .corrupt(primaryError: primaryError, backupError: nil)
    }

    // MARK: - 保存（双槽轮换 + 损坏隔离 + 回读校验，失败抛错）

    /// - Parameter allowEmptyOverwrite: 仅显式删除到空（如删最后一个模块、
    ///   用户确认放弃损坏数据）时传 true；其余路径空数据拒绝覆盖已有文件。
    func save(_ payload: Payload, allowEmptyOverwrite: Bool = false) throws {
        let fm = FileManager.default
        if payload.isEmpty, !allowEmptyOverwrite,
           fileExists(primaryURL) || fileExists(backupURL) {
            throw DataGuardError.refusedEmptyOverwrite(name)
        }

        let envelope = Envelope(schemaVersion: DataGuard.currentSchemaVersion,
                                savedAt: Date(), payload: payload)
        let data = try JSONEncoder().encode(envelope)
        // 落盘前回读校验：编码产物自己都解不回来就别碰磁盘上的好数据
        let roundTrip = try decode(data)
        guard roundTrip.count == payload.count else {
            throw DataGuardError.verifyFailed(name)
        }

        let dir = primaryURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(primaryURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempURL) }
        try writeAndSync(data, to: tempURL)

        if fileExists(primaryURL) {
            if (try? decodeFile(primaryURL)) != nil {
                // 主文件是好数据：轮换进备份槽（上一版），再替换主文件
                try rotatePrimaryToBackup()
            } else {
                // 主文件已损坏：先隔离留档保留原字节，备份槽（上一版好数据）不动
                let quarantined = try quarantineCopy(of: primaryURL)
                DataGuard.logger.error("\(self.name, privacy: .public) 保存时隔离损坏主文件至 \(quarantined, privacy: .public)，备份槽保留上一版")
            }
        }
        try atomicReplace(destination: primaryURL, with: tempURL)

        // 落盘后回读校验：写坏了也只坏主文件，备份槽仍是上一版，下次加载可恢复
        let onDisk = try decodeFile(primaryURL)
        guard onDisk.count == payload.count else {
            throw DataGuardError.verifyFailed(name)
        }
    }

    /// 显式恢复：把不可读的槽位改名隔离（保留原字节、不删除），
    /// 之后调用方解除保存暂停并写入当前内存数据。好槽位不动。
    /// 返回被隔离的文件名清单。
    @discardableResult
    func quarantineCorruptFiles() throws -> [String] {
        var moved: [String] = []
        for url in [primaryURL, backupURL] where fileExists(url) {
            if (try? decodeFile(url)) == nil {
                let dest = quarantineURL(for: url)
                try FileManager.default.moveItem(at: url, to: dest)
                moved.append(dest.lastPathComponent)
                DataGuard.logger.error("\(self.name, privacy: .public) 用户确认恢复，损坏文件隔离至 \(dest.lastPathComponent, privacy: .public)")
            }
        }
        return moved
    }

    // MARK: - 内部文件操作

    private func writeAndSync(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

    private func atomicReplace(destination: URL, with tempURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destination)
        }
    }

    private func rotatePrimaryToBackup() throws {
        let fm = FileManager.default
        // 备份槽若已损坏，先隔离留档再被轮换覆盖，不静默销毁原字节
        if fileExists(backupURL), (try? decodeFile(backupURL)) == nil {
            let quarantined = try quarantineCopy(of: backupURL)
            DataGuard.logger.error("\(self.name, privacy: .public) 轮换前隔离损坏备份至 \(quarantined, privacy: .public)")
        }
        let data = try Data(contentsOf: primaryURL)
        let dir = primaryURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(backupURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempURL) }
        try writeAndSync(data, to: tempURL)
        try atomicReplace(destination: backupURL, with: tempURL)
    }

    private func quarantineURL(for url: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let suffix = UUID().uuidString.prefix(8)
        return url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp)-\(suffix)")
    }

    private func quarantineCopy(of url: URL) throws -> String {
        let dest = quarantineURL(for: url)
        try FileManager.default.copyItem(at: url, to: dest)
        return dest.lastPathComponent
    }
}
