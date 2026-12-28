import CoreGraphics
import CoreML
import CoreVideo
import Foundation

/// Looks through any window in view and flags movement, tinted or not.
///
/// Tinted glass mode does this for one hand-drawn region and takes over the whole
/// camera to do it. This layer runs beside everything else and finds its windows
/// itself, from three places:
///
///  1. The scene model, which knows building windows.
///  2. The upper part of any parked vehicle, where its glass is. The scene model
///     calls all of a car "car", so its windows have to be placed from its box.
///  3. Windows marked by hand, for glass so reflective that nothing recognises it.
///
/// It reads visible light only. No iPhone sensor sees through tint by any other
/// route — see `ThroughGlassAnalyzer`. What can't be separated with certainty is
/// a small reflection moving locally in the glass, so the wording here is
/// "movement in the window", never "someone is inside". Changes that sweep the
/// whole pane, people passing in front, and the camera itself moving are dropped.
final class WindowWatchLayer: ModelBackedLayer, VideoAILayer {
    let id = "window.watch"
    let title = "Window watch"
    let detail = "Finds windows in view, on buildings and parked vehicles, and flags movement behind the glass, tinted or reflective. For one it misses, use the draw button to box it. Works best with the camera held still."
    let group = LayerGroup.vision
    let modality = LayerModality.video
    /// Always usable: vehicles and marked windows need no model. The one-time
    /// download only adds finding building windows.
    let availability = LayerAvailability.available
    let preferredInterval = 2
    let warmAtLaunch = false

    private final class Pane {
        let region: CGRect
        let name: String
        let source: Source
        let analyzer = ThroughGlassAnalyzer()
        var recent: [Bool] = []
        var movingUntil = Date.distantPast
        var points: [CGPoint] = []
        var lastSeen = Date()
        var samples = 0

        init(region: CGRect, name: String, source: Source) {
            self.region = region
            self.name = name
            self.source = source
            analyzer.region = region
            analyzer.noiseFloor = 0.4
        }

        func restart() {
            analyzer.reset()
            recent.removeAll()
            points = []
            samples = 0
            movingUntil = .distantPast
        }
    }

    private enum Source: Equatable {
        case marked, scene, vehicle(Int)
    }

    private struct Candidate {
        let region: CGRect
        let name: String
        let source: Source
    }

    private static let maxPanes = 8
    private static let cellThreshold = 4.5
    private static let minCluster = 4
    /// Analysed frames before a window's "still" picture is trusted.
    private static let learning = 25
    private static let side = 448
    private static let vehicleWords: Set<String> =
        ["car", "truck", "bus", "van"]

    private var panes: [Pane] = []
    private let shake = ThroughGlassAnalyzer()
    private var settledAt = Date.distantPast

    // Scene scan, off the capture queue so a heavy pass never stalls the camera.
    private let scanQueue = DispatchQueue(label: "window.scan", qos: .utility)
    private let lock = NSLock()
    private var scanning = false
    private var found: [CGRect]?
    private var nextScan = Date.distantPast
    private var scaler: PixelScaler?

    init() {
        super.init(modelID: "segmentation.semantic")
        shake.region = CGRect(x: 0, y: 0, width: 1, height: 1)
        shake.sampleStep = 4
    }

    func warm() { ensureModel() }

    func cool() {
        scaler = nil
    }

    func process(_ ctx: FrameContext) throws -> LayerOutput? {
        let now = Date()

        // The whole frame changing means the camera moved or the light did.
        // Either way every window's learned picture is stale.
        if shake.analyze(pixelBuffer: ctx.pixelBuffer) != nil,
           shake.movingCluster(threshold: 4).fraction > 0.2 {
            shake.reset()
            panes.forEach { $0.restart() }
            settledAt = now.addingTimeInterval(1)
            nextScan = settledAt
        }
        if now < settledAt {
            guard !panes.isEmpty else { return nil }
            var out = LayerOutput()
            out.badge = "Hold steady"
            return out
        }

        scanIfDue(ctx, now: now)
        updatePanes(ctx, now: now)
        guard !panes.isEmpty else { return nil }

        // Things in front of the glass, as opposed to seen through it: anyone or
        // anything not wholly inside the window, except the parked vehicle whose
        // own window this is.
        let visible = ctx.tracks.filter { $0.misses == 0 }

        var out = LayerOutput()
        var moving: [String] = []
        for pane in panes {
            guard let reading = pane.analyzer.analyze(pixelBuffer: ctx.pixelBuffer) else {
                out.shapes.append(.box(pane.region, label: "\(pane.name) · too far", tint: .neutral))
                continue
            }
            step(pane, glare: reading.glare, tracks: visible, now: now)
            let isMoving = now < pane.movingUntil
            let state = isMoving ? "movement"
                : pane.samples < WindowWatchLayer.learning ? "getting ready" : "still"
            out.shapes.append(.box(pane.region, label: "\(pane.name) · \(state)",
                                   tint: isMoving ? .alert : .primary))
            if isMoving {
                if !pane.points.isEmpty { out.shapes.append(.points(pane.points, tint: .alert)) }
                moving.append(pane.name)
            }
        }

        let count = panes.count
        out.badge = moving.isEmpty
            ? "\(count) window\(count == 1 ? "" : "s"), still"
            : "Movement in \(moving.count) of \(count)"
        if let first = moving.first {
            out.lines = moving.map { "Movement in \($0)" }
            out.alert = moving.count == 1 ? "Movement in \(first)"
                : "Movement in \(moving.count) windows"
        }
        return out
    }

    // MARK: One window

    private func step(_ pane: Pane, glare: Bool, tracks: [Track], now: Date) {
        pane.samples += 1
        let blockers = tracks.filter { track in
            let box = track.box
            guard box.intersects(pane.region), box.width > 0, box.height > 0 else { return false }
            let overlap = box.intersection(pane.region)
            let insideShare = (overlap.width * overlap.height) / (box.width * box.height)
            // Wholly within the pane: seen through it, so it counts.
            if insideShare > 0.9 { return false }
            if case .vehicle(let owner) = pane.source, owner == track.id { return false }
            // Bare "movement" with no class is what we are looking for.
            return WindowWatchLayer.vehicleWords.contains(track.label.lowercased())
                || track.category == .person || track.category == .animal
        }.map(\.box)

        let cluster = pane.analyzer.movingCluster(threshold: WindowWatchLayer.cellThreshold) { p in
            blockers.contains { $0.contains(p) }
        }
        // Over half the pane at once is light or a reflection, not a thing inside.
        let hit = !glare && cluster.fraction < 0.5
            && cluster.size >= WindowWatchLayer.minCluster
            && pane.samples > WindowWatchLayer.learning
        pane.recent.append(hit)
        if pane.recent.count > 8 { pane.recent.removeFirst() }
        if hit { pane.points = cluster.points }

        if pane.recent.filter({ $0 }).count >= 3 {
            if now >= pane.movingUntil {
                EventLog.action("window.movement", ["window": pane.name, "cells": cluster.size])
            }
            pane.movingUntil = now.addingTimeInterval(1.5)
        }
    }

    // MARK: Which windows

    private func updatePanes(_ ctx: FrameContext, now: Date) {
        lock.lock()
        let scene = found
        found = nil
        lock.unlock()

        var wanted: [Candidate] = Settings.shared.live.windowRegions.enumerated().map {
            Candidate(region: $0.element, name: "marked window \($0.offset + 1)", source: .marked)
        }

        for track in ctx.tracks where track.misses == 0
            && WindowWatchLayer.vehicleWords.contains(track.label.lowercased()) {
            let b = track.box
            let speed = track.velocityPerSecond.map { hypot($0.x, $0.y) } ?? 0
            guard speed < 0.03, b.width > 0.12, now.timeIntervalSince(track.firstSeen) > 2 else { continue }
            let glass = CGRect(x: b.minX + b.width * 0.1, y: b.minY + b.height * 0.5,
                               width: b.width * 0.8, height: b.height * 0.42)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !glass.isNull else { continue }
            wanted.append(Candidate(region: glass, name: "\(track.label.lowercased()) window",
                                    source: .vehicle(track.id)))
        }

        let sceneRects = scene ?? panes.filter { $0.source == .scene }.map(\.region)
        for (i, rect) in sceneRects.enumerated() {
            wanted.append(Candidate(region: rect, name: "window \(i + 1)", source: .scene))
        }

        // Keep the pane already watching a window rather than swapping in one a
        // few pixels off, which would throw away everything it has learned.
        var kept: [Pane] = []
        for c in wanted {
            guard kept.count < WindowWatchLayer.maxPanes else { break }
            if kept.contains(where: { overlap($0.region, c.region) > 0.4 }) { continue }
            let floor: CGFloat = c.source == .marked ? 0.999 : 0.6
            if let same = panes.first(where: { pane in
                pane.source == c.source && overlap(pane.region, c.region) >= floor
                    && !kept.contains { $0 === pane }
            }) {
                same.lastSeen = now
                kept.append(same)
            } else {
                kept.append(Pane(region: c.region, name: c.name, source: c.source))
            }
        }
        // A window missed by one pass, or a car the tracker blinked on, stays.
        for pane in panes where pane.source != .marked
            && kept.count < WindowWatchLayer.maxPanes
            && !kept.contains(where: { $0 === pane || overlap($0.region, pane.region) > 0.2 }) {
            let patience: TimeInterval = pane.source == .scene ? 20 : 3
            if now.timeIntervalSince(pane.lastSeen) < patience { kept.append(pane) }
        }
        panes = kept
    }

    private func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let shared = i.width * i.height
        let total = a.width * a.height + b.width * b.height - shared
        return total > 0 ? shared / total : 0
    }

    // MARK: Finding building windows

    private func scanIfDue(_ ctx: FrameContext, now: Date) {
        guard now >= nextScan else { return }
        nextScan = now.addingTimeInterval(6)
        guard let model = ModelStore.shared.model(modelID) else { return }
        lock.lock()
        let busy = scanning
        if !busy { scanning = true }
        lock.unlock()
        guard !busy else { return }

        let side = WindowWatchLayer.side
        if scaler == nil {
            scaler = PixelScaler(width: side, height: side, format: kCVPixelFormatType_32BGRA)
        }
        guard let input = scaler?.scaled(ctx.pixelBuffer) else {
            lock.lock(); scanning = false; lock.unlock()
            return
        }
        scanQueue.async { [weak self] in
            let rects = WindowWatchLayer.windows(in: input, model: model)
            guard let self else { return }
            self.lock.lock()
            self.scanning = false
            if let rects { self.found = rects }
            self.lock.unlock()
        }
    }

    private static let windowClasses: Set<Int32> = Set(
        SemanticSegmentationLayer.labels.enumerated()
            .filter { $0.element.hasPrefix("window") }
            .map { Int32($0.offset) })

    /// Boxes around each separate patch the scene model calls a window.
    private static func windows(in input: CVPixelBuffer, model: MLModel) -> [CGRect]? {
        guard let provider = try? MLDictionaryFeatureProvider(
                dictionary: ["image": MLFeatureValue(pixelBuffer: input)]),
              let out = try? model.prediction(from: provider),
              let array = out.featureValue(for: "semanticPredictions")?.multiArrayValue
        else { return nil }

        let grid = 56, cell = side / 56
        var isWindow = [Bool](repeating: false, count: grid * grid)
        array.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: Int32.self) else { return }
            for gy in 0..<grid {
                for gx in 0..<grid {
                    var votes = 0
                    for y in stride(from: gy * cell, to: (gy + 1) * cell, by: 2) {
                        for x in stride(from: gx * cell, to: (gx + 1) * cell, by: 2)
                        where windowClasses.contains(base[y * side + x]) { votes += 1 }
                    }
                    isWindow[gy * grid + gx] = votes * 2 >= (cell / 2) * (cell / 2)
                }
            }
        }

        var rects: [CGRect] = []
        for start in 0..<(grid * grid) where isWindow[start] {
            isWindow[start] = false
            var stack = [start], cells = 0
            var minX = grid, maxX = 0, minY = grid, maxY = 0
            while let i = stack.popLast() {
                let x = i % grid, y = i / grid
                cells += 1
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where nx >= 0 && nx < grid && ny >= 0 && ny < grid && isWindow[ny * grid + nx] {
                    isWindow[ny * grid + nx] = false
                    stack.append(ny * grid + nx)
                }
            }
            guard cells >= 6 else { continue }
            let g = CGFloat(grid)
            // The model's rows run top down; the app's coordinates run bottom up.
            rects.append(CGRect(x: CGFloat(minX) / g, y: 1 - CGFloat(maxY + 1) / g,
                                width: CGFloat(maxX - minX + 1) / g,
                                height: CGFloat(maxY - minY + 1) / g))
        }
        return Array(rects.sorted { $0.width * $0.height > $1.width * $1.height }.prefix(6))
    }
}
