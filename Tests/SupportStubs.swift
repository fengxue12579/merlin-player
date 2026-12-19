import Foundation
import SwiftUI

// MARK: - 测试专用桩（只进 MerlinPlayerTests target，绝不进 App）
//
// 纯逻辑单测采用「logic test」形态：把依赖闭包干净的源码文件直接编进
// 测试 bundle，不设 TEST_HOST、不依赖 MerlinPlayer App target。原因：
// App 依赖的 RemuxKit（ffmpeg-work/out-ios 为真机 arm64 静态库）、
// FSPlayer（postBuildScript 只拷 ios-arm64 slice）、NodeMobile 均无
// 已验证的模拟器 slice，宿主式单测在 CI 模拟器上大概率链接失败。
//
// Danmaku.swift / ModuleStore.swift 本体是纯逻辑为主，但各拖一个外部符号：
//   - Danmaku.swift 的面板 View 引用 Theme.accent / Theme.Radius.m（定义在 App.swift）
//   - ModuleStore.swift 的 probeModule 引用 JSModuleHost / JSError（定义在 JSModuleHost.swift）
// 下面是满足编译的最小桩。纯逻辑用例不会调用 meta()；若生产代码在
// 这两个文件里新增外部引用，测试 target 会编译失败——这是有意的门禁信号，
// 修法是给桩补一行或把新逻辑抽到无依赖文件，不要把 App.swift 拖进测试 target。

enum Theme {
    static let accent = Color(red: 0.45, green: 0.35, blue: 0.95)
    enum Radius { static let m: CGFloat = 12 }
}

enum JSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

struct JSModuleHost {
    init(module: JSModule) {}
    func meta() async throws -> (id: String, name: String, version: String, icon: String?,
                                  configSchemaJSON: String?, capabilities: [String]?,
                                  envPaths: [String]?, readme: String?) {
        throw JSError.message("测试桩：纯逻辑单测不执行 JS 模块")
    }
}
