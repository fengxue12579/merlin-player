import Foundation
import CommonCrypto

/// Hamo $file / $http.download 本地文件缓存（红果本地解密通道）。
/// 按模块隔离目录，扩展名白名单，单次 base64 ≤4MiB，LRU 上限 2GB。
enum HamoFile {
    static let allowedExt: Set<String> = ["m4a", "aac", "mp3", "flac", "wav", "mp4", "m4v", "mov"]
    static let maxBytes = 4 * 1024 * 1024
    static let lruLimit: Int64 = 2 * 1024 * 1024 * 1024

    static func sha256(_ s: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = s.withCString { CC_SHA256($0, CC_LONG(strlen($0)), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func dir(moduleId: String, version: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
            .appendingPathComponent(sha256("\(moduleId)|\(version)"))
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // owner 标记：目录名是 id|version 哈希不可逆，删模块时靠它扫出全部版本目录（P0-11）
        let owner = base.appendingPathComponent("owner.txt")
        if !FileManager.default.fileExists(atPath: owner.path) {
            try? moduleId.write(to: owner, atomically: true, encoding: .utf8)
        }
        return base
    }

    static func fileURL(moduleId: String, version: String, key: String, ext: String) -> URL? {
        let e = ext.lowercased()
        guard allowedExt.contains(e) else { return nil }
        return dir(moduleId: moduleId, version: version)
            .appendingPathComponent(sha256(key) + "." + e)
    }

    static func cachedURL(moduleId: String, version: String, key: String, ext: String) -> String? {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext),
              FileManager.default.fileExists(atPath: u.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u.absoluteString
    }

    static func save(moduleId: String, version: String, key: String, ext: String, data: Data) -> String? {
        guard data.count <= maxBytes,
              let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return nil }
        let tmp = u.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: u.path) {
                try FileManager.default.removeItem(at: u)
            }
            try FileManager.default.moveItem(at: tmp, to: u)
        } catch { return nil }
        pruneLRU()
        return u.absoluteString
    }

    static func read(moduleId: String, version: String, key: String, ext: String) -> Data? {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return nil }
        return try? Data(contentsOf: u)
    }

    /// P0-11 删模块清文件：当前版本目录直删 + owner 标记扫全部版本目录。
    /// 标记上线前建的旧版本目录无标记，只能清当前版本（已知边界）。
    static func purge(moduleId: String, version: String) {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
        try? fm.removeItem(at: base.appendingPathComponent(sha256("\(moduleId)|\(version)")))
        guard let dirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        else { return }
        for d in dirs {
            let owner = d.appendingPathComponent("owner.txt")
            if let text = try? String(contentsOf: owner, encoding: .utf8),
               text == moduleId {
                try? fm.removeItem(at: d)
            }
        }
    }

    static func remove(moduleId: String, version: String, key: String, ext: String) {
        guard let u = fileURL(moduleId: moduleId, version: version, key: key, ext: ext) else { return }
        try? FileManager.default.removeItem(at: u)
    }

    private static var cacheBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
    }
    /// 分项清理用（P1-7）：占用统计与整清
    static func usageBytes() -> Int64 {
        guard let en = FileManager.default.enumerator(at: cacheBase,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += Int64(v?.fileSize ?? 0) }
        }
        return total
    }
    static func clearAll() {
        try? FileManager.default.removeItem(at: cacheBase)
    }

    static func pruneLRU() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HamoFileCache")
        guard let en = FileManager.default.enumerator(at: base,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) else { return }
        var files: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard v?.isRegularFile == true else { continue }
            let size = Int64(v?.fileSize ?? 0)
            total += size
            files.append((u, size, v?.contentModificationDate ?? .distantPast))
        }
        guard total > lruLimit else { return }
        for f in files.sorted(by: { $0.2 < $1.2 }) {
            if total <= lruLimit { break }
            try? FileManager.default.removeItem(at: f.0)
            total -= f.1
        }
    }
}
