// swift-tools-version: 6.1
import PackageDescription
let package = Package(
    name: "Probe",
    platforms: [.iOS("17.4")],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/AetherEngine", exact: "7.83.1"),
        .package(url: "https://github.com/kingslay/KSPlayer.git", revision: "08d31506c58b6e566d5648f52e9d0c7e32f6f883"),
        .package(url: "https://github.com/kingslay/FFmpegKit.git", from: "6.1.5")
    ],
    targets: [
        .target(name: "ProbeAether", dependencies: [.product(name: "AetherEngine", package: "AetherEngine")]),
        .target(name: "ProbeKS", dependencies: [
            .product(name: "KSPlayer", package: "KSPlayer"),
            .product(name: "FFmpegKit", package: "FFmpegKit")
        ])
    ]
)
