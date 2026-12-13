// swift-tools-version: 5.9
import Foundation
import PackageDescription

let frameworkLibraryType: Product.Library.LibraryType? =
    ProcessInfo.processInfo.environment["MAPCONDUCTOR_BUILD_XCFRAMEWORK"] == "1" ? .dynamic : nil
let usingLocalCore = FileManager.default.fileExists(atPath: "../ios-sdk-core/Package.swift")
let coreDependency: Package.Dependency = usingLocalCore
    ? .package(path: "../ios-sdk-core")
    : .package(url: "https://github.com/MapConductor/ios-sdk-core", from: "1.5.0")
// The byte sources (HTTP Range, file) are the PMTiles reader's.
let usingLocalPMTiles = FileManager.default.fileExists(atPath: "../ios-pmtiles/Package.swift")
let pmtilesDependency: Package.Dependency = usingLocalPMTiles
    ? .package(path: "../ios-pmtiles")
    : .package(url: "https://github.com/MapConductor/ios-pmtiles", from: "1.5.0")

let package = Package(
    name: "mapconductor-geopackage",
    platforms: [
        // See ios-sdk-core/Package.swift's comment: "15.0" must not be used here.
        .iOS("15.1"),
    ],
    products: [
        .library(
            name: "MapConductorGeoPackage",
            type: frameworkLibraryType,
            targets: ["MapConductorGeoPackage"]
        ),
    ],
    dependencies: [
        coreDependency,
        pmtilesDependency,
    ],
    targets: [
        .target(
            name: "MapConductorGeoPackage",
            dependencies: [
                .product(name: "MapConductorCore", package: "ios-sdk-core"),
                .product(name: "MapConductorPMTiles", package: "ios-pmtiles"),
            ],
            linkerSettings: [
                // gzip-compressed vector tiles are inflated with zlib.
                .linkedLibrary("z"),
            ]
        ),
        .testTarget(
            name: "MapConductorGeoPackageTests",
            dependencies: ["MapConductorGeoPackage"],
            linkerSettings: [
                // Test fixtures are written with the platform's SQLite, and
                // gzipped with zlib.
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z"),
            ]
        ),
    ]
)
