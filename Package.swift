// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PhotoSorter",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PhotoSorter", targets: ["PhotoSorter"]),
        // Sorting, metadata and geocoding logic, shared with PhotoSearch.
        .library(name: "PhotoSorterCore", targets: ["PhotoSorterCore"]),
    ],
    targets: [
        .target(
            name: "PhotoSorterCore",
            path: "Sources/PhotoSorterCore"
        ),
        .executableTarget(
            name: "PhotoSorter",
            dependencies: ["PhotoSorterCore"],
            path: "Sources/PhotoSorter"
        ),
    ]
)
