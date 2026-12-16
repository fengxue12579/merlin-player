
import Foundation
import SwiftUI

struct DanmakuItem: Identifiable {
    let id = UUID()
    let time: Double
    let text: String
    let color: Color
}

enum DanmakuLoader {
    static func load(urlString: String) async -> [DanmakuItem] {
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return [] }
        let text = String(data: data, encoding: .utf8) ?? ""
        var items: [DanmakuItem] = []
        // Bilibili XML: <d p="time,mode,size,color,...">text</d>
        let pattern = #"<d p="([\d.]+),\d+,\d+,(\d+)[^"]*">([^<]+)</d>"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let t = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let c = Int(ns.substring(with: m.range(at: 2))) ?? 16777215
                let txt = ns.substring(with: m.range(at: 3))
                items.append(DanmakuItem(time: t, text: txt,
                    color: Color(red: Double((c >> 16) & 255) / 255,
                                 green: Double((c >> 8) & 255) / 255,
                                 blue: Double(c & 255) / 255)))
            }
        }
        if items.isEmpty, let obj = try? JSONSerialization.jsonObject(with: data) {
            // danmu_api: {"danmuku":[[time,mode,color,uid,text],...]}；也认 comments/data/顶层数组、对象数组
            var rows: [Any] = []
            if let d = obj as? [String: Any] {
                for k in ["danmuku", "comments", "data", "list"] {
                    if let a = d[k] as? [Any] { rows = a; break }
                }
            } else if let a = obj as? [Any] { rows = a }
            for row in rows {
                if let a = row as? [Any], a.count >= 5,
                   let t = (a[0] as? NSNumber)?.doubleValue, let txt = a[4] as? String {
                    let c = (a[2] as? NSNumber)?.intValue ?? 16777215
                    items.append(DanmakuItem(time: t, text: txt,
                        color: Color(red: Double((c >> 16) & 255) / 255,
                                     green: Double((c >> 8) & 255) / 255,
                                     blue: Double(c & 255) / 255)))
                } else if let o = row as? [String: Any] {
                    let t = (o["time"] as? NSNumber)?.doubleValue ?? (o["p"] as? NSNumber)?.doubleValue
                    let txt = (o["text"] as? String) ?? (o["m"] as? String) ?? (o["content"] as? String)
                    if let t, let txt { items.append(DanmakuItem(time: t, text: txt, color: .white)) }
                }
            }
        }
        return items.sorted { $0.time < $1.time }
    }
}

struct DanmakuOverlay: View {
    let items: [DanmakuItem]
    let currentTime: Int
    var fontSize: Double = 15
    var opacity: Double = 1
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(items.filter { currentTime >= Int($0.time) && currentTime < Int($0.time) + 8 }.prefix(30)) { item in
                    let progress = (Double(currentTime) - item.time) / 8
                    Text(item.text)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(item.color.opacity(opacity))
                        .shadow(color: .black, radius: 1, x: 1, y: 1)
                        .offset(x: geo.size.width * (1 - progress) - 100,
                                y: CGFloat(abs(item.text.hashValue) % 6) * 24 + 8)
                }
            }
        }
        .allowsHitTesting(false)
    }
}
