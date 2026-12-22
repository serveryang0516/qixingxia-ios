// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QiXingXia",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "QXCore", targets: ["QXCore"])
    ],
    targets: [
        // 平台无关业务核心：网络协议、签名、解析、蓝牙帧、坐标换算。
        // 这一层只依赖 Foundation，可以在 Linux 上直接 swift build 验证。
        .target(name: "QXCore", path: "Sources/QXCore"),
        .testTarget(name: "QXCoreTests", dependencies: ["QXCore"], path: "Tests/QXCoreTests")
    ]
)
