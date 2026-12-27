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
        let y = eq.process(x, channel: 0)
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
        exit(failures == 0 ? 0 : 1)
    }
}
