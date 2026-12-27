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

    /// Butterworth low-pass or high-pass (RBJ). Two in series make a 24 dB/octave crossover.
    static func pass(high: Bool, frequency: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
        let alpha = sin(w) / (2 * 0.7071)
        let a0 = 1 + alpha
        let edge = (high ? 1 + cos(w) : 1 - cos(w)) / 2
        return Biquad(b0: edge / a0, b1: (high ? -2 : 2) * edge / a0, b2: edge / a0,
                      a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
    }

    /// One transposed direct form II step; `z` points at this filter's two delays.
    func step(_ x: Double, _ z: UnsafeMutablePointer<Double>) -> Double {
        let y = b0 * x + z[0]
        z[0] = b1 * x - a1 * y + z[1]
        z[1] = b2 * x - a2 * y
        return y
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
    var lowPass = Biquad()
    var highPass = Biquad()
}

/// Stereo 10-band EQ. `update` is called from the UI thread, `process` from the audio thread.
final class EQProcessor: @unchecked Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: Parameters())
    private var current = Parameters()                       // audio thread only
    private let state: UnsafeMutablePointer<Double>          // 2 channels x 10 bands x 2 delays
    private let stateCount = 2 * bandCount * 2
    private let vocalState = UnsafeMutablePointer<Double>.allocate(capacity: 8)

    init() {
        state = .allocate(capacity: stateCount)
        state.initialize(repeating: 0, count: stateCount)
        vocalState.initialize(repeating: 0, count: 8)
    }

    deinit {
        state.deallocate()
        vocalState.deallocate()
    }

    func update(gainsDB: [Double], preampDB: Double, enabled: Bool, sampleRate: Double,
                karaoke: Double = 0) {
        var p = Parameters()
        p.preamp = pow(10, preampDB / 20)
        p.enabled = enabled
        p.karaoke = karaoke
        p.lowPass = .pass(high: false, frequency: 150, sampleRate: sampleRate)
        p.highPass = .pass(high: true, frequency: 9000, sampleRate: sampleRate)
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
        vocalState.update(repeating: 0, count: 8)
    }

    /// Cancels what is identical in both channels (usually the lead vocal), keeping
    /// the centred bass and top end. Call once per frame, before `process`.
    func removeVocal(_ left: Float, _ right: Float) -> (Float, Float) {
        guard current.enabled, current.karaoke > 0 else { return (left, right) }
        let mid = Double(left + right) / 2
        let side = Double(left - right) / 2
        let lp = current.lowPass, hp = current.highPass
        let low = lp.step(lp.step(mid, vocalState), vocalState + 2)
        let high = hp.step(hp.step(mid, vocalState + 4), vocalState + 6)
        let kept = mid + current.karaoke * (low + high - mid)
        return (Float(kept + side), Float(kept - side))
    }

    /// Call once at the start of each audio callback. Never blocks.
    func refresh() {
        if let p = pending.withLockIfAvailable({ $0 }) { current = p }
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
        return Self.limit(Float(x))
    }

    /// Transparent below -1 dBFS, soft knee above it so boosts never hard-clip.
    static func limit(_ x: Float) -> Float {
        let threshold: Float = 0.89
        let magnitude = abs(x)
        guard magnitude > threshold else { return x }
        let room = 1 - threshold
        let shaped = threshold + room * tanh((magnitude - threshold) / room)
        return x < 0 ? -shaped : shaped
    }
}
