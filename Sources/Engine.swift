// Engine.swift — real-time spatializer: process tap + partitioned FFT convolution with
// impulse responses measured from Apple's own Fixed-mode spatializer (see Measure.swift).

import Accelerate
import AudioToolbox
import CoreAudio
import Foundation

struct SpatializerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw SpatializerError(message: "\(what) (OSStatus \(status))") }
}

func addr(_ sel: AudioObjectPropertySelector,
                  _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func objectIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var a = addr(sel, scope), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func stringProp(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel), size = UInt32(MemoryLayout<CFString?>.size)
    var value: Unmanaged<CFString>?
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0)
    }
    guard status == noErr else { return nil }
    return value?.takeRetainedValue() as String?
}

func uint32Prop(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
    var a = addr(sel), size = UInt32(MemoryLayout<UInt32>.size), value: UInt32 = 0
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &value) == noErr ? value : nil
}

/// Calls `handler` on the main thread when a property changes, until released. Swift can't
/// remove block listeners: each call bridges the closure to a new block, so none ever matches.
/// Create and release on the main thread.
final class PropertyListener {
    private static var handlers: [Int: () -> Void] = [:]
    private static var lastID = 0
    // The HAL calls this on its own thread, so it gets an ID instead of a pointer that may be gone.
    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, client in
        let id = Int(bitPattern: client)
        DispatchQueue.main.async { PropertyListener.handlers[id]?() }
        return noErr
    }

    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let id: Int

    init(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, handler: @escaping () -> Void) {
        Self.lastID += 1
        id = Self.lastID
        self.object = object
        self.address = address
        Self.handlers[id] = handler
        AudioObjectAddPropertyListener(object, &self.address, Self.proc, UnsafeMutableRawPointer(bitPattern: id))
    }

    deinit {
        AudioObjectRemovePropertyListener(object, &address, Self.proc, UnsafeMutableRawPointer(bitPattern: id))
        Self.handlers[id] = nil
    }
}

struct OutputDevice {
    let id: AudioObjectID
    let uid: String
    let name: String
    let isBluetooth: Bool

    static var current: OutputDevice? {
        guard let id = uint32Prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              let uid = stringProp(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let transport = uint32Prop(id, kAudioDevicePropertyTransportType)
        return OutputDevice(id: id, uid: uid, name: stringProp(id, kAudioObjectPropertyName) ?? uid,
                            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                                || transport == kAudioDeviceTransportTypeBluetoothLE)
    }
}

/// A Bluetooth mic as default input drops the headset into its mono, low-rate call profile
/// (HFP). Moves the default input to the built-in mic; returns whether it did.
@discardableResult
func moveDefaultInputOffBluetooth() -> Bool {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let bluetooth = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]
    guard let input = uint32Prop(system, kAudioHardwarePropertyDefaultInputDevice),
          let transport = uint32Prop(input, kAudioDevicePropertyTransportType),
          bluetooth.contains(transport),
          let builtIn = objectIDs(system, kAudioHardwarePropertyDevices).first(where: {
              uint32Prop($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
                  && !objectIDs($0, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty
          }) else { return false }
    return setDefaultInput(builtIn)
}

/// Whether the user picked an input that is neither the built-in mic nor a Bluetooth one.
func defaultInputIsExternal() -> Bool {
    let own = [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]
    guard let input = uint32Prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
          let transport = uint32Prop(input, kAudioDevicePropertyTransportType) else { return false }
    return !own.contains(transport)
}

@discardableResult
func setDefaultInput(_ device: AudioObjectID) -> Bool {
    var a = addr(kAudioHardwarePropertyDefaultInputDevice), device = device
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil,
                                      UInt32(MemoryLayout<AudioObjectID>.size), &device) == noErr
}

/// macOS drifts the balance of Bluetooth headphones over time, which no graph rebuild undoes.
/// Sets both channel volumes of the default output to their mean.
func centerOutputBalance() {
    guard let output = uint32Prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) else { return }
    var addrs = [UInt32(1), 2].map {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                   mScope: kAudioDevicePropertyScopeOutput, mElement: $0)
    }
    var size = UInt32(MemoryLayout<Float32>.size)
    var levels: [Float32] = [0, 0]
    for i in 0..<2 {
        guard AudioObjectGetPropertyData(output, &addrs[i], 0, nil, &size, &levels[i]) == noErr else { return }
    }
    // Also stops the volume listener from looping on its own writes.
    guard abs(levels[0] - levels[1]) > 0.0001 else { return }
    var mean = (levels[0] + levels[1]) / 2
    for i in 0..<2 { AudioObjectSetPropertyData(output, &addrs[i], 0, nil, size, &mean) }
}

/// Catches the peaks that `Spatializer.headroom` leaves above full scale, which would
/// hard-clip at the device. Stereo-linked, instant attack, 100 ms release.
struct Limiter {
    static let ceiling: Float = 0.98
    private var gain: Float = 1
    private let release: Float

    init(rate: Int) { release = 1 - exp(-1 / (0.1 * Float(rate))) }

    mutating func reset() { gain = 1 }

    mutating func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        for i in 0..<count {
            gain += (1 - gain) * release
            let peak = max(abs(l[i]), abs(r[i])) * gain
            if peak > Self.ceiling { gain *= Self.ceiling / peak }
            l[i] *= gain
            r[i] *= gain
        }
    }
}

/// Private aggregate on the default output device with the tap as its input.
func createTapAggregate(tap: UUID) throws -> AudioObjectID {
    guard let output = uint32Prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
          let outUID = stringProp(output, kAudioDevicePropertyDeviceUID) else {
        throw SpatializerError(message: "no output device")
    }
    let desc: [String: Any] = [
        kAudioAggregateDeviceNameKey: "Spatialize",
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceMainSubDeviceKey: outUID,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
        kAudioAggregateDeviceTapListKey: [[
            kAudioSubTapDriftCompensationKey: true,
            kAudioSubTapUIDKey: tap.uuidString,
        ]],
    ]
    var aggregate = AudioObjectID(kAudioObjectUnknown)
    try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggregate), "create aggregate device")
    return aggregate
}

func streamFormat(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
    guard let stream = objectIDs(dev, kAudioDevicePropertyStreams, scope).first else { return nil }
    var a = addr(kAudioStreamPropertyVirtualFormat)
    var fmt = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(stream, &a, 0, nil, &size, &fmt) == noErr else { return nil }
    return fmt
}

private func alloc(_ n: Int) -> UnsafeMutablePointer<Float> {
    let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
    p.initialize(repeating: 0, count: n)
    return p
}

// The HAL IOProc must be a context-free C function; the engine instance travels via refcon.
private let ioProc: AudioDeviceIOProc = { _, _, inputData, _, outputData, _, refcon in
    Unmanaged<Spatializer>.fromOpaque(refcon!).takeUnretainedValue().render(inputData, outputData)
}

final class Spatializer {
    static let block = 1024
    /// The IRs add about 5 dB of loudness. Taking 6 dB off keeps loud masters out of the
    /// limiter and close to the level of bypass.
    static let headroom: Float = 0.5
    private let B = Spatializer.block
    private let F = 2048
    private let halfF = 1024
    private let log2F: vDSP_Length = 11

    let irRate: Int
    let irLen: Int
    private let P: Int
    private let fft: FFTSetup
    private var calNorm: Float = 1
    private var hRe: [UnsafeMutablePointer<Float>] = []  // 4 paths: LL, LR, RL, RR
    private var hIm: [UnsafeMutablePointer<Float>] = []

    // Runtime DSP state
    private let fftScratch: UnsafeMutablePointer<Float>
    private let prevL: UnsafeMutablePointer<Float>
    private let prevR: UnsafeMutablePointer<Float>
    private let curL: UnsafeMutablePointer<Float>
    private let curR: UnsafeMutablePointer<Float>
    private let xRe: [UnsafeMutablePointer<Float>]
    private let xIm: [UnsafeMutablePointer<Float>]
    private let accRe: [UnsafeMutablePointer<Float>]
    private let accIm: [UnsafeMutablePointer<Float>]
    private let outBlockL: UnsafeMutablePointer<Float>
    private let outBlockR: UnsafeMutablePointer<Float>
    private var head = 0
    private var limiter: Limiter

    private let fifoSize = 1 << 14
    private let fifoMask = (1 << 14) - 1
    private let inL: UnsafeMutablePointer<Float>
    private let inR: UnsafeMutablePointer<Float>
    private let outL: UnsafeMutablePointer<Float>
    private let outR: UnsafeMutablePointer<Float>
    private var inW = 0
    private var inRd = 0
    private var outW = 0
    private var outRd = 0

    // Graph
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var ioRunning = false
    private(set) var tappedProcesses: [AudioObjectID] = []
    var isRunning: Bool { procID != nil }
    var bypass = false
    // A running IOProc wakes the CPU ~100 times a second and keeps the output awake, so IO
    // only runs while a target app plays. Until it starts, the tap lets their audio through.
    private var listeners: [PropertyListener] = []

    static func audioProcesses(bundleIDs: [String]) -> [AudioObjectID] {
        objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
            .filter { bundleIDs.contains(stringProp($0, kAudioProcessPropertyBundleID) ?? "") }
    }

    /// Bundle IDs of every app currently registered with the audio HAL.
    static func runningAudioBundleIDs() -> [String] {
        var seen = Set<String>()
        for p in objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            if let b = stringProp(p, kAudioProcessPropertyBundleID), !b.isEmpty { seen.insert(b) }
        }
        return Array(seen)
    }

    init(irData: Data) throws {
        guard irData.count > 12, irData.prefix(4) == Data("SIR1".utf8) else {
            throw SpatializerError(message: "bad IR file (expected SIR1 magic)")
        }
        irRate = Int(irData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        irLen = Int(irData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
        guard irData.count == 12 + 4 * irLen * 4 else { throw SpatializerError(message: "truncated IR file") }
        P = (irLen + B - 1) / B
        limiter = Limiter(rate: irRate)
        guard let setup = vDSP_create_fftsetup(log2F, FFTRadix(kFFTRadix2)) else {
            throw SpatializerError(message: "FFT setup failed")
        }
        fft = setup

        fftScratch = alloc(F)
        prevL = alloc(B); prevR = alloc(B)
        curL = alloc(B); curR = alloc(B)
        xRe = [alloc(P * halfF), alloc(P * halfF)]
        xIm = [alloc(P * halfF), alloc(P * halfF)]
        accRe = [alloc(halfF), alloc(halfF)]
        accIm = [alloc(halfF), alloc(halfF)]
        outBlockL = alloc(B); outBlockR = alloc(B)
        inL = alloc(fifoSize); inR = alloc(fifoSize)
        outL = alloc(fifoSize); outR = alloc(fifoSize)

        // Partition spectra: IR block in the FIRST half of the frame ([h | 0]), unlike
        // input frames ([prev | cur]) — that offset makes the last-B window valid.
        let zero = alloc(B)
        let padded = alloc(B)
        defer { zero.deallocate(); padded.deallocate() }
        for path in 0..<4 {
            let re = alloc(P * halfF), im = alloc(P * halfF)
            for p in 0..<P {
                let n = min(B, irLen - p * B)
                irData.withUnsafeBytes { raw in
                    let base = raw.baseAddress!.advanced(by: 12 + path * irLen * 4 + p * B * 4)
                    memcpy(padded, base, n * 4)
                }
                if n < B { memset(padded + n, 0, (B - n) * 4) }
                fwd(padded, zero, re + p * halfF, im + p * halfF)
            }
            hRe.append(re)
            hIm.append(im)
        }

        // Calibrate the vDSP scale convention with the normal block pipeline: δ input
        // through a δ IR must give back δ; `calNorm` corrects the deviation and applies
        // the headroom (it is 1 so far, so `inv` below is unscaled).
        memset(padded, 0, B * 4)
        padded[0] = 1
        let dRe = alloc(halfF), dIm = alloc(halfF)
        let xr = alloc(halfF), xi = alloc(halfF)
        defer { [dRe, dIm, xr, xi].forEach { $0.deallocate() } }
        fwd(padded, zero, dRe, dIm)  // δ "IR" partition: [h | 0]
        fwd(zero, padded, xr, xi)    // δ input frame: [prev | cur]
        memset(accRe[0], 0, halfF * 4)
        memset(accIm[0], 0, halfF * 4)
        mac(xr, xi, dRe, dIm, accRe[0], accIm[0])
        inv(accRe[0], accIm[0], outBlockL)
        guard outBlockL[0] != 0 else { throw SpatializerError(message: "engine calibration failed") }
        calNorm = Self.headroom / outBlockL[0]
    }

    deinit {
        stop()
        vDSP_destroy_fftsetup(fft)
        let buffers = [fftScratch, prevL, prevR, curL, curR, outBlockL, outBlockR, inL, inR, outL, outR]
        (buffers + xRe + xIm + accRe + accIm + hRe + hIm).forEach { $0.deallocate() }
    }

    private func fwd(_ first: UnsafePointer<Float>, _ second: UnsafePointer<Float>,
                     _ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>) {
        memcpy(fftScratch, first, B * 4)
        memcpy(fftScratch + B, second, B * 4)
        var split = DSPSplitComplex(realp: re, imagp: im)
        fftScratch.withMemoryRebound(to: DSPComplex.self, capacity: halfF) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(halfF))
        }
        vDSP_fft_zrip(fft, &split, 1, log2F, FFTDirection(FFT_FORWARD))
    }

    // acc += x · h (packed spectra: bin 0 holds DC in re and Nyquist in im, both real)
    @inline(__always)
    private func mac(_ xr: UnsafePointer<Float>, _ xi: UnsafePointer<Float>,
                     _ hr: UnsafePointer<Float>, _ hi: UnsafePointer<Float>,
                     _ ar: UnsafeMutablePointer<Float>, _ ai: UnsafeMutablePointer<Float>) {
        ar[0] += xr[0] * hr[0]
        ai[0] += xi[0] * hi[0]
        for k in 1..<halfF {
            let a = xr[k], b = xi[k], c = hr[k], d = hi[k]
            ar[k] += a * c - b * d
            ai[k] += a * d + b * c
        }
    }

    private func inv(_ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>,
                     _ out: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        vDSP_fft_zrip(fft, &split, 1, log2F, FFTDirection(FFT_INVERSE))
        fftScratch.withMemoryRebound(to: DSPComplex.self, capacity: halfF) {
            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(halfF))
        }
        var scale = calNorm
        vDSP_vsmul(fftScratch + B, 1, &scale, out, 1, vDSP_Length(B))
    }

    private func processBlock() {
        for i in 0..<B {
            curL[i] = inL[(inRd + i) & fifoMask]
            curR[i] = inR[(inRd + i) & fifoMask]
        }
        inRd += B

        fwd(prevL, curL, xRe[0] + head * halfF, xIm[0] + head * halfF)
        fwd(prevR, curR, xRe[1] + head * halfF, xIm[1] + head * halfF)
        memcpy(prevL, curL, B * 4)
        memcpy(prevR, curR, B * 4)

        for c in 0..<2 {
            memset(accRe[c], 0, halfF * 4)
            memset(accIm[c], 0, halfF * 4)
        }
        for p in 0..<P {
            let idx = ((head - p) % P + P) % P
            mac(xRe[0] + idx * halfF, xIm[0] + idx * halfF, hRe[0] + p * halfF, hIm[0] + p * halfF, accRe[0], accIm[0])
            mac(xRe[1] + idx * halfF, xIm[1] + idx * halfF, hRe[2] + p * halfF, hIm[2] + p * halfF, accRe[0], accIm[0])
            mac(xRe[0] + idx * halfF, xIm[0] + idx * halfF, hRe[1] + p * halfF, hIm[1] + p * halfF, accRe[1], accIm[1])
            mac(xRe[1] + idx * halfF, xIm[1] + idx * halfF, hRe[3] + p * halfF, hIm[3] + p * halfF, accRe[1], accIm[1])
        }
        head = (head + 1) % P

        inv(accRe[0], accIm[0], outBlockL)
        inv(accRe[1], accIm[1], outBlockR)
        // The convolution still runs, so its history is current when bypass turns off.
        if bypass {
            memcpy(outBlockL, curL, B * 4)
            memcpy(outBlockR, curR, B * 4)
        } else {
            limiter.process(outBlockL, outBlockR, count: B)
        }
        for i in 0..<B {
            outL[(outW + i) & fifoMask] = outBlockL[i]
            outR[(outW + i) & fifoMask] = outBlockR[i]
        }
        outW += B
    }

    func render(_ inputData: UnsafePointer<AudioBufferList>,
                _ outputData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let dst = outputData.pointee.mBuffers
        let outFrames = Int(dst.mDataByteSize) / 8
        guard let deviceBuffer = dst.mData?.assumingMemoryBound(to: Float.self), dst.mNumberChannels == 2 else { return noErr }

        if src.count >= 1, src[0].mNumberChannels == 2,
           let data = src[0].mData?.assumingMemoryBound(to: Float.self) {
            let n = Int(src[0].mDataByteSize) / 8
            for i in 0..<n {
                inL[(inW + i) & fifoMask] = data[2 * i]
                inR[(inW + i) & fifoMask] = data[2 * i + 1]
            }
            inW += n
        }

        while inW - inRd >= B { processBlock() }
        for i in 0..<outFrames {
            let has = outRd < outW
            deviceBuffer[2 * i] = has ? outL[outRd & fifoMask] : 0
            deviceBuffer[2 * i + 1] = has ? outR[outRd & fifoMask] : 0
            if has { outRd += 1 }
        }
        return noErr
    }

    /// Stays stopped if none of the apps is registered with the HAL yet.
    func start(bundleIDs: [String]) throws {
        stop()
        do {
            let processes = Self.audioProcesses(bundleIDs: bundleIDs)
            guard !processes.isEmpty else { return }

            let tapDesc = CATapDescription(stereoMixdownOfProcesses: processes)
            tapDesc.name = "Spatialize"
            tapDesc.isPrivate = true
            tapDesc.muteBehavior = .mutedWhenTapped
            var tap = AudioObjectID(kAudioObjectUnknown)
            try check(AudioHardwareCreateProcessTap(tapDesc, &tap), "create process tap")
            tapID = tap

            aggregate = try createTapAggregate(tap: tapDesc.uuid)

            var frames = UInt32(B)
            var sizeAddr = addr(kAudioDevicePropertyBufferFrameSize)
            AudioObjectSetPropertyData(aggregate, &sizeAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

            guard let inFormat = streamFormat(aggregate, kAudioObjectPropertyScopeInput),
                  let outFormat = streamFormat(aggregate, kAudioObjectPropertyScopeOutput) else {
                throw SpatializerError(message: "aggregate device has no streams")
            }
            guard inFormat.mSampleRate == outFormat.mSampleRate else {
                throw SpatializerError(message: "tap and output sample rates differ")
            }
            guard Int(outFormat.mSampleRate) == irRate else {
                throw SpatializerError(message: "Needs \(irRate / 1000) kHz, output is at \(Int(outFormat.mSampleRate) / 1000) kHz")
            }
            guard outFormat.mChannelsPerFrame == 2, outFormat.mBitsPerChannel == 32 else {
                throw SpatializerError(message: "output device is not float stereo")
            }

            var pid: AudioDeviceIOProcID?
            try check(AudioDeviceCreateIOProcID(aggregate, ioProc, Unmanaged.passUnretained(self).toOpaque(), &pid),
                      "create IOProc")
            procID = pid

            tappedProcesses = processes
            // IsRunningOutput sends no notifications; IsRunning does, on both start and stop.
            listeners = processes.map {
                PropertyListener($0, addr(kAudioProcessPropertyIsRunning)) { [weak self] in try? self?.updateIO() }
            }
            try updateIO()
        } catch {
            stop()
            throw error
        }
    }

    var playingBundleIDs: [String] {
        tappedProcesses.filter { uint32Prop($0, kAudioProcessPropertyIsRunningOutput) == 1 }
            .compactMap { stringProp($0, kAudioProcessPropertyBundleID) }
    }

    /// Clears the DSP state so no tail from before a pause plays.
    func reset() {
        memset(prevL, 0, B * 4); memset(prevR, 0, B * 4)
        for c in 0..<2 {
            memset(xRe[c], 0, P * halfF * 4)
            memset(xIm[c], 0, P * halfF * 4)
        }
        memset(outL, 0, fifoSize * 4); memset(outR, 0, fifoSize * 4)
        head = 0
        limiter.reset()
        inW = 0; inRd = 0
        outW = B; outRd = 0  // one block of pre-roll silence
    }

    private func updateIO() throws {
        guard let procID else { return }
        let playing = tappedProcesses.contains { uint32Prop($0, kAudioProcessPropertyIsRunningOutput) == 1 }
        if playing, !ioRunning {
            reset()
            try check(AudioDeviceStart(aggregate, procID), "start device")
            ioRunning = true
        } else if !playing, ioRunning {
            AudioDeviceStop(aggregate, procID)
            ioRunning = false
        }
    }

    func stop() {
        listeners = []
        if aggregate != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregate, procID)
                AudioDeviceDestroyIOProcID(aggregate, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        ioRunning = false
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        procID = nil
        tappedProcesses = []
    }
}
