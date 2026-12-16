
import SwiftUI
import WebKit

struct NetdiskView: View {
    @AppStorage("cookie.quark") private var quark = ""
    @AppStorage("cookie.baidu") private var baidu = ""
    @AppStorage("cookie.pan115") private var pan115 = ""
    @State private var loginTarget: (name: String, url: String, key: String)?

    var body: some View {
        Form {
            Section("夸克网盘") {
                statusRow(quark)
                Button("网页登录") { loginTarget = ("夸克", "https://pan.quark.cn/", "cookie.quark") }
                TextField("粘贴 Cookie", text: $quark, axis: .vertical).lineLimit(2...4)
            }
            Section("百度网盘") {
                statusRow(baidu)
                Button("网页登录") { loginTarget = ("百度", "https://pan.baidu.com/", "cookie.baidu") }
                TextField("粘贴 Cookie", text: $baidu, axis: .vertical).lineLimit(2...4)
            }
            Section("115 网盘") {
                statusRow(pan115)
                Button("网页登录") { loginTarget = ("115", "https://115.com/", "cookie.pan115") }
                TextField("粘贴 Cookie", text: $pan115, axis: .vertical).lineLimit(2...4)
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

    private func statusRow(_ cookie: String) -> some View {
        HStack {
            Text(cookie.isEmpty ? "未登录" : "已保存 Cookie")
            Spacer()
            if !cookie.isEmpty {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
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
                UserDefaults.standard.set(str, forKey: self.storageKey)
            }
        }
    }
}
