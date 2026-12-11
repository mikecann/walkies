import Foundation

/// Synthesizes the complete stereo 44.1 kHz 16-bit PCM soundtrack for a `WalkVideoPlan`,
/// using the exact Walkies `SoundFX` tones (climbing pentatonic bubble pops, 4-note secret
/// bell chime, celebratory brass fanfare, count-up ticks) plus the soft intro chime and
/// cloud-parting whoosh. Pure Foundation so model tests can verify it directly.
nonisolated enum WalkVideoAudio {
    static let sampleRate = 44_100
    static let channels = 2
    private static let pentatonic: [Double] = [0, 2, 4, 7, 9]

    /// Returns interleaved stereo Int16 PCM samples for the entire video duration.
    static func synthesize(plan: WalkVideoPlan) -> [Int16] {
        let frameCount = max(1, Int((plan.totalDuration * Double(sampleRate)).rounded()))
        var mono = [Double](repeating: 0, count: frameCount)

        func mix(start: Double, duration: Double, sample: (Double) -> Double) {
            let s0 = max(0, Int((start * Double(sampleRate)).rounded()))
            let count = Int((duration * Double(sampleRate)).rounded())
            guard count > 0 else { return }
            let end = min(frameCount, s0 + count)
            guard s0 < end else { return }
            for idx in s0..<end {
                let t = Double(idx - s0) / Double(sampleRate)
                let tail = min(1.0, (duration - t) / 0.01)
                mono[idx] += sample(t) * tail
            }
        }

        func mixWhoosh(start: Double, duration: Double) {
            let s0 = max(0, Int((start * Double(sampleRate)).rounded()))
            let count = Int((duration * Double(sampleRate)).rounded())
            guard count > 0 else { return }
            let end = min(frameCount, s0 + count)
            var rng = SplitMix64(seed: 1337)
            var lp1 = 0.0, lp2 = 0.0
            for idx in s0..<end {
                let p = Double(idx - s0) / Double(count)
                let env = pow(sin(p * .pi), 1.6)
                let alpha = 0.015 + 0.055 * sin(p * .pi)
                let noise = rng.unit() * 2.0 - 1.0
                lp1 += alpha * (noise - lp1)
                lp2 += alpha * (lp1 - lp2)
                mono[idx] += lp2 * env * 0.38
            }
        }

        for cue in plan.audioCues {
            switch cue.kind {
            case .introChime:
                let notes = [783.99, 1046.5]
                mix(start: cue.time, duration: 0.9) { t in
                    var s = 0.0
                    for (i, f) in notes.enumerated() {
                        let st = Double(i) * 0.11
                        guard t >= st else { continue }
                        let u = t - st
                        let env = min(1.0, u * 180.0) * exp(-u * 4.2)
                        s += (sin(2.0 * .pi * f * u) + 0.25 * sin(4.0 * .pi * f * u) * exp(-u * 8.0)) * env * 0.22
                    }
                    return s
                }
            case .cloudWhoosh(let dur):
                mixWhoosh(start: cue.time, duration: dur)
            case .tilePop(let combo):
                let step = min(max(0, combo), 14)
                let semitones = Double(step / 5) * 12.0 + pentatonic[step % 5]
                let f = 523.25 * pow(2.0, semitones / 12.0)
                mix(start: cue.time, duration: 0.22) { t in
                    let bend = 1.0 - 0.25 * exp(-t * 60.0)
                    let phase = 2.0 * .pi * f * bend * t
                    let env = min(1.0, t * 400.0) * exp(-t * 18.0)
                    return (sin(phase) + 0.25 * sin(2.0 * phase)) * env * 0.42
                }
            case .secretChime:
                let notes = [1046.5, 1318.5, 1568.0, 2093.0]
                mix(start: cue.time, duration: 1.6) { t in
                    var s = 0.0
                    for (i, f) in notes.enumerated() {
                        let st = Double(i) * 0.09
                        guard t >= st else { continue }
                        let u = t - st
                        let bell = sin(2.0 * .pi * f * u)
                            + 0.4 * sin(2.0 * .pi * f * 2.76 * u) * exp(-u * 6.0)
                            + 0.2 * sin(2.0 * .pi * f * 5.4 * u) * exp(-u * 10.0)
                        s += bell * min(1.0, u * 300.0) * exp(-u * 3.2) * 0.24
                    }
                    return s
                }
            case .fanfare:
                let arpeggio = [523.25, 659.25, 783.99]
                let chord = [523.25, 659.25, 783.99, 1046.5]
                mix(start: cue.time, duration: 1.8) { t in
                    var s = 0.0
                    for (i, f) in arpeggio.enumerated() {
                        let st = Double(i) * 0.11
                        guard t >= st, t < st + 0.3 else { continue }
                        let u = t - st
                        s += brass(f, u) * min(1.0, u * 200.0) * exp(-u * 8.0) * 0.24
                    }
                    if t >= 0.33 {
                        let u = t - 0.33
                        for f in chord {
                            s += brass(f, u) * min(1.0, u * 60.0) * exp(-u * 1.6) * 0.11
                        }
                    }
                    return s
                }
            case .tick:
                mix(start: cue.time, duration: 0.04) { t in
                    sin(2.0 * .pi * 2400.0 * t) * exp(-t * 160.0) * 0.15
                }
            }
        }

        // Soft limiter into interleaved stereo Int16 PCM.
        var stereo = [Int16](repeating: 0, count: frameCount * channels)
        for i in 0..<frameCount {
            let y = tanh(mono[i] * 0.85)
            let sample = Int16(max(-32767, min(32767, Int((y * 30_000.0).rounded()))))
            stereo[i * 2] = sample
            stereo[i * 2 + 1] = sample
        }
        return stereo
    }

    private static func brass(_ f: Double, _ t: Double) -> Double {
        sin(2.0 * .pi * f * t)
            + 0.5 * sin(4.0 * .pi * f * t)
            + 0.25 * sin(6.0 * .pi * f * t)
            + 0.12 * sin(8.0 * .pi * f * t)
    }
}
