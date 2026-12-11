package com.mikecann.walkies.model

import com.mikecann.walkies.map.SplitMix64
import kotlin.math.PI
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.tanh

/**
 * Synthesizes the complete stereo 44.1 kHz 16-bit PCM soundtrack for a [WalkVideoPlan]
 * (WalkVideoAudio.swift), using Walkies' exact SoundFX tones plus the soft intro chime
 * and cloud-parting whoosh. Pure JVM Kotlin so model tests can verify it directly.
 */
object WalkVideoAudio {
    const val SAMPLE_RATE = 44_100
    const val CHANNELS = 2
    private val PENTATONIC = doubleArrayOf(0.0, 2.0, 4.0, 7.0, 9.0)

    fun synthesize(plan: WalkVideoPlan): ShortArray {
        val frameCount = max(1, (plan.totalDuration * SAMPLE_RATE).roundToInt())
        val mono = DoubleArray(frameCount)

        fun mix(start: Double, duration: Double, sample: (Double) -> Double) {
            val s0 = max(0, (start * SAMPLE_RATE).roundToInt())
            val count = (duration * SAMPLE_RATE).roundToInt()
            if (count <= 0) return
            val end = min(frameCount, s0 + count)
            for (idx in s0 until end) {
                val t = (idx - s0).toDouble() / SAMPLE_RATE
                val tail = min(1.0, (duration - t) / 0.01)
                mono[idx] += sample(t) * tail
            }
        }

        fun mixWhoosh(start: Double, duration: Double) {
            val s0 = max(0, (start * SAMPLE_RATE).roundToInt())
            val count = (duration * SAMPLE_RATE).roundToInt()
            if (count <= 0) return
            val end = min(frameCount, s0 + count)
            val rng = SplitMix64(1337L)
            var lp1 = 0.0
            var lp2 = 0.0
            for (idx in s0 until end) {
                val p = (idx - s0).toDouble() / count
                val env = sin(p * PI).pow(1.6)
                val alpha = 0.015 + 0.055 * sin(p * PI)
                val noise = rng.unit() * 2.0 - 1.0
                lp1 += alpha * (noise - lp1)
                lp2 += alpha * (lp1 - lp2)
                mono[idx] += lp2 * env * 0.38
            }
        }

        for (cue in plan.audioCues) {
            when (val kind = cue.kind) {
                WalkVideoPlan.AudioCueKind.IntroChime -> {
                    val notes = doubleArrayOf(783.99, 1046.5)
                    mix(cue.time, 0.9) { t ->
                        var s = 0.0
                        for ((i, f) in notes.withIndex()) {
                            val st = i * 0.11
                            if (t < st) continue
                            val u = t - st
                            val env = min(1.0, u * 180.0) * exp(-u * 4.2)
                            s += (sin(2.0 * PI * f * u) + 0.25 * sin(4.0 * PI * f * u) * exp(-u * 8.0)) * env * 0.22
                        }
                        s
                    }
                }
                is WalkVideoPlan.AudioCueKind.CloudWhoosh -> mixWhoosh(cue.time, kind.duration)
                is WalkVideoPlan.AudioCueKind.TilePop -> {
                    val step = min(max(0, kind.combo), 14)
                    val semitones = (step / 5) * 12.0 + PENTATONIC[step % 5]
                    val f = 523.25 * 2.0.pow(semitones / 12.0)
                    mix(cue.time, 0.22) { t ->
                        val bend = 1.0 - 0.25 * exp(-t * 60.0)
                        val phase = 2.0 * PI * f * bend * t
                        val env = min(1.0, t * 400.0) * exp(-t * 18.0)
                        (sin(phase) + 0.25 * sin(2.0 * phase)) * env * 0.42
                    }
                }
                WalkVideoPlan.AudioCueKind.SecretChime -> {
                    val notes = doubleArrayOf(1046.5, 1318.5, 1568.0, 2093.0)
                    mix(cue.time, 1.6) { t ->
                        var s = 0.0
                        for ((i, f) in notes.withIndex()) {
                            val st = i * 0.09
                            if (t < st) continue
                            val u = t - st
                            val bell = sin(2.0 * PI * f * u) +
                                0.4 * sin(2.0 * PI * f * 2.76 * u) * exp(-u * 6.0) +
                                0.2 * sin(2.0 * PI * f * 5.4 * u) * exp(-u * 10.0)
                            s += bell * min(1.0, u * 300.0) * exp(-u * 3.2) * 0.24
                        }
                        s
                    }
                }
                WalkVideoPlan.AudioCueKind.Fanfare -> {
                    val arpeggio = doubleArrayOf(523.25, 659.25, 783.99)
                    val chord = doubleArrayOf(523.25, 659.25, 783.99, 1046.5)
                    mix(cue.time, 1.8) { t ->
                        var s = 0.0
                        for ((i, f) in arpeggio.withIndex()) {
                            val st = i * 0.11
                            if (t < st || t >= st + 0.3) continue
                            val u = t - st
                            s += brass(f, u) * min(1.0, u * 200.0) * exp(-u * 8.0) * 0.24
                        }
                        if (t >= 0.33) {
                            val u = t - 0.33
                            for (f in chord) s += brass(f, u) * min(1.0, u * 60.0) * exp(-u * 1.6) * 0.11
                        }
                        s
                    }
                }
                WalkVideoPlan.AudioCueKind.Tick -> mix(cue.time, 0.04) { t ->
                    sin(2.0 * PI * 2400.0 * t) * exp(-t * 160.0) * 0.15
                }
            }
        }

        val stereo = ShortArray(frameCount * CHANNELS)
        for (i in 0 until frameCount) {
            val y = tanh(mono[i] * 0.85)
            val sample = max(-32767, min(32767, (y * 30_000.0).roundToInt())).toShort()
            stereo[i * 2] = sample
            stereo[i * 2 + 1] = sample
        }
        return stereo
    }

    private fun brass(f: Double, t: Double): Double =
        sin(2.0 * PI * f * t) +
            0.5 * sin(4.0 * PI * f * t) +
            0.25 * sin(6.0 * PI * f * t) +
            0.12 * sin(8.0 * PI * f * t)
}
