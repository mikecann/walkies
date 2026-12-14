import Foundation

/// Used only by the detached, synchronous renderer. Bound each stall separately
/// so slower devices can take as long as they need while frames are advancing.
nonisolated enum WalkVideoWriterWait {
    struct TimedOut: LocalizedError, Equatable {
        var errorDescription: String? { "Saving the video took too long. Please try again." }
    }

    static func waitUntilReady(
        _ isReady: () -> Bool,
        timeout: Duration = .seconds(15),
        whileWaiting: () throws -> Void
    ) throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            if isReady() { return }
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try whileWaiting()
            Thread.sleep(forTimeInterval: 0.002)
        }
    }
}
