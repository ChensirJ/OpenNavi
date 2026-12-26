// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenNavi",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CLibPQ", pkgConfig: "libpq", providers: [.brew(["libpq"])]),
        .systemLibrary(name: "CLibMySQL", pkgConfig: "mysqlclient", providers: [.brew(["mysql-client"])]),
        .executableTarget(name: "OpenNavi", dependencies: ["CLibPQ", "CLibMySQL"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "OpenNaviTests", dependencies: ["OpenNavi"])
    ]
)
