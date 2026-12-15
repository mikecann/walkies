import SwiftUI

/// A What's new page's picture: the treasure map (the map book cover's art) with a little
/// scene drawn over it that plays when the page comes up, then the tile-clear sparkle burst
/// from its marker. Everything's drawn in a 340 by 130 box, scaled to fit.
struct WhatsNewArtView: View {
    let art: WhatsNewPage.Art
    let seed: UInt64
    /// Seconds before the scene starts: longer when the sheet's still sliding up.
    let delayS: Double
    let isAnimated: Bool

    @State private var startedAt = Date()
    @State private var isSettled = false

    /// Room round the picture for the sparks to fly into.
    private static let burstRoom: CGFloat = 120

    var body: some View {
        TimelineView(.animation(paused: !isAnimated || isSettled)) { timeline in
            // Seconds into the scene; past the end when there's nothing to play.
            let elapsed = isAnimated && !isSettled ? timeline.date.timeIntervalSince(startedAt) - delayS : .infinity
            Canvas { context, size in
                let scale = size.width / WhatsNewScene.width
                context.scaleBy(x: scale, y: scale)
                WhatsNewScene.draw(art, in: &context, elapsed: elapsed)
            }
            .aspectRatio(WhatsNewScene.width / WhatsNewScene.height, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 21.5, style: .continuous)
                    .stroke(.white, lineWidth: 3)
                    .padding(-1.5)
            }
            .shadow(color: Color(red: 0.4, green: 0.22, blue: 0.075).opacity(0.16), radius: 6, y: 4)
            .overlay {
                Canvas { context, size in
                    let room = Self.burstRoom
                    let scale = (size.width - 2 * room) / WhatsNewScene.width
                    for (i, spark) in WhatsNewScene.listSparks(for: art).enumerated() {
                        let t = elapsed - spark.atS
                        guard t >= 0, t < TileClearSparkles.lifeS else { continue }
                        let origin = CGPoint(x: spark.point.x * scale + room, y: spark.point.y * scale + room)
                        TileClearSparkles.draw(in: &context, at: origin, t: t, seed: seed &* 31 &+ UInt64(i))
                    }
                }
                .padding(-Self.burstRoom)
                .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
        .task {
            guard isAnimated else { return }
            try? await Task.sleep(for: .seconds(delayS + 2))
            isSettled = true
        }
    }
}

/// The scenes, drawn the way the approved prototype draws them (in its 340 by 130 SVG
/// units), with its timings: a trail draws in 0.52 s, a marker pops 0.42 s in, tiles pop
/// left to right and row by row, clouds slide 75 units off the trail.
enum WhatsNewScene {
    static let width: CGFloat = 340
    static let height: CGFloat = 130

    /// Where a burst goes off, and when (seconds into the scene).
    struct Spark {
        var point: CGPoint
        var atS: Double
    }

    // MARK: Where things are

    private static let mapMarker = Marker(image: "icon-map", centre: CGPoint(x: 263.5, y: 59.1), width: 71.4, degrees: 10)
    private static let spyglass = Marker(image: "progress-spyglass", centre: CGPoint(x: 170, y: 64.5), width: 95.2, degrees: -7)
    private static let shoe = Marker(image: "icon-walk", centre: CGPoint(x: 253.3, y: 46.9), width: 78.2, degrees: -16)
    private static let bulb = Marker(image: "icon-idea", centre: CGPoint(x: 255, y: 50.4), width: 74.8, degrees: -8)
    /// The two phones: where each sits, and how far it's turned.
    private static let phones: [(centre: CGPoint, degrees: Double)] = [(CGPoint(x: 89, y: 65), -8), (CGPoint(x: 251, y: 65), 8)]
    private static let markerPopS = 0.42
    private static let sparkS = 0.5

    static func listSparks(for art: WhatsNewPage.Art) -> [Spark] {
        switch art {
        case .trailToMap: [Spark(point: mapMarker.centre, atS: sparkS)]
        case .hexGrid: [Spark(point: spyglass.centre, atS: sparkS)]
        case .cloudsClearing: [Spark(point: shoe.centre, atS: sparkS)]
        case .request: [Spark(point: bulb.centre, atS: sparkS)]
        case .twoPhones:
            phones.enumerated().map { i, phone in
                Spark(point: CGPoint(x: 0.5, y: -8).applying(phoneTransform(phone)), atS: tickPopS(i) + 0.1)
            }
        }
    }

    static func draw(_ art: WhatsNewPage.Art, in context: inout GraphicsContext, elapsed: Double) {
        // The map book cover's treasure map, filling the width, a little below the middle.
        let side = width
        context.draw(Image("progress-cover-map"), in: CGRect(x: 0, y: (height - side) * 0.56, width: side, height: side))
        switch art {
        case .trailToMap: drawTrailToMap(in: &context, elapsed: elapsed)
        case .hexGrid: drawHexGrid(in: &context, elapsed: elapsed)
        case .cloudsClearing: drawCloudsClearing(in: &context, elapsed: elapsed)
        case .twoPhones: drawTwoPhones(in: &context, elapsed: elapsed)
        case .request: drawRequest(in: &context, elapsed: elapsed)
        }
    }

    // MARK: Scenes

    private static func drawTrailToMap(in context: inout GraphicsContext, elapsed: Double) {
        var trail = Path()
        trail.move(to: CGPoint(x: -8, y: 102))
        trail.addCurve(to: CGPoint(x: 104, y: 29), control1: CGPoint(x: 62, y: 119), control2: CGPoint(x: 47, y: 22))
        trail.addCurve(to: CGPoint(x: 217, y: 86), control1: CGPoint(x: 161, y: 36), control2: CGPoint(x: 145, y: 124))
        trail.addQuadCurve(to: CGPoint(x: 264, y: 55), control: CGPoint(x: 243, y: 71))
        drawTrail(trail, in: &context, elapsed: elapsed)
        let dot = Path(ellipseIn: CGRect(x: 97, y: 22, width: 14, height: 14))
        context.fill(dot, with: .color(Colours.dot))
        context.stroke(dot, with: .color(.white), lineWidth: 3)
        mapMarker.draw(in: &context, pop: progress(elapsed, from: markerPopS, for: 0.32))
    }

    private static func drawHexGrid(in context: inout GraphicsContext, elapsed: Double) {
        var hex = Path()
        hex.addLines([CGPoint(x: 0, y: -24), CGPoint(x: 21, y: -12), CGPoint(x: 21, y: 12),
                      CGPoint(x: 0, y: 24), CGPoint(x: -21, y: 12), CGPoint(x: -21, y: -12)])
        hex.closeSubpath()
        // The tiles you've walked are the light ones.
        let walked: Set<Int> = [12, 20, 21, 28, 29]
        for i in 0..<45 {
            let row = i / 9, column = i % 9
            let shown = easeOut(progress(elapsed, from: 0.024 * Double(column) + 0.03 * Double(row), for: 0.23))
            guard shown > 0 else { continue }
            var tile = context
            tile.opacity = 0.7 * shown
            tile.translateBy(x: CGFloat(column * 42 + (row % 2) * 21), y: CGFloat(row * 36))
            tile.scaleBy(x: 0.6 + 0.4 * shown, y: 0.6 + 0.4 * shown)
            tile.fill(hex, with: .color(walked.contains(i) ? Colours.walkedTile : Colours.tile))
            tile.stroke(hex, with: .color(Colours.tileEdge), lineWidth: 1.4)
        }
        spyglass.draw(in: &context, pop: progress(elapsed, from: markerPopS, for: 0.32))
    }

    private static func drawCloudsClearing(in context: inout GraphicsContext, elapsed: Double) {
        var cloud = Path()
        cloud.move(to: CGPoint(x: -54, y: 14))
        cloud.addQuadCurve(to: CGPoint(x: -51, y: -19), control: CGPoint(x: -79, y: -2))
        cloud.addQuadCurve(to: CGPoint(x: -19, y: -39), control: CGPoint(x: -45, y: -47))
        cloud.addQuadCurve(to: CGPoint(x: 29, y: -39), control: CGPoint(x: 6, y: -76))
        cloud.addQuadCurve(to: CGPoint(x: 58, y: -14), control: CGPoint(x: 55, y: -48))
        cloud.addQuadCurve(to: CGPoint(x: 44, y: 17), control: CGPoint(x: 90, y: 14))
        cloud.closeSubpath()
        // Each starts over the trail and slides off it, the first to the left, the second right.
        let away = 1 - easeOut(progress(elapsed, from: 0, for: 0.53))
        let puffs: [(centre: CGPoint, scale: CGFloat)] = [(CGPoint(x: 57, y: 46), 1), (CGPoint(x: 306, y: 130), 1.25)]
        for (i, place) in puffs.enumerated() {
            var puff = context
            puff.translateBy(x: (i == 0 ? 75 : -75) * away + place.centre.x, y: place.centre.y)
            puff.scaleBy(x: place.scale, y: place.scale)
            puff.fill(cloud, with: .color(Colours.cloud))
            puff.stroke(cloud, with: .color(Colours.cloudEdge), lineWidth: 3)
        }
        var trail = Path()
        trail.move(to: CGPoint(x: -8, y: 112))
        trail.addQuadCurve(to: CGPoint(x: 106, y: 82), control: CGPoint(x: 53, y: 61))
        trail.addQuadCurve(to: CGPoint(x: 193, y: 60), control: CGPoint(x: 159, y: 103))
        trail.addQuadCurve(to: CGPoint(x: 248, y: 47), control: CGPoint(x: 227, y: 17))
        drawTrail(trail, in: &context, elapsed: elapsed)
        shoe.draw(in: &context, pop: progress(elapsed, from: markerPopS, for: 0.32))
    }

    private static func drawTwoPhones(in context: inout GraphicsContext, elapsed: Double) {
        drawPhone(0, in: &context, elapsed: elapsed)
        var trail = Path()
        trail.move(to: CGPoint(x: 130, y: 70))
        trail.addQuadCurve(to: CGPoint(x: 210, y: 70), control: CGPoint(x: 170, y: 19))
        drawTrail(trail, in: &context, elapsed: elapsed)
        drawPhone(1, in: &context, elapsed: elapsed)
    }

    private static func drawRequest(in context: inout GraphicsContext, elapsed: Double) {
        var trail = Path()
        trail.move(to: CGPoint(x: -8, y: 104))
        trail.addCurve(to: CGPoint(x: 122, y: 52), control1: CGPoint(x: 46, y: 124), control2: CGPoint(x: 66, y: 44))
        trail.addCurve(to: CGPoint(x: 236, y: 74), control1: CGPoint(x: 178, y: 60), control2: CGPoint(x: 196, y: 108))
        drawTrail(trail, in: &context, elapsed: elapsed)
        bulb.draw(in: &context, pop: progress(elapsed, from: markerPopS, for: 0.32))
    }

    // MARK: Pieces

    /// Each phone's pin goes, then its tick pops, the second a little after the first.
    private static func pinGoesS(_ phone: Int) -> Double { 0.05 + Double(phone) * 0.37 }
    private static func tickPopS(_ phone: Int) -> Double { 0.16 + Double(phone) * 0.37 }

    private static func phoneTransform(_ phone: (centre: CGPoint, degrees: Double)) -> CGAffineTransform {
        CGAffineTransform(translationX: phone.centre.x, y: phone.centre.y).rotated(by: phone.degrees * .pi / 180)
    }

    private static func drawPhone(_ index: Int, in context: inout GraphicsContext, elapsed: Double) {
        var phone = context
        phone.concatenate(phoneTransform(phones[index]))
        phone.fill(Path(roundedRect: CGRect(x: -30, y: -50, width: 60, height: 100), cornerRadius: 11), with: .color(Colours.phone))
        phone.fill(Path(roundedRect: CGRect(x: -26, y: -46, width: 52, height: 92), cornerRadius: 8), with: .color(Colours.screen))
        phone.fill(Path(roundedRect: CGRect(x: -10, y: -44, width: 20, height: 5), cornerRadius: 3), with: .color(Colours.phone))
        var lines = Path()
        lines.move(to: CGPoint(x: -16, y: 22)); lines.addLine(to: CGPoint(x: 16, y: 22))
        lines.move(to: CGPoint(x: -16, y: 32)); lines.addLine(to: CGPoint(x: 6, y: 32))
        phone.stroke(lines, with: .color(Colours.screenLines), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        // The place's pin, there until it's deleted.
        let pinLeft = 1 - progress(elapsed, from: pinGoesS(index), for: 0.175)
        if pinLeft > 0 {
            var pin = phone
            pin.opacity = pinLeft
            var shape = Path()
            shape.move(to: CGPoint(x: 0, y: 12))
            shape.addQuadCurve(to: CGPoint(x: 0, y: -27), control: CGPoint(x: -30, y: -26))
            shape.addQuadCurve(to: CGPoint(x: 0, y: 12), control: CGPoint(x: 30, y: -26))
            pin.fill(shape, with: .color(Colours.pin))
            pin.fill(Path(ellipseIn: CGRect(x: -5, y: -18, width: 10, height: 10)), with: .color(.white))
        }
        let tick = pop(progress(elapsed, from: tickPopS(index), for: 0.32))
        if tick.opacity > 0 {
            var mark = phone
            mark.opacity = tick.opacity
            mark.translateBy(x: 0.5, y: -8)
            mark.scaleBy(x: tick.scale, y: tick.scale)
            var shape = Path()
            shape.move(to: CGPoint(x: -12.5, y: 1))
            shape.addLine(to: CGPoint(x: -3.5, y: 9))
            shape.addLine(to: CGPoint(x: 12.5, y: -9))
            mark.stroke(shape, with: .color(Colours.tick), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
        }
    }

    /// A trail drawing itself from its start.
    private static func drawTrail(_ trail: Path, in context: inout GraphicsContext, elapsed: Double) {
        let drawn = easeInOut(progress(elapsed, from: 0, for: 0.52))
        guard drawn > 0 else { return }
        context.stroke(trail.trimmedPath(from: 0, to: drawn), with: .color(Colours.trail),
                       style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
    }

    /// One of Walkies' illustrated icons, tilted, with a soft shadow, popping in.
    private struct Marker {
        var image: String
        var centre: CGPoint
        var width: CGFloat
        var degrees: Double

        func draw(in context: inout GraphicsContext, pop progress: Double) {
            let shown = WhatsNewScene.pop(progress)
            guard shown.opacity > 0 else { return }
            var layer = context
            layer.opacity = shown.opacity
            layer.translateBy(x: centre.x, y: centre.y)
            layer.rotate(by: .degrees(degrees))
            layer.scaleBy(x: shown.scale, y: shown.scale)
            layer.addFilter(.shadow(color: WhatsNewScene.Colours.markerShadow, radius: 2, x: 0, y: 3.5))
            layer.draw(Image(image), in: CGRect(x: -width / 2, y: -width / 2, width: width, height: width))
        }
    }

    // MARK: Timing

    /// How far through (0 to 1) something that starts at `start` and lasts `duration` is.
    private static func progress(_ elapsed: Double, from start: Double, for duration: Double) -> Double {
        min(1, max(0, (elapsed - start) / duration))
    }

    private static func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }

    private static func easeInOut(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// A pop: from small and clear, a little too big, then settling at full size.
    private static func pop(_ x: Double) -> (scale: Double, opacity: Double) {
        if x <= 0 { return (0.2, 0) }
        if x >= 1 { return (1, 1) }
        if x < 0.68 { return (0.2 + 0.94 * easeOut(x / 0.68), x / 0.68) }
        return (1.14 - 0.14 * easeInOut((x - 0.68) / 0.32), 1)
    }

    private enum Colours {
        static let trail = Color(red: 0.667, green: 0.275, blue: 0.165)
        static let dot = Color(red: 0.659, green: 0.298, blue: 0.173)
        static let tileEdge = Color(red: 0.459, green: 0.255, blue: 0.11)
        static let walkedTile = Color(red: 1, green: 0.945, blue: 0.745)
        static let tile = Color(red: 0.937, green: 0.682, blue: 0.282).opacity(0.2)
        static let cloud = Color(red: 1, green: 0.988, blue: 0.949)
        static let cloudEdge = Color(red: 0.957, green: 0.902, blue: 0.784)
        static let phone = Color(red: 0.341, green: 0.224, blue: 0.137)
        static let screen = Color(red: 1, green: 0.965, blue: 0.875)
        static let screenLines = Color(red: 0.8, green: 0.722, blue: 0.6)
        static let pin = Color(red: 0.796, green: 0.341, blue: 0.22)
        static let tick = Color(red: 0.133, green: 0.471, blue: 0.392)
        static let markerShadow = Color(red: 0.416, green: 0.267, blue: 0.012).opacity(0.39)
    }
}
