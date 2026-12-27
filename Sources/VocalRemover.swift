import Accelerate
import Foundation

/// Spectral centre cancellation. Each frequency bin is checked for how alike left and
/// right are, and only the shared part of centred bins is removed, so instruments at the
/// sides stay in place. Strength above 1 (up to 1.5) also takes less-centred sound and
/// vocal reverb, at the cost of thinner music. Adds `size` samples of delay. Audio thread only.
final class VocalRemover {
    static let size = 4096
    private static let hop = size / 8
    private static let bins = size / 2 + 1
    private static let log2n = vDSP_Length(12)

    private let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    private let window = buffer(size)
    private let inL = buffer(size), inR = buffer(size)
    private let sumL = buffer(size), sumR = buffer(size)          // overlap-add
    private let readyL = buffer(hop), readyR = buffer(hop)
    private let reL = buffer(size), imL = buffer(size)
    private let reR = buffer(size), imR = buffer(size)
    private let cross = buffer(bins), power = buffer(bins)        // smoothed over time
    private let mask = buffer(bins)
    private let weight = buffer(bins)                             // which frequencies to touch
    private let voice = buffer(bins)                              // where the voice mostly is
    private let held = buffer(bins)                               // remembers reverb tails
    private let cut = buffer(bins), ducked = buffer(bins)         // gains, eased over time
    // Drum detection: drums are short and wide in frequency, sung notes are long and narrow.
    private static let frames = 11, span = 8
    private let history = buffer(bins * frames)                   // recent loudness per bin
    private let loudness = buffer(bins)
    private let scratch = buffer(2 * span + 1)
    private var newest = 0
    private var fill = size - hop
    private var weightRate = 0.0

    private static func buffer(_ count: Int) -> UnsafeMutablePointer<Float> {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
        p.initialize(repeating: 0, count: count)
        return p
    }

    init() {
        for i in 0..<Self.size {                                  // square-root Hann
            window[i] = Float(sin(Double.pi * Double(i) / Double(Self.size)))
        }
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        for p in [window, inL, inR, sumL, sumR, readyL, readyR, reL, imL, reR, imR,
                  cross, power, mask, weight, voice, held, cut, ducked, history, loudness, scratch] { p.deallocate() }
    }

    func reset() {
        for p in [inL, inR, sumL, sumR] { p.update(repeating: 0, count: Self.size) }
        for p in [readyL, readyR] { p.update(repeating: 0, count: Self.hop) }
        for p in [cross, power, mask, held, cut, ducked] { p.update(repeating: 0, count: Self.bins) }
        history.update(repeating: 0, count: Self.bins * Self.frames)
        newest = 0
        fill = Self.size - Self.hop
    }

    func process(_ left: Float, _ right: Float, strength: Float, sampleRate: Double,
                 keepDrums: Bool = true) -> (Float, Float) {
        if sampleRate != weightRate { updateWeights(sampleRate) }
        let i = fill - (Self.size - Self.hop)
        let out = (readyL[i], readyR[i])
        inL[fill] = left
        inR[fill] = right
        fill += 1
        if fill == Self.size {
            transformFrame(strength, keepDrums)
            fill = Self.size - Self.hop
        }
        return out
    }

    /// Bass (kick, bass guitar) and air (cymbals) are left alone, with gentle ramps.
    private func updateWeights(_ sampleRate: Double) {
        weightRate = sampleRate
        func ramp(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t * t * (3 - 2 * t)
        }
        for k in 0..<Self.bins {
            let hz = Double(k) * sampleRate / Double(Self.size)
            weight[k] = Float(ramp((hz - 100) / 100) * (1 - ramp((hz - 9000) / 3000)))
            voice[k] = Float(ramp((hz - 150) / 150) * (1 - ramp((hz - 5000) / 2000)))
        }
    }

    /// 0 = steady note, 1 = drum hit. Compares the median over time with the median
    /// over neighbouring frequencies (median-filtering harmonic/percussive separation).
    private func percussive(_ k: Int) -> Float {
        for i in 0..<Self.frames { scratch[i] = history[k * Self.frames + i] }
        let steady = median(Self.frames)
        var count = 0
        for j in max(k - Self.span, 0)...min(k + Self.span, Self.bins - 1) {
            scratch[count] = loudness[j]
            count += 1
        }
        let wide = median(count)
        let share = wide * wide / (wide * wide + steady * steady + 1e-12)
        return share * share
    }

    /// Insertion sort of the first `count` values of `scratch`; no allocation.
    private func median(_ count: Int) -> Float {
        for i in 1..<count {
            let value = scratch[i]
            var j = i - 1
            while j >= 0 && scratch[j] > value {
                scratch[j + 1] = scratch[j]
                j -= 1
            }
            scratch[j + 1] = value
        }
        return scratch[count / 2]
    }

    private func ease(_ current: Float, toward target: Float) -> Float {
        current + (target - current) * (target > current ? 0.45 : 0.18)
    }

    private func transformFrame(_ strength: Float, _ keepDrums: Bool) {
        let n = Self.size
        vDSP_vmul(inL, 1, window, 1, reL, 1, vDSP_Length(n))
        vDSP_vmul(inR, 1, window, 1, reR, 1, vDSP_Length(n))
        imL.update(repeating: 0, count: n)
        imR.update(repeating: 0, count: n)
        var left = DSPSplitComplex(realp: reL, imagp: imL)
        var right = DSPSplitComplex(realp: reR, imagp: imR)
        vDSP_fft_zip(setup, &left, 1, Self.log2n, FFTDirection(kFFTDirection_Forward))
        vDSP_fft_zip(setup, &right, 1, Self.log2n, FFTDirection(kFFTDirection_Forward))

        let amount = min(strength, 1)
        let extra = max(0, min(1, (strength - 1) * 2))             // 0 at 100 %, 1 at 150 %

        // How centred is each bin: 1 = identical in both channels, 0 = one side or unrelated.
        let memory: Float = 0.6
        for k in 0..<Self.bins {
            let c = reL[k] * reR[k] + imL[k] * imR[k]
            let p = (reL[k] * reL[k] + imL[k] * imL[k] + reR[k] * reR[k] + imR[k] * imR[k]) / 2
            cross[k] = memory * cross[k] + (1 - memory) * c
            power[k] = memory * power[k] + (1 - memory) * p
            let centred = max(0, min(1, cross[k] / (power[k] + 1e-12)))
            // Stronger settings treat less perfectly centred sound as voice too.
            let now = powf(centred, 4 - 3 * extra)
            held[k] = max(now, held[k] * 0.85)
            mask[k] = now + extra * (held[k] - now)
        }

        newest = (newest + 1) % Self.frames
        for k in 0..<Self.bins {
            let re = reL[k] + reR[k], im = imL[k] + imR[k]
            loudness[k] = (re * re + im * im).squareRoot()
            history[k * Self.frames + newest] = loudness[k]
        }

        for k in 0..<Self.bins {
            // Blend with the neighbouring bins so the cut has no isolated "watery" holes.
            var smooth: Float = 0
            for offset in -2...2 {
                let j = min(max(k + offset, 0), Self.bins - 1)
                smooth += mask[j] * Float(3 - abs(offset))
            }
            smooth /= 9
            // Ease gains over time: fairly quick to cut, slower to let go, so nothing flutters.
            cut[k] = ease(cut[k], toward: amount * weight[k] * smooth)
            // Beyond 100 %, also duck what is left in voice bins (stereo reverb, harmonies).
            ducked[k] = ease(ducked[k], toward: 0.65 * extra * voice[k] * smooth)
            let spared = keepDrums ? 1 - 0.85 * percussive(k) : 1
            let gain = cut[k] * spared
            let duck = 1 - ducked[k] * spared
            let midRe = (reL[k] + reR[k]) / 2 * gain
            let midIm = (imL[k] + imR[k]) / 2 * gain
            reL[k] -= midRe; imL[k] -= midIm
            reR[k] -= midRe; imR[k] -= midIm
            reL[k] *= duck; imL[k] *= duck
            reR[k] *= duck; imR[k] *= duck
            if k > 0 && k < n / 2 {                                // mirrored negative frequency
                reL[n - k] = reL[k]; imL[n - k] = -imL[k]
                reR[n - k] = reR[k]; imR[n - k] = -imR[k]
            }
        }

        vDSP_fft_zip(setup, &left, 1, Self.log2n, FFTDirection(kFFTDirection_Inverse))
        vDSP_fft_zip(setup, &right, 1, Self.log2n, FFTDirection(kFFTDirection_Inverse))

        // 1/n undoes the FFT, 1/4 undoes eight overlapping Hann windows.
        let scale = 1 / Float(4 * n)
        for i in 0..<n {
            sumL[i] += reL[i] * window[i] * scale
            sumR[i] += reR[i] * window[i] * scale
        }
        let hop = Self.hop, keep = n - hop
        readyL.update(from: sumL, count: hop)
        readyR.update(from: sumR, count: hop)
        for p in [sumL, sumR] {
            memmove(p, p + hop, keep * MemoryLayout<Float>.size)
            (p + keep).update(repeating: 0, count: hop)
        }
        memmove(inL, inL + hop, keep * MemoryLayout<Float>.size)
        memmove(inR, inR + hop, keep * MemoryLayout<Float>.size)
    }
}
