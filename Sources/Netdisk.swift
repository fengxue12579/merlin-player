
import SwiftUI
import WebKit

struct NetdiskView: View {
    @AppStorage("cookie.quark") private var quark = ""
    @AppStorage("cookie.baidu") private var baidu = ""
    @AppStorage("cookie.pan115") private var pan115 = ""
    @State private var loginTarget: (name: String, url: String, key: String)?
    @State private var pasteHint = ""
    // 粘贴校验：无登录标志不保存（清空允许），防游客 Cookie 注入模块
    private func pasteBinding(_ value: Binding<String>, key: String) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { v in
            if v.isEmpty || Self.hasLoginMark(key: key, cookie: v) {
                value.wrappedValue = v
                pasteHint = ""
            } else {
                pasteHint = "粘贴的 Cookie 无登录标志，未保存（请粘贴登录后的完整 Cookie）"
            }
        })
    }

    var body: some View {
        Form {
            Section("夸克网盘") {
                statusRow(quark, key: "cookie.quark")
                Button("网页登录") { loginTarget = ("夸克", "https://pan.quark.cn/", "cookie.quark") }
                TextField("粘贴 Cookie", text: pasteBinding($quark, key: "cookie.quark"), axis: .vertical).lineLimit(2...4)
            }
            Section("百度网盘") {
                statusRow(baidu, key: "cookie.baidu")
                Button("网页登录") { loginTarget = ("百度", "https://pan.baidu.com/", "cookie.baidu") }
                TextField("粘贴 Cookie", text: pasteBinding($baidu, key: "cookie.baidu"), axis: .vertical).lineLimit(2...4)
            }
            Section("115 网盘") {
                statusRow(pan115, key: "cookie.pan115")
                Button("网页登录") { loginTarget = ("115", "https://115.com/", "cookie.pan115") }
                TextField("粘贴 Cookie", text: pasteBinding($pan115, key: "cookie.pan115"), axis: .vertical).lineLimit(2...4)
            }
        }
        .overlay(alignment: .bottom) {
            if !pasteHint.isEmpty {
                Text(pasteHint).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.orange, in: Capsule()).padding(.bottom, 24)
            }
        }
        .navigationTitle("网盘账号")
        .sheet(item: Binding(get: { loginTarget.map { LoginItem(name: $0.name, url: $0.url, key: $0.key) } },
                             set: { if $0 == nil { loginTarget = nil } })) { item in
            NavigationStack {
                CookieLoginView(urlString: item.url, storageKey: item.key)
                    .navigationTitle("\(item.name)登录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { loginTarget = nil }
                        }
                    }
            }
        }
    }

    // 登录标志 Cookie：没有这些就是游客态，不能算已登录
    static func hasLoginMark(key: String, cookie: String) -> Bool {
        // 标志须带非空值（BDUSS= 空值/子串冒充不算）
        func hasValue(_ name: String) -> Bool {
            for part in cookie.split(separator: ";") {
                let kv = part.trimmingCharacters(in: .whitespaces)
                    .split(separator: "=", maxSplits: 1)
                if kv.count == 2, String(kv[0]) == name, !kv[1].isEmpty { return true }
            }
            return false
        }
        switch key {
        case "cookie.quark": return hasValue("__puus") || hasValue("_UP_A4A_11_")
        case "cookie.baidu": return hasValue("BDUSS")
        case "cookie.pan115": return hasValue("UID") && hasValue("SEID")
        default: return !cookie.isEmpty
        }
    }
    private func statusRow(_ cookie: String, key: String = "") -> some View {
        let logged = Self.hasLoginMark(key: key, cookie: cookie)
        return HStack {
            Text(cookie.isEmpty ? "未登录" : (logged ? "已登录" : "Cookie 无登录标志（游客态）"))
            Spacer()
            if logged {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else if !cookie.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }
}

struct LoginItem: Identifiable {
    let name: String; let url: String; let key: String
    var id: String { key }
}

struct CookieLoginView: UIViewRepresentable {
    let urlString: String
    let storageKey: String

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(storageKey: storageKey) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let storageKey: String
        init(storageKey: String) { self.storageKey = storageKey }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                guard let host = webView.url?.host else { return }
                let domain = host.split(separator: ".").suffix(2).joined(separator: ".")
                let mine = cookies.filter { $0.domain.contains(domain) }
                guard !mine.isEmpty else { return }
                let str = mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                // 只在出现登录标志时保存，旧版任意页面加载完就存游客 Cookie 假登录
                guard NetdiskView.hasLoginMark(key: self.storageKey, cookie: str) else { return }
                UserDefaults.standard.set(str, forKey: self.storageKey)
            }
        }
    }
}
