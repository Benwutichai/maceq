import Foundation

/// Feeds a sine through the EQ and returns the measured gain in dB.
func measure(_ hz: Double, gains: [Double], preamp: Double = 0, enabled: Bool = true,
             amplitude: Double = 0.1, rate: Double = 48000) -> (gain: Double, peak: Float) {
    let eq = EQProcessor()
    eq.update(gainsDB: gains, preampDB: preamp, enabled: enabled, sampleRate: rate)
    eq.refresh()
    var inSum = 0.0, outSum = 0.0
    var peak: Float = 0
    for n in 0..<Int(rate) {
        let x = Float(amplitude * sin(2 * .pi * hz * Double(n) / rate))
        let y = eq.limit(eq.process(x, channel: 0), 0).0
        if n > Int(rate) / 2 {
            inSum += Double(x * x)
            outSum += Double(y * y)
            peak = max(peak, abs(y))
        }
    }
    return (10 * log10(outSum / inSum), peak)
}

@main
struct EQTest {
    static func main() {
        var failures = 0
        func expect(_ ok: Bool, _ what: String) {
            print(ok ? "PASS" : "FAIL", what)
            if !ok { failures += 1 }
        }
        let flat = [Double](repeating: 0, count: 10)
        var bass = flat; bass[2] = 6
        var cut = flat; cut[5] = -9

        expect(abs(measure(1000, gains: flat).gain) < 0.01, "flat is transparent")
        expect(abs(measure(125, gains: bass).gain - 6) < 0.1, "125 Hz +6 dB boosts by 6 dB")
        expect(abs(measure(8000, gains: bass).gain) < 0.1, "125 Hz boost leaves 8 kHz alone")
        expect(abs(measure(1000, gains: cut).gain + 9) < 0.1, "1 kHz -9 dB cuts by 9 dB")
        expect(abs(measure(1000, gains: flat, preamp: -6).gain + 6) < 0.05, "preamp -6 dB")
        expect(abs(measure(125, gains: bass, enabled: false).gain) < 0.001, "bypass")
        let hot = measure(125, gains: [Double](repeating: 12, count: 10), preamp: 12, amplitude: 0.9)
        expect(hot.peak <= 1.0, "limiter keeps peak <= 1.0 (got \(hot.peak))")
        expect(measure(1000, gains: [Double](repeating: 12, count: 10), rate: 22050).gain.isFinite,
               "bands above Nyquist are skipped")
        // Runs a stereo signal through karaoke and returns (input, left output).
        func karaoke(strength: Double = 1, _ signal: (Double) -> (Double, Double)) -> ([Float], [Float]) {
            let eq = EQProcessor()
            eq.update(gainsDB: flat, preampDB: 0, enabled: true, sampleRate: 48000, karaoke: strength)
            eq.refresh()
            var input: [Float] = [], output: [Float] = []
            for n in 0..<48000 {
                let (l, r) = signal(Double(n) / 48000)
                input.append(Float(l))
                output.append(eq.removeVocal(Float(l), Float(r)).0)
            }
            return (input, output)
        }
        func level(_ hz: Double, left: Double = 1, right: Double = 1, strength: Double = 1) -> Double {
            let (i, o) = karaoke(strength: strength) { t in
                let x = 0.1 * sin(2 * .pi * hz * t)
                return (x * left, x * right)
            }
            func energy(_ a: [Float]) -> Double { a[24000...].reduce(0) { $0 + Double($1 * $1) } }
            return 10 * log10(energy(o) / energy(i))
        }
        expect(level(1000) < -40, "karaoke removes a centred 1 kHz voice")
        expect(abs(level(1000, right: -1)) < 0.1, "karaoke keeps side content")
        expect(level(1000, right: 0.3) > -1, "karaoke keeps an instrument panned to one side")
        expect(abs(level(50)) < 0.5, "karaoke keeps centred bass")
        expect(abs(level(16000)) < 0.5, "karaoke keeps centred treble")
        let normal = level(1000, right: 0.6), strong = level(1000, right: 0.6, strength: 1.5)
        expect(strong < normal - 10, "150 % removes much more of an off-centre voice (\(normal) -> \(strong) dB)")
        expect(level(1000, strength: 1.5) < -40, "150 % removes a centred voice")
        expect(abs(level(1000, right: -1, strength: 1.5)) < 0.1, "150 % keeps side content")
        expect(abs(level(50, strength: 1.5)) < 0.5, "150 % keeps centred bass")
        // Centred drum hits: 10 ms noise bursts twice a second.
        func drums(keep: Bool) -> Double {
            let eq = EQProcessor()
            eq.update(gainsDB: flat, preampDB: 0, enabled: true, sampleRate: 48000,
                      karaoke: 1.3, keepDrums: keep)
            eq.refresh()
            var seed: UInt32 = 1, inSum = 0.0, outSum = 0.0
            var low: Float = 0, lower: Float = 0               // keep the noise below ~3 kHz
            for n in 0..<96000 {
                seed = seed &* 1664525 &+ 1013904223
                let noise = n % 24000 < 480 ? Float(seed >> 8) / Float(1 << 24) - 0.5 : 0
                low += 0.3 * (noise - low)
                lower += 0.3 * (low - lower)
                let x = lower
                let y = eq.removeVocal(x, x).0
                inSum += Double(x * x)
                outSum += Double(y * y)
            }
            return 10 * log10(outSum / inSum)
        }
        let kept = drums(keep: true), lost = drums(keep: false)
        expect(kept > lost + 6 && kept > -6, "centred drum hits survive (\(lost) -> \(kept) dB)")
        let (dry, wet) = karaoke(strength: 1e-9) { t in
            let x = 0.3 * sin(2 * .pi * 440 * t) + 0.2 * sin(2 * .pi * 3100 * t)
            return (x, x)
        }
        let delay = VocalRemover.size
        let error = (10000..<40000).map { abs(wet[$0] - dry[$0 - delay]) }.max()!
        expect(error < 1e-4, "FFT round trip is clean (max error \(error))")
        // Two taps: everything else at full volume, one app turned down.
        let mixer = TapMixer()
        mixer.reset(1, tap: 0)
        mixer.reset(0.25, tap: 1)
        let music: [Float] = [0.4, -0.4, 0.4, -0.4], game: [Float] = [0.8, 0.2, 0.8, 0.2]
        mixer.clear(frames: 2)
        for (tap, samples) in [music, game].enumerated() {
            samples.withUnsafeBufferPointer {
                mixer.add(tap: tap, left: $0.baseAddress!, right: $0.baseAddress! + 1, stride: 2, frames: 2)
            }
        }
        expect(abs(mixer.left[1] - 0.6) < 1e-6 && abs(mixer.right[1] + 0.35) < 1e-6,
               "mixer applies each tap's volume")
        mixer.setGain(0, tap: 1)
        let steady = [Float](repeating: 0.5, count: 9600)
        var first: Float = 0
        for block in 0..<4 {
            mixer.clear(frames: 4800)
            steady.withUnsafeBufferPointer {
                mixer.add(tap: 1, left: $0.baseAddress!, right: $0.baseAddress!, stride: 2, frames: 4800)
            }
            if block == 0 { first = mixer.left[0] }
        }
        expect(first > 0.1 && mixer.left[4799] == 0, "volume changes glide to the new value")
        mixer.reset(1, direct: true, tap: 1)
        mixer.clear(frames: 2)
        for (tap, samples) in [music, game].enumerated() {
            samples.withUnsafeBufferPointer {
                mixer.add(tap: tap, left: $0.baseAddress!, right: $0.baseAddress! + 1, stride: 2, frames: 2)
            }
        }
        expect(mixer.left[0] == 0.4 && mixer.directLeft[0] == 0.8, "a direct app goes around the EQ")
        let boosted = EQProcessor()
        boosted.update(gainsDB: flat, preampDB: 0, enabled: false, sampleRate: 48000, boost: true)
        boosted.refresh()
        expect(boosted.limit(1.6, 0).0 <= 0.981, "boost keeps the limiter on in bypass")
        exit(failures == 0 ? 0 : 1)
    }
}
