import Foundation
import MapKit
import Testing
@testable import Walkies

@MainActor
@Suite("Walk video satellite loading", .timeLimit(.minutes(1)))
struct WalkVideoSnapshotTests {
    @Test("A missing callback cannot hold up the other maps, even if cancellation delivers a late result")
    func releaseMissingMap() async {
        var cancellations = 0
        var lateResult: (@MainActor (Int?) -> Void)?
        let started = ContinuousClock.now
        let value = await WalkVideoSnapshot.waitForMap(timeout: .milliseconds(25)) { complete in
            lateResult = complete
        } cancel: {
            cancellations += 1
            lateResult?(42)
        }
        #expect(value == nil)
        #expect(cancellations == 1)
        #expect(started.duration(to: .now) < .seconds(3))
        lateResult?(43)
    }

    @Test("Cancel stops a pending request immediately, even when MapKit stays silent")
    func cancelPendingMap() async {
        var cancellations = 0
        let (started, signal) = AsyncStream<Void>.makeStream()
        let request = Task {
            await WalkVideoSnapshot.waitForMap(timeout: .seconds(15)) { (_: @escaping @MainActor (Int?) -> Void) in
                signal.yield(())
            } cancel: {
                cancellations += 1
            }
        }
        for await _ in started { break }
        let cancelled = ContinuousClock.now
        request.cancel()
        let value = await request.value
        #expect(value == nil)
        #expect(cancellations == 1)
        #expect(cancelled.duration(to: .now) < .seconds(3))
    }

    @Test("Use the first callback immediately, including a failed lookup", arguments: [42, nil] as [Int?])
    func useFirstResult(result: Int?) async {
        let value = await WalkVideoSnapshot.waitForMap(timeout: .seconds(15)) { complete in
            complete(result)
            complete(43)
        } cancel: {
            Issue.record("Cancelled a finished request")
        }
        #expect(value == result)
    }

    @Test("Cancelling a real MapKit snapshot never waits for MapKit to call back")
    func boundRealSnapshot() async {
        let options = MKMapSnapshotter.Options()
        options.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .flat)
        options.size = CGSize(width: 540, height: 960)
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: -33.6322, longitude: 115.3942),
            span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.012)
        )
        let started = ContinuousClock.now
        _ = await WalkVideoSnapshot.fetchSnapshot(options: options, timeout: .milliseconds(25)) { _ in true }
        #expect(started.duration(to: .now) < .seconds(5))
    }
}
