import Foundation
import os

let bandFrequencies: [Double] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
let bandCount = 10
let bandQ = 1.41

struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    /// Peaking filter from the RBJ Audio EQ Cookbook.
    static func peaking(frequency: Double, gainDB: Double, q: Double, sampleRate: Double) -> Biquad {
        // A band at or above Nyquist cannot exist at this sample rate.
        guard gainDB != 0, frequency < sampleRate * 0.49 else { return Biquad() }
        let a = pow(10, gainDB / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q)
        let a0 = 1 + alpha / a
        return Biquad(b0: (1 + alpha * a) / a0,
                      b1: -2 * cos(w) / a0,
                      b2: (1 - alpha * a) / a0,
                      a1: -2 * cos(w) / a0,
                      a2: (1 - alpha / a) / a0)
    }

    func magnitudeDB(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let numRe = b0 + b1 * cos(w) + b2 * cos(2 * w)
        let numIm = -(b1 * sin(w) + b2 * sin(2 * w))
        let denRe = 1 + a1 * cos(w) + a2 * cos(2 * w)
        let denIm = -(a1 * sin(w) + a2 * sin(2 * w))
        return 10 * log10((numRe * numRe + numIm * numIm) / (denRe * denRe + denIm * denIm))
    }
}

private struct Parameters {
    var filters = (Biquad(), Biquad(), Biquad(), Biquad(), Biquad(),
                   Biquad(), Biquad(), Biquad(), Biquad(), Biquad())
    var preamp = 1.0
    var enabled = true
    var karaoke = 0.0                                        // 0 = off, 1 = full removal
    var sampleRate = 48000.0
    var keepDrums = true
    var boost = false                                        // an app is above 100 %
}

/// Stereo 10-band EQ. `update` is called from the UI thread, `process` from the audio thread.
final class EQProcessor: @unchecked Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: Parameters())
    private var current = Parameters()                       // audio thread only
    private let state: UnsafeMutablePointer<Double>          // 2 channels x 10 bands x 2 delays
    private let stateCount = 2 * bandCount * 2
    private var limiterGain: Float = 1                       // audio thread only
    private let vocals = VocalRemover()                      // audio thread only

    init() {
        state = .allocate(capacity: stateCount)
        state.initialize(repeating: 0, count: stateCount)
    }

    deinit { state.deallocate() }

    func update(gainsDB: [Double], preampDB: Double, enabled: Bool, sampleRate: Double,
                karaoke: Double = 0, keepDrums: Bool = true, boost: Bool = false) {
        var p = Parameters()
        p.preamp = pow(10, preampDB / 20)
        p.enabled = enabled
        p.karaoke = karaoke
        p.sampleRate = sampleRate
        p.keepDrums = keepDrums
        p.boost = boost
        withUnsafeMutableBytes(of: &p.filters) { raw in
            let filters = raw.bindMemory(to: Biquad.self)
            for i in 0..<bandCount {
                filters[i] = .peaking(frequency: bandFrequencies[i], gainDB: gainsDB[i],
                                      q: bandQ, sampleRate: sampleRate)
            }
        }
        let next = p
        pending.withLock { $0 = next }
    }

    func reset() {
        state.update(repeating: 0, count: stateCount)
        vocals.reset()
        limiterGain = 1
    }

    /// Removes the centred vocal when karaoke is on. Call once per frame, before `process`.
    func removeVocal(_ left: Float, _ right: Float) -> (Float, Float) {
        guard current.enabled, current.karaoke > 0 else { return (left, right) }
        return vocals.process(left, right, strength: Float(current.karaoke), sampleRate: current.sampleRate,
                              keepDrums: current.keepDrums)
    }

    /// Call once at the start of each audio callback. Never blocks.
    func refresh() {
        guard let p = pending.withLockIfAvailable({ $0 }) else { return }
        // Don't replay stale audio left over from the last time karaoke was on.
        if p.karaoke > 0 && (current.karaoke == 0 || !current.enabled) { vocals.reset() }
        current = p
    }

    func process(_ input: Float, channel: Int) -> Float {
        guard current.enabled else { return input }
        var x = Double(input) * current.preamp
        let base = channel * bandCount * 2
        withUnsafeBytes(of: &current.filters) { raw in
            let filters = raw.bindMemory(to: Biquad.self)
            for i in 0..<bandCount {
                let f = filters[i]
                let z = base + i * 2
                let y = f.b0 * x + state[z]                  // transposed direct form II
                state[z] = f.b1 * x - f.a1 * y + state[z + 1]
                state[z + 1] = f.b2 * x - f.a2 * y
                x = y
            }
        }
        return Float(x)
    }

    /// Turns the level down around loud peaks instead of bending the waveform, which would
    /// distort boosted loud songs. Both channels share one gain so the image stays put.
    /// Call once per frame, after `process`.
    func limit(_ left: Float, _ right: Float) -> (Float, Float) {
        guard current.enabled || current.boost else { return (left, right) }
        let ceiling: Float = 0.98
        let peak = max(abs(left), abs(right))
        let needed = peak > ceiling ? ceiling / peak : 1
        // Down at once, back up over about 200 ms.
        limiterGain = min(needed, limiterGain + (1 - limiterGain) * Float(5 / current.sampleRate))
        return (left * limiterGain, right * limiterGain)
    }
}
