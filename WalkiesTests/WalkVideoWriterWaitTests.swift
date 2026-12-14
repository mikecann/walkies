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

    @Test("Either track can require the other to finish before accepting more data", arguments: [true, false])
    func drainWritableTrack(videoBlocked: Bool) throws {
        var events: [String] = []
        try WalkVideoWriterWait.writeTracks(
            videoFrames: 4, audioChunks: 6,
            prepareVideo: { _ in
                #expect(!videoBlocked || events.contains("audio done"))
            },
            canWriteVideo: { !videoBlocked || events.contains("audio done") },
            canWriteAudio: { videoBlocked || events.contains("video done") },
            writeVideo: { events.append("v\($0)") }, writeAudio: { events.append("a\($0)") },
            finishVideo: { events.append("video done") }, finishAudio: { events.append("audio done") },
            checkWriter: { throw WalkVideoWriterWait.TimedOut() }
        )
        let video = ["v0", "v1", "v2", "v3", "video done"]
        let audio = ["a0", "a1", "a2", "a3", "a4", "a5", "audio done"]
        #expect(events == (videoBlocked ? audio + video : video + audio))
    }

    @Test("Readiness can change during rendering and audio must still advance")
    func checkReadinessAfterDrawing() throws {
        var events: [String] = []
        var ready = true
        try WalkVideoWriterWait.writeTracks(
            videoFrames: 1, audioChunks: 2,
            prepareVideo: { _ in events.append("draw"); ready = false },
            canWriteVideo: { ready }, canWriteAudio: { true },
            writeVideo: { _ in events.append("video") },
            writeAudio: { _ in events.append("audio") },
            finishVideo: {}, finishAudio: { ready = true },
            checkWriter: { throw WalkVideoWriterWait.TimedOut() }
        )
        #expect(events == ["draw", "audio", "audio", "video"])
    }

    @Test("Cancellation during a readiness check prevents the next batch")
    func cancelBeforeDrawing() async {
        let task = Task.detached {
            try WalkVideoWriterWait.writeTracks(
                videoFrames: 1, audioChunks: 0,
                prepareVideo: { _ in Issue.record("Drew after cancellation") },
                canWriteVideo: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                },
                canWriteAudio: { false },
                writeVideo: { _ in }, writeAudio: { _ in },
                finishVideo: {}, finishAudio: {}, checkWriter: {}
            )
        }
        await #expect(throws: CancellationError.self) { try await task.value }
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
