import MapKit
import Metal
import Testing
@testable import Walkies

/// The prototype's shader has to agree with `CloudScene`, or the clouds would sit in the
/// wrong place and the walked tiles wouldn't line up with their holes.
@MainActor
struct GPUCloudsTests {
    @Test func theShaderDrawsTheCloudsWhereTheBakeDoes() throws {
        let field = CloudFixtures.clearingField().after
        for (zoom, tilt) in [(0.2, 0.0), (0.2, 40.0), (1.0, 40.0)] {
            var camera = TestCamera().zoomed(zoom).tipped(tilt)
            camera.centre = field.clearings[0].centre
            let bounds = CGRect(origin: .zero, size: camera.size)
            let gpu = try #require(GPUClouds())
            let picture = try #require(gpu.picture(
                GPUClouds.Scene(field: field, key: "a", theme: "clouds.classic", projection: camera.projection, size: camera.size, clock: 1000),
                scale: 1
            ))
            let scene = CloudScene(field: field, projection: camera.projection, bounds: bounds, clock: 1000)
            let baked = try #require(CloudBakery.render(bounds, scale: 1) { scene.drawClouds(in: $0, sprites: CloudSprites.sprites(for: "clouds.classic")) })

            let w = picture.width, h = picture.height
            var drawn = [UInt8](repeating: 0, count: w * h * 4)
            picture.getBytes(&drawn, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            var expected = [UInt8](repeating: 0, count: w * h * 4)
            expected.withUnsafeMutableBytes { raw in
                let c = CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )
                c?.draw(baked, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var total = 0, big = 0, count = 0, solid = 0
            for y in stride(from: 0, to: h, by: 4) {
                for x in stride(from: 0, to: w, by: 4) {
                    let i = (y * w + x) * 4 + 3
                    let d = abs(Int(drawn[i]) - Int(expected[i]))
                    total += d
                    if d > 64 { big += 1 }
                    if expected[i] > 200 { solid += 1 }
                    count += 1
                }
            }
            #expect(solid > count / 20, "zoom \(zoom) tilt \(tilt): should have plenty of cloud, has \(solid) of \(count)")
            #expect(Double(total) / Double(count) < 12, "zoom \(zoom) tilt \(tilt): differs by \(Double(total) / Double(count)) of 255 on average")
            #expect(Double(big) / Double(count) < 0.03, "zoom \(zoom) tilt \(tilt): \(big) of \(count) spots are far off")
        }
    }

    @Test func worldCloudsLeaveClearedWalkedHolesTransparent() throws {
        let gpu = try #require(GPUClouds())
        let hex = HexGrid.world.hex(containing: Coordinate(lat: 37.7656, lon: -122.4320))
        let centre = WorldCloudLayout.centre(of: hex)
        var camera = TestCamera().zoomed(0.6)
        camera.centre = centre
        let world = GPUClouds.Scene.World(
            rings: [],
            walked: WorldCloudLayout.buckets([hex]),
            walkedHexes: [hex],
            revision: 1
        )
        let picture = try #require(gpu.picture(
            GPUClouds.Scene(field: CloudField(), key: "empty", theme: "clouds.classic", projection: camera.projection, size: camera.size, clock: 1000, world: world),
            scale: 1
        ))
        let w = picture.width, h = picture.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        picture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // Centre of the walked hole must stay clear so the walk path isn't buried under dark cloud shadows.
        let midAlpha = bytes[((h / 2) * w + (w / 2)) * 4 + 3]
        #expect(midAlpha == 0, "walked world hole centre should be transparent, got alpha \(midAlpha)")
        // Well outside the walked hole, the world cloud blanket should still be opaque.
        let edgeAlpha = bytes[(10 * w + 10) * 4 + 3]
        #expect(edgeAlpha > 200, "unwalked world clouds should be opaque, got alpha \(edgeAlpha)")
    }

    @Test func honeycombShowsWorldGridOutsideSavedPlaces() throws {
        let gpu = try #require(GPUClouds())
        let walkedHex = HexGrid.world.hex(containing: Coordinate(lat: 37.7656, lon: -122.4320))
        let centre = WorldCloudLayout.centre(of: walkedHex)
        var camera = TestCamera().zoomed(0.6)
        camera.centre = centre
        let world = GPUClouds.Scene.World(
            rings: [],
            walked: WorldCloudLayout.buckets([walkedHex]),
            walkedHexes: [walkedHex],
            revision: 1
        )
        let withoutGrid = try #require(gpu.picture(
            GPUClouds.Scene(field: CloudField(), key: "empty", theme: "clouds.classic", projection: camera.projection, size: camera.size, clock: 1000, world: world),
            scale: 1
        ))
        let withGrid = try #require(gpu.picture(
            GPUClouds.Scene(
                field: CloudField(), key: "empty", theme: "clouds.classic", projection: camera.projection, size: camera.size, clock: 1000,
                world: world, honeycomb: GPUClouds.Scene.Honeycomb(opacity: 1, walkTiles: [], walkKey: 1)
            ),
            scale: 1
        ))
        let w = withGrid.width, h = withGrid.height
        var plain = [UInt8](repeating: 0, count: w * h * 4)
        var gridded = [UInt8](repeating: 0, count: w * h * 4)
        withoutGrid.getBytes(&plain, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        withGrid.getBytes(&gridded, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // Walked hole gets green honeycomb fill; unwalked clouds get slate-blue hex outlines.
        let midIdx = ((h / 2) * w + (w / 2)) * 4
        #expect(gridded[midIdx + 3] > 40, "walked world hex should show green fill in honeycomb")
        #expect(gridded[midIdx + 1] > gridded[midIdx + 2], "walked world hex fill should be greenish")
        var diffPixels = 0
        for i in stride(from: 0, to: plain.count, by: 4) where plain[i + 3] > 200 {
            if abs(Int(gridded[i]) - Int(plain[i])) + abs(Int(gridded[i + 1]) - Int(plain[i + 1])) + abs(Int(gridded[i + 2]) - Int(plain[i + 2])) > 20 {
                diffPixels += 1
            }
        }
        #expect(diffPixels > 200, "world honeycomb should draw visible grid lines over unwalked clouds, got \(diffPixels) changed pixels")
    }

    @Test func worldHoneycombAppearsAfterSmallZoomAcrossCutoff() throws {
        let gpu = try #require(GPUClouds())
        let hex = HexGrid.world.hex(containing: Coordinate(lat: 37.7656, lon: -122.4320))
        let centre = WorldCloudLayout.centre(of: hex)
        let world = GPUClouds.Scene.World(rings: [], walked: WorldCloudLayout.buckets([hex]), walkedHexes: [hex], revision: 1)
        let honeycomb = GPUClouds.Scene.Honeycomb(opacity: 1, walkTiles: [], walkKey: 1)
        // Find a zoom just below the cutoff, render once, then zoom just above it on the same GPUClouds instance.
        var far = TestCamera().zoomed(0.05)
        far.centre = centre
        let farDiam = WorldCloudLayout.hexSize * 2 * far.projection.centreScale
        let justBelow = 0.05 * (WorldCloudLayout.minHoneycombDiameter * 0.98 / farDiam)
        let justAbove = 0.05 * (WorldCloudLayout.minHoneycombDiameter * 1.05 / farDiam)
        var camBelow = TestCamera().zoomed(justBelow); camBelow.centre = centre
        var camAbove = TestCamera().zoomed(justAbove); camAbove.centre = centre
        _ = try #require(gpu.picture(
            GPUClouds.Scene(field: CloudField(), key: "empty", theme: "clouds.classic", projection: camBelow.projection, size: camBelow.size, clock: 1000, world: world, honeycomb: honeycomb),
            scale: 1
        ))
        let plain = try #require(gpu.picture(
            GPUClouds.Scene(field: CloudField(), key: "empty", theme: "clouds.classic", projection: camAbove.projection, size: camAbove.size, clock: 1000, world: world),
            scale: 1
        ))
        let gridded = try #require(gpu.picture(
            GPUClouds.Scene(field: CloudField(), key: "empty", theme: "clouds.classic", projection: camAbove.projection, size: camAbove.size, clock: 1000, world: world, honeycomb: honeycomb),
            scale: 1
        ))
        let w = gridded.width, h = gridded.height
        var a = [UInt8](repeating: 0, count: w * h * 4), b = [UInt8](repeating: 0, count: w * h * 4)
        plain.getBytes(&a, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        gridded.getBytes(&b, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        var diffs = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            if abs(Int(a[i]) - Int(b[i])) + abs(Int(a[i + 1]) - Int(b[i + 1])) + abs(Int(a[i + 2]) - Int(b[i + 2])) > 20 { diffs += 1 }
        }
        #expect(diffs > 200, "zooming just past minHoneycombDiameter must not reuse an empty cached world honeycomb")
    }
}
