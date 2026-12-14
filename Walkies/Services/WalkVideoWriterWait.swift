import Foundation

/// Used only by the detached, synchronous renderer. Bound each stall separately
/// so slower devices can take as long as they need while frames are advancing.
nonisolated enum WalkVideoWriterWait {
    struct TimedOut: LocalizedError, Equatable {
        var errorDescription: String? { "Saving the video took too long. Please try again." }
    }

    // AVAssetWriter may withhold one input until the other advances or finishes.
    // Never cap the lead of the only writable track. Let the writer set the pace.
    static func writeTracks(
        videoFrames: Int, audioChunks: Int,
        prepareVideo: (Int) throws -> Void = { _ in },
        canWriteVideo: () -> Bool, canWriteAudio: () -> Bool,
        writeVideo: (Int) throws -> Void, writeAudio: (Int) throws -> Void,
        finishVideo: () -> Void, finishAudio: () -> Void,
        checkWriter: () throws -> Void
    ) throws {
        var video = 0
        var audio = 0
        if audioChunks == 0 { finishAudio() }
        if videoFrames == 0 { finishVideo() }
        var preparedVideo: Int?
        while video < videoFrames || audio < audioChunks {
            // Drawing can take long enough for readiness to change. Prepare once
            // per frame, then sample both inputs immediately before appending.
            if video < videoFrames, preparedVideo != video {
                try Task.checkCancellation()
                try prepareVideo(video)
                preparedVideo = video
            }
            var videoReady = false
            try waitUntilReady({
                videoReady = video < videoFrames && canWriteVideo()
                return videoReady || (audio < audioChunks && canWriteAudio())
            }, whileWaiting: checkWriter)
            if videoReady {
                try writeVideo(video)
                video += 1
                if video == videoFrames { finishVideo() }
            }
            if audio < audioChunks && (!videoReady || canWriteAudio()) {
                try writeAudio(audio)
                audio += 1
                if audio == audioChunks { finishAudio() }
            }
        }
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
