// Checks for the DSP. extractIR: synthesize a Fixed pass from known paths and make sure they
// come back out at the right gain and relative delay. Engine and limiter: see below.
//
//   swiftc -O -parse-as-library Sources/Engine.swift Sources/Measure.swift Tests/extract-check.swift -o /tmp/extract-check && /tmp/extract-check

import CoreAudio
import Foundation

@main struct ExtractCheck {
    static func main() throws {
        let x = measurementSignal
        let latency = 700
        let paths: [(delay: Int, gain: Float, from: Int, to: Int)] = [
            (100, 0.8, 0, 0), (130, 0.3, 0, 1), (120, 0.25, 1, 0), (95, 0.7, 1, 1),  // LL LR RL RR
        ]
        var fixed = [Float](repeating: 0, count: x.count + 2 * (latency + 200))
        var off = fixed
        for i in 0..<(x.count / 2) {
            off[2 * (i + latency)] = x[2 * i]
            off[2 * (i + latency) + 1] = x[2 * i + 1]
            for p in paths { fixed[2 * (i + latency + p.delay) + p.to] += p.gain * x[2 * i + p.from] }
        }

        let data = try extractIR(fixed: fixed, off: off)
        let irLen = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
        for (k, p) in paths.enumerated() {
            let at = 256 + p.delay - paths[0].delay  // window starts 256 taps before the LL peak
            let got = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12 + (k * irLen + at) * 4, as: Float.self) }
            precondition(abs(got - p.gain) < 0.02, "path \(k): expected \(p.gain) at tap \(at), got \(got)")
        }

        do {
            _ = try extractIR(fixed: off, off: off)
            preconditionFailure("an unspatialized pass must be rejected")
        } catch {}

        // Limiter: a 3x overshoot stays under the ceiling, and gain recovers once it's quiet.
        let rate = 48000
        var l = (0..<rate).map { i in Float(i < rate / 2 ? 3 : 0.5) * sin(2 * .pi * 1000 * Float(i) / Float(rate)) }
        var r = l
        let quiet = l
        var limiter = Limiter(rate: rate)
        limiter.process(&l, &r, count: rate)
        precondition(zip(l, r).allSatisfy { max(abs($0), abs($1)) <= Limiter.ceiling + 1e-6 }, "limiter let a peak through")
        let tail = (rate - 100)..<rate
        precondition(tail.allSatisfy { abs(l[$0] - quiet[$0]) < 0.01 }, "limiter gain did not recover")

        try checkEngine()
        checkHighQualityMic()
        print("ok")
    }

    static func checkHighQualityMic() {
        typealias Headset = HighQualityMic.Headset
        func expect(_ step: HighQualityMic.Step, _ headset: Headset, wanted: Bool = true, engaged: Bool = false,
                    attempts: Int = 0, canRelease: Bool = true, line: Int = #line) {
            let got = HighQualityMic.next(wanted: wanted, engaged: engaged, attempts: attempts, canRelease: canRelease, headset)
            precondition(got == step, "line \(line): expected \(step), got \(got)")
        }
        expect(.engage, Headset())
        expect(.settle(.on), Headset(inCallMode: true, playing: true, recording: true), engaged: true)
        expect(.settle(.waitingForPause), Headset(playing: true))
        // An app got the mic first: 24 kHz until it stops, then start over.
        expect(.settle(.waitingForMic), Headset(inCallMode: true, rate: 24_000, recording: true))
        expect(.release, Headset(inCallMode: true, rate: 24_000), engaged: true)
        expect(.release, Headset(inCallMode: true, rate: 24_000, playing: true), engaged: true)
        expect(.settle(.failed), Headset(inCallMode: true, playing: true), wanted: false, engaged: true, canRelease: false)
        expect(.settle(.failed), Headset(), attempts: 3)
        expect(.settle(.unsupported), Headset(supported: false))
        expect(.settle(.blocked), Headset(allowed: false))
        expect(.release, Headset(allowed: false, inCallMode: true, rate: 24_000), engaged: true)
        expect(.release, Headset(inCallMode: true, playing: true), wanted: false, engaged: true)
        expect(.settle(.waitingForMic), Headset(inCallMode: true, recording: true), wanted: false, engaged: true)
        expect(.settle(.off), Headset(inCallMode: true, rate: 24_000), wanted: false)
    }

    /// The real-time path must equal direct convolution, one block late, at any buffer size.
    static func checkEngine() throws {
        var rng = SystemRandomNumberGenerator()
        func noise(_ n: Int, _ amp: Float) -> [Float] { (0..<n).map { _ in Float.random(in: -amp...amp, using: &rng) } }
        let irLen = 2500  // not a multiple of the block size
        let h = (0..<4).map { _ in noise(irLen, 0.01) }  // LL LR RL RR
        var data = Data("SIR1".utf8)
        for v in [UInt32(48000), UInt32(irLen)] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        for ir in h { ir.withUnsafeBytes { data.append(contentsOf: $0) } }

        for buffer in [480, 1024] {
            let engine = try Spatializer(irData: data)
            engine.reset()
            let frames = buffer * 20
            var input = noise(frames * 2, 0.3), output = [Float](repeating: 0, count: frames * 2)
            input.withUnsafeMutableBufferPointer { i in
                output.withUnsafeMutableBufferPointer { o in
                    for start in stride(from: 0, to: frames, by: buffer) {
                        func list(_ p: UnsafeMutableBufferPointer<Float>) -> AudioBufferList {
                            AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                                mNumberChannels: 2, mDataByteSize: UInt32(buffer * 8), mData: p.baseAddress! + start * 2))
                        }
                        var src = list(i), dst = list(o)
                        _ = engine.render(&src, &dst)
                    }
                }
            }
            for t in stride(from: 0, to: frames - Spatializer.block, by: 7) {
                for c in 0..<2 {
                    var want: Float = 0
                    for k in 0...min(irLen - 1, t) {
                        want += input[2 * (t - k)] * h[c][k] + input[2 * (t - k) + 1] * h[2 + c][k]
                    }
                    let got = output[2 * (t + Spatializer.block) + c]
                    precondition(abs(got - want * Spatializer.headroom) < 1e-4,
                                 "buffer \(buffer), frame \(t), channel \(c): expected \(want * Spatializer.headroom), got \(got)")
                }
            }
        }
    }
}
