
import Foundation

enum PreloadCache {
    static var dir: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("preload", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func enforceCap() {
        let capMB = UserDefaults.standard.integer(forKey: "packetMB") == 0 ? 64
            : UserDefaults.standard.integer(forKey: "packetMB")
        let cap = Int64(capMB) * 1024 * 1024
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var entries: [(URL, Int64, Date)] = files.compactMap {
            let v = try? $0.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ($0, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        while total > cap, let first = entries.first {
            try? fm.removeItem(at: first.0)
            total -= first.1
            entries.removeFirst()
        }
    }
    static func clearAll() {
        try? FileManager.default.removeItem(at: dir)
    }
    static func download(urlString: String, headers: [String: String]) {
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        let dest = dir.appendingPathComponent(abs(urlString.hashValue).description + ".tmp")
        URLSession.shared.downloadTask(with: req) { tmp, _, _ in
            guard let tmp else { return }
            try? FileManager.default.moveItem(at: tmp, to: dest)
            enforceCap()
        }.resume()
    }
}
