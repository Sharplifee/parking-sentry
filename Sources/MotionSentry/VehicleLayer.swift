import Foundation
import CoreVideo
import CoreGraphics

/// Watches vehicles and says it in plain words: a colour, what kind it is, and
/// whether it is parked or moving — "blue truck · parked", and a heads-up the
/// moment that blue truck starts to move.
///
/// This is the automatic version of the old draw-a-box-on-one-window idea: it
/// applies itself to every vehicle in frame, with no region to set up.
///
/// What it does NOT do yet: make and model ("Toyota Tacoma"). That needs a
/// dedicated make/model classifier — a separate download, and unreliable at a
/// distance even at its best — so it is left out honestly rather than faked.
/// Colour, kind, and the parked/moving state are read on-device every frame from
/// the frame and the tracker, at no model cost.
final class VehicleLayer: DerivedAILayer {
    let id = "vehicle.watch"
    let title = "Vehicle watch"
    let detail = "Names each vehicle by colour and kind (blue truck, white car) and flags when a parked one starts moving or a moving one parks. Make and model aren't read yet — that needs a separate model."
    let group = LayerGroup.vision
    let modality = LayerModality.derived
    let availability = LayerAvailability.available

    private static let vehicleWords: Set<String> =
        ["car", "truck", "bus", "motorcycle", "motorbike", "van"]

    private struct State {
        var colour: String
        var kind: String
        var parked: Bool
        var enteredState: Date       // when the current parked/moving state began
        var contrarySince: Date?     // when the opposite observation started, if any
        var announced: Bool
    }
    private var states: [Int: State] = [:]

    /// Normalised units per second below which a vehicle counts as still.
    private let stillSpeed: CGFloat = 0.03
    /// How long a contrary observation must hold before the state flips, so a
    /// twitch of the box isn't reported as "moving".
    private let settle: TimeInterval = 2.0

    func process(_ ctx: FrameContext) -> LayerOutput? {
        let vehicles = ctx.tracks.filter {
            $0.misses == 0 && VehicleLayer.vehicleWords.contains($0.label.lowercased())
        }
        let live = Set(vehicles.map(\.id))
        states = states.filter { live.contains($0.key) }
        guard !vehicles.isEmpty else { return nil }

        CVPixelBufferLockBaseAddress(ctx.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(ctx.pixelBuffer, .readOnly) }

        let now = Date()
        var out = LayerOutput()
        var parkedCount = 0, movingCount = 0

        for track in vehicles {
            let speed = track.velocityPerSecond.map { hypot($0.x, $0.y) } ?? 0
            let movingNow = speed > stillSpeed
            let kind = track.label.lowercased() == "motorcycle" ? "motorbike" : track.label.lowercased()
            let colour = dominantColour(in: track.box, ctx: ctx)
                ?? states[track.id]?.colour ?? ""
            let name = colour.isEmpty ? kind : "\(colour) \(kind)"

            var st = states[track.id] ?? State(colour: colour, kind: kind,
                                               parked: !movingNow, enteredState: now,
                                               contrarySince: nil, announced: false)
            if !colour.isEmpty { st.colour = colour }
            st.kind = kind

            // `movingNow == st.parked` means the live observation contradicts the
            // stored state (moving while stored-parked, or still while stored-moving).
            if movingNow == st.parked {
                if st.contrarySince == nil { st.contrarySince = now }
                if now.timeIntervalSince(st.contrarySince!) >= settle {
                    st.parked.toggle()
                    st.enteredState = now
                    st.contrarySince = nil
                    st.announced = true
                    if st.parked {
                        out.lines.append("\(name) parked")
                    } else {
                        out.lines.append("\(name) is moving")
                        out.alert = "\(name) is moving"   // the heads-up that matters
                    }
                }
            } else {
                st.contrarySince = nil
                // First settled report for a vehicle seen steadily from the start.
                if !st.announced, now.timeIntervalSince(st.enteredState) >= settle {
                    st.announced = true
                    out.lines.append(st.parked ? "\(name) parked" : "\(name) moving")
                }
            }

            if st.parked { parkedCount += 1 } else { movingCount += 1 }
            out.shapes.append(.box(track.box,
                                   label: "\(name) · \(st.parked ? "parked" : "moving")",
                                   tint: .vehicle))
            states[track.id] = st
        }

        if parkedCount + movingCount > 0 {
            out.badge = "\(parkedCount) parked · \(movingCount) moving"
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - Colour (the YUV method the Colours layer uses)

    private func dominantColour(in box: CGRect, ctx: FrameContext) -> String? {
        let pb = ctx.pixelBuffer
        guard CVPixelBufferGetPlaneCount(pb) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
        let yBPR = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cW = CVPixelBufferGetWidthOfPlane(pb, 1)
        let cH = CVPixelBufferGetHeightOfPlane(pb, 1)
        let cBPR = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let y = yBase.assumingMemoryBound(to: UInt8.self)
        let c = cBase.assumingMemoryBound(to: UInt8.self)

        let inset = box.insetBy(dx: box.width * 0.25, dy: box.height * 0.25)
        let x0 = max(0, Int(inset.minX * CGFloat(yW)))
        let x1 = min(yW - 1, Int(inset.maxX * CGFloat(yW)))
        let ry0 = max(0, Int((1 - inset.maxY) * CGFloat(yH)))
        let ry1 = min(yH - 1, Int((1 - inset.minY) * CGFloat(yH)))
        guard x1 > x0 + 2, ry1 > ry0 + 2 else { return nil }

        var lumaSum = 0, n = 0, cbSum = 0, crSum = 0, cn = 0
        let stepX = max(1, (x1 - x0) / 12), stepY = max(1, (ry1 - ry0) / 12)
        var row = ry0
        while row <= ry1 {
            var col = x0
            while col <= x1 {
                lumaSum += Int(y[row * yBPR + col]); n += 1
                let cx = min(cW - 1, col / 2), cy = min(cH - 1, row / 2)
                let o = cy * cBPR + cx * 2
                cbSum += Int(c[o]); crSum += Int(c[o + 1]); cn += 1
                col += stepX
            }
            row += stepY
        }
        guard n > 0, cn > 0 else { return nil }
        let luma = Double(lumaSum) / Double(n)
        let cb = Double(cbSum) / Double(cn) - 128
        let cr = Double(crSum) / Double(cn) - 128
        let chroma = sqrt(cb * cb + cr * cr)
        if chroma < 14 {
            if luma > 190 { return "white" }
            if luma < 55 { return "black" }
            return luma > 120 ? "silver" : "grey"
        }
        var hue = atan2(cr, cb) * 180 / .pi
        if hue < 0 { hue += 360 }
        let muted = chroma < 70
        switch hue {
        case 21..<80:   return luma > 150 ? "pink" : "purple"
        case 80..<124:  return "red"
        case 124..<155: return (luma < 110 && muted) ? "brown" : "orange"
        case 155..<201: return "yellow"
        case 201..<260: return "green"
        case 260..<320: return "teal"
        default:        return (luma < 70 && muted) ? "navy" : "blue"
        }
    }
}
