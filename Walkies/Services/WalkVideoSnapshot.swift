import Foundation
import MapKit

@MainActor
enum WalkVideoSnapshot {
    static func fetchSnapshot<Value: Sendable>(
        options: MKMapSnapshotter.Options,
        timeout: Duration,
        transform: @escaping @MainActor (MKMapSnapshotter.Snapshot) -> Value?
    ) async -> Value? {
        let snapshotter = MKMapSnapshotter(options: options)
        return await waitForMap(timeout: timeout, start: { complete in
            snapshotter.start { snapshot, _ in
                complete(snapshot.flatMap(transform))
            }
        }, cancel: { snapshotter.cancel() })
    }

    // MapKit can drop its completion when cancelled. A task group racing start()
    // against sleep would still have to join that suspended child. End our own
    // stream first so neither timeout nor user cancellation needs a callback.
    static func waitForMap<Value: Sendable>(
        timeout: Duration,
        start: (@escaping @MainActor (Value?) -> Void) -> Void,
        cancel: () -> Void
    ) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let (results, continuation) = AsyncStream<Value?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = Task {
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer { deadline.cancel() }
        start { result in
            continuation.yield(result)
            continuation.finish()
        }
        for await result in results { return result }
        cancel()
        return nil
    }
}
