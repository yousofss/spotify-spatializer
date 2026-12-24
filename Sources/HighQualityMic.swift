// HighQualityMic.swift — keeps AirPods in Stereo HFP, Apple's call profile that carries 48 kHz
// stereo output next to the mic. macOS only picks it when asked through undocumented properties
// of its Bluetooth audio driver; their behavior is documented by Airband (MIT, © Kaeden Murphy,
// https://tangled.org/kaeden.codes/airband).

import AudioToolbox
import CoreAudio
import CoreGraphics
import Foundation

private let formatProperty: AudioObjectPropertySelector = 0x6274_666F         // 'btfo'
private let profileProperty: AudioObjectPropertySelector = 0x6176_6370        // 'avcp'
private let stereoSupportedProperty: AudioObjectPropertySelector = 0x7368_7370  // 'shsp'
private let stereoAllowedProperty: AudioObjectPropertySelector = 0x7368_616C    // 'shal'
private let musicProfile: UInt32 = 0x7461_636C  // 'tacl', A2DP
private let callProfile: UInt32 = 0x7473_636F   // 'tsco', HFP

/// Create and use on the main thread.
final class HighQualityMic {
    enum State { case off, unsupported, blocked, waitingForPause, waitingForMic, switching, failed, on }
    enum Step: Equatable { case settle(State), engage, release }

    struct Headset {
        var supported = true
        var allowed = true  // false while a Bluetooth keyboard, mouse or controller is connected
        var inCallMode = false
        var rate = 48_000.0
        var playing = false
        var recording = false
    }

    private static let maxAttempts = 3
    private static let idleLimit: TimeInterval = 600
    private static let releaseRetryDelay: TimeInterval = 60

    var enabled: Bool {
        didSet {
            attempts = 0
            nextRelease = 0
            update()
        }
    }
    /// Releases the headset without turning the setting off.
    var paused = false {
        didSet { update() }
    }
    private(set) var state = State.off {
        didSet { if state != oldValue { onStateChange?() } }
    }
    var onStateChange: (() -> Void)?
    /// The headset changed profiles, which can change the output's format.
    var onSwitch: (() -> Void)?
    var inputID: AudioObjectID? { watched.flatMap(Self.input) }

    private let queue = DispatchQueue(label: "HighQualityMic")
    private var watched: AudioObjectID?  // output side of the headset
    private var listeners: [PropertyListener] = []
    private var engaged = false  // `watched` is in call mode because of us
    private var switching = false
    private var attempts = 0
    private var nextRelease: TimeInterval = 0  // uptime before which a failed release isn't retried
    private var lastActive = ProcessInfo.processInfo.systemUptime  // last time audio played or recorded

    init(enabled: Bool) { self.enabled = enabled }

    static func next(wanted: Bool, engaged: Bool, attempts: Int, canRelease: Bool = true, _ headset: Headset) -> Step {
        let release = canRelease ? Step.release : .settle(.failed)
        if wanted, headset.supported, headset.allowed {
            if headset.inCallMode, headset.rate >= 44_100 { return .settle(.on) }
            // The driver ignores a release while an app records.
            if headset.recording { return .settle(.waitingForMic) }
            // Stuck at 24 kHz, which music mode beats even if playback has to wait for a pause again.
            if headset.inCallMode { return release }
            // It picks 24 kHz if output is running.
            if headset.playing { return .settle(.waitingForPause) }
            return attempts < maxAttempts ? .engage : .settle(.failed)
        }
        if engaged, headset.inCallMode { return headset.recording ? .settle(.waitingForMic) : release }
        if !wanted { return .settle(.off) }
        return .settle(headset.supported ? .blocked : .unsupported)
    }

    /// Moves one step towards the wanted profile. Runs on every change of the headset, and from
    /// a timer to notice when the user goes idle or comes back.
    func update() {
        guard !switching else { return }
        guard enabled || engaged else {
            state = .off
            return
        }
        let output = OutputDevice.current.flatMap { $0.isBluetooth ? $0.id : nil }
        engaged = engaged && watched.map { uint32Prop($0, profileProperty) == callProfile } ?? false
        if !engaged && watched != output { watch(output) }
        guard let watched else {
            state = enabled && !paused ? .unsupported : .off
            return
        }

        let headset = Self.read(watched)
        // Call mode drains the headset faster, so let go of it when nobody is around. Audio counts
        // as somebody, for just as long, so a gap between tracks doesn't end the mode.
        let now = ProcessInfo.processInfo.systemUptime
        if headset.playing || headset.recording { lastActive = now }
        let anyInput = CGEventType(rawValue: ~0)!
        let idle = now - lastActive > Self.idleLimit
            && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > Self.idleLimit
        let wanted = enabled && !paused && !idle && watched == output
        switch Self.next(wanted: wanted, engaged: engaged, attempts: attempts, canRelease: now >= nextRelease, headset) {
        case .settle(let new):
            if new == .on { engaged = true }
            state = new
        case .engage: change(watched, toCallMode: true)
        case .release: change(watched, toCallMode: false)
        }
    }

    /// Puts the headset back in music mode before returning, for quitting and sleep.
    func stop() {
        queue.sync {}
        guard engaged, let watched, Self.read(watched).inCallMode else { return }
        // Apps that follow the default input take a moment to let go of the mic once it moves.
        for _ in 0..<10 where Self.read(watched).recording { Thread.sleep(forTimeInterval: 0.1) }
        queue.sync { _ = Self.setProfile(watched, callMode: false) }
    }

    private func watch(_ id: AudioObjectID?) {
        watched = id
        engaged = false
        attempts = 0
        listeners = []
        guard let id else { return }
        var properties = [profileProperty, stereoAllowedProperty, kAudioDevicePropertyNominalSampleRate,
                          kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioDevicePropertyDeviceIsAlive].map { (id, $0) }
        if let input = Self.input(id) { properties.append((input, kAudioDevicePropertyDeviceIsRunningSomewhere)) }
        listeners = properties.map { object, property in
            PropertyListener(object, addr(property)) { [weak self] in self?.update() }
        }
    }

    private func change(_ id: AudioObjectID, toCallMode: Bool) {
        switching = true
        if toCallMode { engaged = true }
        state = .switching
        queue.async { [weak self] in
            let done = Self.setProfile(id, callMode: toCallMode)
            DispatchQueue.main.async {
                guard let self else { return }
                self.switching = false
                if toCallMode, let done { self.attempts = done ? 0 : self.attempts + 1 }
                if !toCallMode, done == false {
                    self.nextRelease = ProcessInfo.processInfo.systemUptime + Self.releaseRetryDelay
                }
                if done == true { self.onSwitch?() }
                // After a failure, the next change or timer tick tries again.
                if done != false { self.update() }
            }
        }
    }

    // MARK: - driver

    /// macOS splits a headset into two devices that only share the start of their UID.
    static func input(_ output: AudioObjectID) -> AudioObjectID? {
        guard let uid = stringProp(output, kAudioDevicePropertyDeviceUID), uid.hasSuffix(":output") else { return nil }
        let inputUID = String(uid.dropLast("output".count)) + "input"
        return objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first {
            stringProp($0, kAudioDevicePropertyDeviceUID) == inputUID
        }
    }

    private static func isRunning(_ id: AudioObjectID) -> Bool {
        uint32Prop(id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }

    private static func rate(_ id: AudioObjectID) -> Double {
        var a = addr(kAudioDevicePropertyNominalSampleRate), size = UInt32(MemoryLayout<Float64>.size), rate: Float64 = 0
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    // The main volume, since call mode has no left and right ones. Setting it keeps the balance.
    private static let volumeAddr = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)

    private static func volume(_ id: AudioObjectID) -> Float32? {
        var a = volumeAddr, size = UInt32(MemoryLayout<Float32>.size), level: Float32 = 0
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &level) == noErr ? level : nil
    }

    private static func setVolume(_ id: AudioObjectID, _ level: Float32) {
        var a = volumeAddr, level = level
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &level)
    }

    private static func read(_ id: AudioObjectID) -> Headset {
        Headset(supported: uint32Prop(id, stereoSupportedProperty) == 1,
                allowed: uint32Prop(id, stereoAllowedProperty) != 0,
                inCallMode: uint32Prop(id, profileProperty) == callProfile,
                rate: rate(id),
                playing: isRunning(id),
                recording: input(id).map(isRunning) ?? false)
    }

    /// Blocks until the headset has switched and its volume has settled. Returns whether it did,
    /// or nil if playback started again before the switch.
    private static func setProfile(_ id: AudioObjectID, callMode: Bool) -> Bool? {
        if callMode {
            // Players stop the output for a moment between tracks; don't mistake that for a pause.
            Thread.sleep(forTimeInterval: 0.3)
            guard !isRunning(id) else { return nil }
        }
        let level = volume(id)
        var a = addr(formatProperty)
        var format = ["kBluetoothAudioDevicePropertyFormat": callMode ? 1 : 0] as CFDictionary
        let status = withUnsafePointer(to: &format) {
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<CFDictionary>.size), $0)
        }
        guard status == noErr else { return false }

        var switched = false, done = false
        for _ in 0..<50 where !done {
            Thread.sleep(forTimeInterval: 0.05)
            switched = uint32Prop(id, profileProperty) == (callMode ? callProfile : musicProfile)
            done = switched && (!callMode || rate(id) >= 44_100)
        }
        if switched, let level { restoreVolume(id, level) }
        return done
    }

    /// Each profile comes up at the volume it last had, and can repeat it for about a second.
    /// A level the driver didn't set at the start is the user's, and stays.
    private static func restoreVolume(_ id: AudioObjectID, _ level: Float32) {
        var applied = level  // the headset may round it
        var driverLevels: [Float32] = []
        for step in 0..<10 {
            if let current = volume(id), current != level, current != applied {
                if step < 3 { driverLevels.append(current) }
                guard driverLevels.contains(current) else { return }
                setVolume(id, level)
                applied = volume(id) ?? level
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}
