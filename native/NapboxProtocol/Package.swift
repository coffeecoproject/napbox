// swift-tools-version: 6.2
// napboxd 本地 socket 的协议定义和同步客户端。单独成包、不带任何依赖：
// 别的 Swift 调用方（Kodops）只引用它，不用跟着解析 napbox 起环境用的那些依赖。
import PackageDescription

let package = Package(
    name: "NapboxProtocol",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "NapboxProtocol", targets: ["NapboxProtocol"]),
    ],
    targets: [
        .target(name: "NapboxProtocol"),
    ]
)
