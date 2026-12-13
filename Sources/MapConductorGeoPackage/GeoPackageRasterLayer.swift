import Combine
import Foundation
import MapConductorCore
import SwiftUI

/**
 Shows a tile table of a GeoPackage (PNG, JPEG or WebP tiles in Web Mercator)
 as a raster layer.

 Works on every map: the file is read here and its tiles are handed to the map
 through the local tile server, like any other raster layer. A remote file is
 read a page at a time with HTTP `Range` requests, so it can be any size; the
 server has to support ranges.

 ```swift
 MapLibreMapView(state: state) {
     GeoPackageRasterLayer(url: "https://example.com/aerial.gpkg")
 }
 ```

 Or, to keep the layer across content rebuilds yourself, hold a
 ``GeoPackageRasterLayerState`` and pass that.

 Tiles in another projection (EPSG:4326, say) are refused through `onError`,
 not drawn in the wrong place. ios-pmtiles' `PMTilesRasterLayer` is the same
 component for PMTiles.
 */
public struct GeoPackageRasterLayer: ViewBasedMapOverlay, Identifiable {
    public let id: String
    private let overlayState: GeoPackageRasterLayerState
    /// What this declaration asked for, applied to the state from the view
    /// rather than while the content is being built.
    private let settings: Settings?
    /// Set when the state belongs to this declaration rather than the app.
    private let sharedKey: String?

    private struct Settings: Equatable {
        let opacity: Double
        let visible: Bool
        let zIndex: Int
    }

    public init(_ state: GeoPackageRasterLayerState) {
        overlayState = state
        settings = nil
        sharedKey = nil
        id = state.rasterLayerState.id
    }

    public init(state: GeoPackageRasterLayerState) {
        self.init(state)
    }

    /**
     - Parameters:
       - url: an `http(s)://` URL, a `file://` URL or a path on the device
       - table: the tile table to show; nil shows the first one in `gpkg_contents`
       - headers: sent with every request for the file
       - tileSize: the tiles' width in pixels; nil uses the table's own `tile_width`
       - attribution: the credit to show; a GeoPackage carries none of its own
       - onError: told when the file cannot be opened or its table cannot be shown
     */
    public init(
        url: String,
        table: String? = nil,
        headers: [String: String] = [:],
        tileSize: Int? = nil,
        opacity: Double = 1.0,
        visible: Bool = true,
        zIndex: Int = 0,
        attribution: String? = nil,
        onError: ((Error) -> Void)? = nil
    ) {
        // The content is rebuilt on every change of the view around it; the
        // file must not be reopened each time. The same arguments find the
        // same state for as long as a layer showing it is on screen.
        let key = SharedStates.key(url: url, table: table, headers: headers, tileSize: tileSize, attribution: attribution)
        let state = SharedStates.state(for: key) {
            GeoPackageRasterLayerState(
                url: url,
                table: table,
                headers: headers,
                tileSize: tileSize,
                opacity: opacity,
                visible: visible,
                zIndex: zIndex,
                attribution: attribution
            )
        }
        state.onError = onError
        overlayState = state
        settings = Settings(opacity: opacity, visible: visible, zIndex: zIndex)
        sharedKey = key
        id = state.rasterLayerState.id
    }

    public var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                if let sharedKey { SharedStates.retain(sharedKey) }
                apply()
            }
            .onDisappear {
                if let sharedKey { SharedStates.release(sharedKey) }
            }
            .onChange(of: settings) { _ in apply() }
            .id(sharedKey ?? id)
    }

    private func apply() {
        guard let settings else { return }
        overlayState.opacity = settings.opacity
        overlayState.visible = settings.visible
        overlayState.zIndex = settings.zIndex
    }

    public func append(to content: inout MapViewContent) {
        content.rasterLayers.append(RasterLayer(state: overlayState.rasterLayerState))
    }
}

/**
 A GeoPackage tile table on a map: opens it off the main thread, serves its
 tiles through the local tile server, and shows them as a raster layer whose
 zoom range comes from the table.
 */
public final class GeoPackageRasterLayerState: ObservableObject {
    public let url: String
    public let table: String?
    public let headers: [String: String]

    /// The tile table once it is open.
    @Published public private(set) var pyramid: GeoPackageTilePyramid?
    /// Why the file could not be opened, if it could not.
    @Published public private(set) var error: Error?

    public var onError: ((Error) -> Void)?

    public var opacity: Double {
        didSet { rasterLayerState.opacity = min(1.0, max(0.0, opacity)) }
    }

    public var visible: Bool {
        didSet { rasterLayerState.visible = visible && pyramid != nil }
    }

    public var zIndex: Int {
        didSet { rasterLayerState.zIndex = zIndex }
    }

    let rasterLayerState: RasterLayerState

    private let routeId = "geopackage-\(UUID().uuidString)"
    private let tileServer: LocalTileServer
    private let lock = NSLock()
    private var geoPackage: GeoPackage?
    private var closed = false

    public init(
        url: String,
        table: String? = nil,
        headers: [String: String] = [:],
        tileSize: Int? = nil,
        opacity: Double = 1.0,
        visible: Bool = true,
        zIndex: Int = 0,
        attribution: String? = nil,
        onError: ((Error) -> Void)? = nil
    ) {
        self.url = url
        self.table = table
        self.headers = headers
        self.opacity = opacity
        self.visible = visible
        self.zIndex = zIndex
        self.onError = onError
        let server = TileServerRegistry.get()
        tileServer = server
        let placeholderSize = tileSize ?? RasterLayerSource.defaultTileSize
        // Hidden until the file says what it holds.
        rasterLayerState = RasterLayerState(
            source: .urlTemplate(
                template: server.urlTemplate(routeId: routeId, tileSize: placeholderSize),
                tileSize: placeholderSize,
                scheme: .XYZ
            ),
            opacity: min(1.0, max(0.0, opacity)),
            visible: false,
            zIndex: zIndex,
            id: routeId
        )
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try Opened.open(url: url, headers: headers, table: table, tileSize: tileSize, attribution: attribution)
            }
            DispatchQueue.main.async {
                guard let self else {
                    if case .success(let opened) = result { opened.geoPackage.close() }
                    return
                }
                self.finish(result)
            }
        }
    }

    deinit {
        close()
    }

    private func finish(_ result: Result<Opened, Error>) {
        switch result {
        case .failure(let failure):
            error = failure
            onError?(failure)
        case .success(let opened):
            lock.lock()
            if closed {
                lock.unlock()
                opened.geoPackage.close()
                return
            }
            geoPackage = opened.geoPackage
            lock.unlock()
            tileServer.register(routeId: routeId, provider: opened.provider)
            let pyramid = opened.provider.pyramid
            rasterLayerState.source = .urlTemplate(
                template: tileServer.urlTemplate(routeId: routeId, tileSize: opened.tileSize),
                tileSize: opened.tileSize,
                minZoom: pyramid.minZoom,
                maxZoom: pyramid.maxZoom,
                attributionRules: opened.attribution.map { [AttributionRule(attribution: $0)] } ?? [],
                scheme: .XYZ
            )
            self.pyramid = pyramid
            rasterLayerState.visible = visible
        }
    }

    /// Stops serving the file and closes it. The layer shows nothing after.
    public func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        let opened = geoPackage
        geoPackage = nil
        lock.unlock()
        tileServer.unregister(routeId: routeId)
        opened?.close()
    }
}

/// A tile table opened for a raster layer, with what the layer needs to know about it.
private struct Opened {
    let geoPackage: GeoPackage
    let provider: GeoPackageTileProvider
    let tileSize: Int
    let attribution: String?

    static func open(
        url: String,
        headers: [String: String],
        table: String?,
        tileSize: Int?,
        attribution: String?
    ) throws -> Opened {
        let geoPackage = try GeoPackage.open(url, headers: headers)
        do {
            let pyramid = try geoPackage.tilePyramid(table)
            return Opened(
                geoPackage: geoPackage,
                provider: try GeoPackageTileProvider(pyramid: pyramid),
                tileSize: tileSize ?? pyramid.tileSize,
                attribution: attribution
            )
        } catch {
            geoPackage.close()
            throw error
        }
    }
}

/// The states ``GeoPackageRasterLayer/init(url:table:headers:tileSize:opacity:visible:zIndex:attribution:onError:)``
/// shares between rebuilds of the same declaration.
private enum SharedStates {
    private static let lock = NSLock()
    private static var states: [String: (state: GeoPackageRasterLayerState, users: Int)] = [:]

    static func key(url: String, table: String?, headers: [String: String], tileSize: Int?, attribution: String?) -> String {
        let headerText = headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        return "\(url)|\(table ?? "-")|\(headerText)|\(tileSize.map(String.init) ?? "-")|\(attribution ?? "-")"
    }

    static func state(for key: String, make: () -> GeoPackageRasterLayerState) -> GeoPackageRasterLayerState {
        lock.lock()
        defer { lock.unlock() }
        if let existing = states[key] { return existing.state }
        let created = make()
        states[key] = (created, 0)
        return created
    }

    static func retain(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        states[key]?.users += 1
    }

    /// The last layer showing it went: the file is closed and forgotten.
    static func release(_ key: String) {
        lock.lock()
        guard var entry = states[key] else {
            lock.unlock()
            return
        }
        entry.users -= 1
        if entry.users > 0 {
            states[key] = entry
            lock.unlock()
            return
        }
        states.removeValue(forKey: key)
        lock.unlock()
        entry.state.close()
    }
}
