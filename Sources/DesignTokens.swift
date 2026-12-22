import SwiftUI

// 设计令牌单源（2026-12-22 用户令并入 1.2.4）：本文件与
// RexOverlay.swift 同口径，由 project.yml 编入 MerlinPlayer/
// AetherKit/FSKit 三 target。主色/三方来源色/圆角/间距/动效
// 只在此定义一处；Theme/RexChromeTheme/AetherTheme/FSTheme
// 均为引用本令牌的薄别名，禁止再写第二份同值定义（gate G117
// 断言旧紫值清零+三 target 接线）。三方区分：模块蓝、
// Emby 绿、猫源橙；主色 accent 取模块蓝，去 AI 味紫。
enum MerlinDesignTokens {
    static let accent = Color(red: 0.10, green: 0.45, blue: 0.95)
    static let accentSoft = Color(red: 0.10, green: 0.45, blue: 0.95).opacity(0.12)
    static let module = Color(red: 0.10, green: 0.45, blue: 0.95)
    static let emby = Color(red: 0.15, green: 0.70, blue: 0.40)
    static let cat = Color(red: 0.95, green: 0.50, blue: 0.15)
    static let live = Color(red: 1, green: 0.23, blue: 0.19)
    // 渐变只许来源卡图标容器一处品牌识别，选中态/按钮/控制层纯色
    static let moduleGradient = LinearGradient(
        colors: [Color(red: 0.10, green: 0.45, blue: 0.95),
                 Color(red: 0.05, green: 0.65, blue: 0.90)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    static let embyGradient = LinearGradient(
        colors: [Color(red: 0.20, green: 0.75, blue: 0.45),
                 Color(red: 0.10, green: 0.60, blue: 0.35)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    static let catGradient = LinearGradient(
        colors: [Color(red: 0.98, green: 0.55, blue: 0.20),
                 Color(red: 0.92, green: 0.38, blue: 0.15)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    // 圆角四档：8 小标签 / 12 按钮·海报 / 16 面板·浮层 / 20 大卡片
    enum Radius { static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 20 }
    // 间距档：4/8/12/16/24，页面边距 16，分区间距 24
    enum Space { static let xs: CGFloat = 4; static let s: CGFloat = 8; static let m: CGFloat = 12; static let l: CGFloat = 16; static let xl: CGFloat = 24 }
    // 动效：fast 0.16 / base spring / drawer 0.28 + 语义档
    enum Motion {
        static let fast = Animation.easeOut(duration: 0.16)
        static let base = Animation.spring(response: 0.34, dampingFraction: 0.86)
        static let drawer = Animation.easeOut(duration: 0.28)
        static let scroll = Animation.easeOut(duration: 0.3)
        static let detailEnter = Animation.easeOut(duration: 0.32)
        static let hero = Animation.easeOut(duration: 0.45)
        static let shimmer = Animation.linear(duration: 1.2)
            .repeatForever(autoreverses: false)
    }
}
