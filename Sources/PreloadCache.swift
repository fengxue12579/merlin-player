import Foundation

// 已下线：只下不读、烧流量抢带宽。仅保留 clearAll 清理旧版本残留缓存。
enum PreloadCache {
    static func clearAll() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("preload", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }
}
