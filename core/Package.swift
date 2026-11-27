// swift-tools-version:6.0
import PackageDescription

// TermHarbor 底层核心：启动配置、统一启动请求、会话身份、对话历史。
// 核心库不依赖 AppKit。应用在自己的窗口内嵌 SwiftTerm 终端（Step 2–3 的 Terminal.app 控制已在 v0.1 之后移除，见标签 v0.1）。
let package = Package(
    name: "TermHarborCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TermHarborCore", targets: ["TermHarborCore"]),
        .executable(name: "termharbor-launch", targets: ["termharbor-launch"]),
        .executable(name: "TermHarbor", targets: ["TermHarbor"]),
    ],
    dependencies: [
        // 内嵌终端引擎。版本固定，升级需重新验收。
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.4"),
    ],
    targets: [
        .target(name: "TermHarborCore"),
        // 固定 helper：在终端页中领取一次性票据，chdir 后 exec 用户指定的启动器。
        .executableTarget(name: "termharbor-launch", dependencies: ["TermHarborCore"]),
        // 正式 macOS 应用：AppKit 界面，直接使用 TermHarborCore 的配置、启动管线与会话管理。
        .target(name: "TermHarborApp", dependencies: ["TermHarborCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
                swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "TermHarbor", dependencies: ["TermHarborApp"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "TermHarborCoreTests", dependencies: ["TermHarborCore", "TermHarborApp", "termharbor-launch"]),
    ]
)
