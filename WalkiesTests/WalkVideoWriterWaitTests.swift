import Foundation
import Testing
@testable import Walkies

@Suite("Walk video writer backpressure", .timeLimit(.minutes(1)))
struct WalkVideoWriterWaitTests {
    @Test("A writer that never accepts another frame times out")
    func stopWaitingForStalledWriter() {
        #expect(throws: WalkVideoWriterWait.TimedOut.self) {
            try WalkVideoWriterWait.waitUntilReady({ false }, timeout: .milliseconds(15)) {}
        }
    }

    @Test("Keep feeding audio when video is blocked waiting for it")
    func serviceOtherTrack() throws {
        var audioChunks = 0
        try WalkVideoWriterWait.waitUntilReady({ audioChunks == 2 }, timeout: .seconds(2)) {
            audioChunks += 1
        }
        #expect(audioChunks == 2)
    }

    @Test("Cancel releases a pending wait without a writer callback")
    func stopWaitingOnCancel() async {
        let task = Task.detached {
            try WalkVideoWriterWait.waitUntilReady({ false }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
