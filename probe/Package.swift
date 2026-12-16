// swift-tools-version: 6.1
import PackageDescription
let package = Package(
    name: "Probe",
    platforms: [.iOS("17.4")],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/AetherEngine", exact: "7.83.1")
    ],
    targets: [
        .target(name: "Probe", dependencies: [.product(name: "AetherEngine", package: "AetherEngine")])
    ]
)
