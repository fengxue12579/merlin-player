import Foundation

// 已下线：只下不读、烧流量抢带宽。仅保留 clearAll 清理旧版本残留缓存。
enum PreloadCache {
    static func usageBytes() -> Int64 {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("preload", isDirectory: true)
        guard let files = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in files {
            total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }
    static func clearAll() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("preload", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }
}
