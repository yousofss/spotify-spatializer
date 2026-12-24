// main.swift — menu bar app around the Spatialize engine.

import AppKit
import CoreAudio
import ServiceManagement

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private lazy var switchRow = SwitchRow { [weak self] in self?.toggleEnabled() }
    private let deviceRow = DeviceRow()
    private var bypassItem = NSMenuItem()
    private var highQualityMicItem = NSMenuItem()
    private var menuRefresh: Timer?
    private var engine: Spatializer?
    private var engineUID: String?  // output device the loaded IRs belong to
    private var engineError: String?
    private var bypass = false {
        didSet { engine?.bypass = bypass }
    }
    private var keepBalanceCentered = UserDefaults.standard.bool(forKey: "keepBalanceCentered") {
        didSet {
            UserDefaults.standard.set(keepBalanceCentered, forKey: "keepBalanceCentered")
            if keepBalanceCentered { centerOutputBalance() }
        }
    }
    private var outputListeners: [PropertyListener] = []
    private var pendingCenter: DispatchWorkItem?
    private var enabled = true
    private var restartPending = false
    private var measuring = false

    private var targetIDs: [String] = {
        let d = UserDefaults.standard
        if let list = d.stringArray(forKey: "targetBundleIDs"), !list.isEmpty { return list }
        if let single = d.string(forKey: "targetBundleID") { return [single] }
        return ["com.spotify.client"]
    }() {
        didSet { UserDefaults.standard.set(targetIDs, forKey: "targetBundleIDs") }
    }
    private var useBuiltInMic = UserDefaults.standard.object(forKey: "useBuiltInMic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useBuiltInMic, forKey: "useBuiltInMic") }
    }
    private let highQualityMic = HighQualityMic(enabled: UserDefaults.standard.bool(forKey: "highQualityMic"))
    private var replaceExternalInput = false  // the user just turned the high-quality mic on
    private let supportDir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Spatialize")
    private var legacyIRURL: URL { supportDir.appendingPathComponent("irs.bin") }
    private func irURL(_ uid: String) -> URL {
        supportDir.appendingPathComponent("irs-\(uid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? uid).bin")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let symbol = NSImage(systemSymbolName: "airpods.pro", accessibilityDescription: "Spatialize")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Spatialize")
        statusItem.button?.image = symbol
        menu.delegate = self
        menu.autoenablesItems = false  // refreshMenu does it, also while the menu is open
        statusItem.menu = menu

        loadEngine()
        tryStart()

        // Keep-alive: reattach when target apps (re)appear or their HAL processes change.
        // .common mode so it keeps firing while the status menu is open.
        let keepAlive = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        keepAlive.tolerance = 1
        RunLoop.main.add(keepAlive, forMode: .common)

        // Rebuild when the default output device changes (e.g. AirPods connect).
        var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, .main) { [weak self] _, _ in
            self?.watchOutput()
            self?.scheduleRestart()
        }
        watchOutput()

        // macOS makes AirPods the default input when they connect, which forces call mode.
        var inAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &inAddr, .main) { [weak self] _, _ in
            self?.enforceBuiltInMic()
        }
        enforceBuiltInMic()

        highQualityMic.onStateChange = { [weak self] in self?.highQualityMicChanged() }
        highQualityMic.onSwitch = { [weak self] in self?.scheduleRestart() }
        highQualityMic.update()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.highQualityMic.stop()
            self?.highQualityMic.paused = true
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.highQualityMic.paused = self.measuring
        }

        let measured = (try? FileManager.default.contentsOfDirectory(atPath: supportDir.path))?.isEmpty == false
            || Bundle.main.url(forResource: "irs", withExtension: "bin") != nil
        if !measured { measure() }
    }

    private func watchOutput() {
        outputListeners = []
        guard let output = OutputDevice.current else { return }
        // Leaving call mode changes the rate but keeps the device, so the default-output listener misses it.
        outputListeners = [PropertyListener(output.id, addr(kAudioDevicePropertyNominalSampleRate)) { [weak self] in
            self?.scheduleRestart()
        }]
        for channel in [UInt32(1), 2] {
            let volume = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                    mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
            outputListeners.append(PropertyListener(output.id, volume) { [weak self] in self?.volumeChanged() })
        }
        if keepBalanceCentered { centerOutputBalance() }
    }

    /// A volume change writes the channels one at a time; centering in between would undo half of it.
    private func volumeChanged() {
        guard keepBalanceCentered else { return }
        pendingCenter?.cancel()
        let work = DispatchWorkItem { centerOutputBalance() }
        pendingCenter = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func enforceBuiltInMic() {
        // Until high quality is on, using the AirPods mic would start low-quality call mode.
        guard useBuiltInMic || (highQualityMic.enabled && highQualityMic.state != .on) else { return }
        // The output's format changes when it leaves call mode, so rebuild the graph.
        if moveDefaultInputOffBluetooth() { scheduleRestart() }
    }

    private func highQualityMicChanged() {
        if highQualityMic.state == .on, let input = highQualityMic.inputID {
            // The mode also comes back after a break, which must not replace a mic picked since.
            if replaceExternalInput || !defaultInputIsExternal() { setDefaultInput(input) }
            replaceExternalInput = false
        } else {
            enforceBuiltInMic()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine?.stop()
        // Without the mode, the AirPods mic would start low-quality call mode.
        if highQualityMic.enabled { moveDefaultInputOffBluetooth() }
        highQualityMic.stop()
    }

    // MARK: - engine lifecycle

    /// Loads the IRs measured on the current output. Other outputs get no engine, so the
    /// target apps play through them unprocessed.
    private func loadEngine() {
        engine?.stop()
        engine = nil
        guard let output = OutputDevice.current else {
            engineUID = nil
            engineError = "No output device"
            return
        }
        engineUID = output.uid
        var url: URL? = irURL(output.uid)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url!.path), output.isBluetooth {
            // IRs from before per-device files belong to the first headphones that show up.
            if fm.fileExists(atPath: legacyIRURL.path) {
                try? fm.moveItem(at: legacyIRURL, to: url!)
            } else {
                url = Bundle.main.url(forResource: "irs", withExtension: "bin")
            }
        }
        guard let url, let data = try? Data(contentsOf: url) else {
            engineError = "Not measured"
            return
        }
        do {
            engine = try Spatializer(irData: data)
            engine?.bypass = bypass
            engineError = nil
        } catch {
            engineError = error.localizedDescription
        }
    }

    private func tryStart() {
        guard enabled, !measuring, !targetIDs.isEmpty else { return }
        if OutputDevice.current?.uid != engineUID { loadEngine() }
        guard let engine, !engine.isRunning else { return }
        do {
            try engine.start(bundleIDs: targetIDs)
            engineError = nil
        } catch {
            engineError = error.localizedDescription
        }
    }

    private func scheduleRestart() {
        guard !restartPending else { return }
        restartPending = true
        engine?.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.restartPending = false
            self?.tryStart()
        }
    }

    private func tick() {
        highQualityMic.update()
        guard enabled, !restartPending else { return }
        if let engine, engine.isRunning {
            // App relaunches get fresh HAL process objects, and newly started target
            // apps need to be folded into the tap; both show up as a set difference.
            if Spatializer.audioProcesses(bundleIDs: targetIDs) != engine.tappedProcesses {
                scheduleRestart()
            }
        } else {
            tryStart()
        }
    }

    // MARK: - menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        for row in [switchRow, deviceRow] {
            let rowItem = NSMenuItem()
            rowItem.view = row
            rowItem.isEnabled = false
            menu.addItem(rowItem)
            if row === switchRow { menu.addItem(.separator()) }
        }
        let output = OutputDevice.current
        let unmeasured = output?.isBluetooth == true && output?.uid == engineUID && engine == nil
        let measureItem = item("Measure Spatial Audio…", #selector(measure))
        if unmeasured { menu.addItem(measureItem) }
        menu.addItem(.separator())

        let targets = NSMenuItem(title: "Target Apps", action: nil, keyEquivalent: "")
        targets.submenu = targetAppsMenu()
        setDetail(targets, targetIDs.isEmpty ? "None" : targetNames())
        menu.addItem(targets)
        bypassItem = item("Bypass", #selector(toggleBypass), on: bypass)
        menu.addItem(bypassItem)
        highQualityMicItem = item("High-Quality AirPods Mic", #selector(toggleHighQualityMic), on: highQualityMic.enabled)
        menu.addItem(highQualityMicItem)
        menu.addItem(item("Use Built-in Mic", #selector(toggleBuiltInMic), on: useBuiltInMic))
        let options = NSMenuItem(title: "Options", action: nil, keyEquivalent: "")
        let sub = optionsMenu()
        if !unmeasured { sub.addItem(measureItem) }
        options.submenu = sub
        menu.addItem(options)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Spatialize", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        refreshMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshMenu() }
        RunLoop.main.add(timer, forMode: .common)
        menuRefresh = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        menuRefresh?.invalidate()
    }

    /// Updates the parts that can change while the menu is open.
    private func refreshMenu() {
        switchRow.show("Spatialize", status())
        switchRow.isOn = enabled
        if let output = OutputDevice.current {
            deviceRow.show(output.name, deviceDetail(output), symbol: deviceSymbol(output),
                           active: engine?.ioRunning == true && !bypass)
        } else {
            deviceRow.show("No Output Device", "", symbol: "speaker.slash.fill", active: false)
        }
        bypassItem.isEnabled = enabled
        setDetail(highQualityMicItem, highQualityMic.enabled ? highQualityMicDetail() : nil)
    }

    private func status() -> String {
        if measuring { return "Measuring…" }
        if !enabled { return "Off" }
        if targetIDs.isEmpty { return "No target apps" }
        guard let engine, engine.ioRunning else { return engineError ?? "Waiting for audio" }
        if bypass { return "Bypassed" }
        let names = Set(engine.playingBundleIDs).map(displayName).sorted()
        return "Spatializing \(names.joined(separator: ", "))"
    }

    private func deviceDetail(_ output: OutputDevice) -> String {
        guard let rate = streamFormat(output.id, kAudioObjectPropertyScopeOutput)?.mSampleRate else { return "" }
        let kHz = (rate / 1000).formatted(.number.precision(.fractionLength(0...1)))
        if output.isBluetooth, rate < 44_100 { return "\(kHz) kHz Call Mode" }
        guard highQualityMic.state == .on, let input = highQualityMic.inputID else { return "\(kHz) kHz Stereo" }
        let recording = uint32Prop(input, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
        return "\(kHz) kHz Stereo · \(recording ? "Mic in Use" : "Mic Ready")"
    }

    private func deviceSymbol(_ output: OutputDevice) -> String {
        guard output.isBluetooth else { return "speaker.wave.2.fill" }
        if output.name.contains("AirPods Max") { return "airpodsmax" }
        if output.name.contains("AirPods Pro") { return "airpodspro" }
        return output.name.contains("AirPods") ? "airpods" : "headphones"
    }

    private func item(_ title: String, _ action: Selector, on: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = on ? .on : .off
        return item
    }

    private func setDetail(_ item: NSMenuItem, _ text: String?) {
        if #available(macOS 14.4, *) {
            if item.subtitle != text { item.subtitle = text }
        } else {
            item.badge = text.map { NSMenuItemBadge(string: $0) }
        }
    }

    private func targetAppsMenu() -> NSMenu {
        let sub = NSMenu()
        let candidates = Set(Spatializer.runningAudioBundleIDs()).union(targetIDs)
            .filter { $0 != Bundle.main.bundleIdentifier && !$0.hasPrefix("com.apple.audio") }
        let entries = candidates
            .map { (id: $0, name: displayName($0)) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        for entry in entries {
            let app = item(entry.name, #selector(toggleTarget(_:)), on: targetIDs.contains(entry.id))
            app.representedObject = entry.id
            sub.addItem(app)
        }
        if entries.isEmpty {
            sub.addItem(NSMenuItem(title: "No audio apps detected", action: nil, keyEquivalent: ""))
        }
        return sub
    }

    private func optionsMenu() -> NSMenu {
        let sub = NSMenu()
        sub.addItem(item("Keep Balance Centered", #selector(toggleKeepBalanceCentered), on: keepBalanceCentered))
        sub.addItem(item("Launch at Login", #selector(toggleLaunchAtLogin), on: SMAppService.mainApp.status == .enabled))
        sub.addItem(.separator())
        sub.addItem(item("Reset Audio", #selector(resetAudio)))
        return sub
    }

    private func displayName(_ bundleID: String) -> String {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
            ?? (bundleID == "com.spotify.client" ? "Spotify" : bundleID)
    }

    private func highQualityMicDetail() -> String? {
        switch highQualityMic.state {
        case .on, .off: return nil
        case .switching: return "Switching…"
        case .waitingForPause: return "Pause audio to start"
        case .waitingForMic: return "Mic in use"
        case .blocked: return "Blocked by Bluetooth keyboard or mouse"
        case .unsupported: return "Not supported"
        case .failed: return "Couldn't switch"
        }
    }

    private func targetNames() -> String {
        let names = targetIDs.map(displayName)
        return names.count > 4 ? names.prefix(3).joined(separator: ", ") + ", +\(names.count - 3)" : names.joined(separator: ", ")
    }

    @objc private func toggleTarget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if let idx = targetIDs.firstIndex(of: id) {
            targetIDs.remove(at: idx)
        } else {
            targetIDs.append(id)
        }
        if targetIDs.isEmpty {
            engine?.stop()
        } else {
            scheduleRestart()
        }
    }

    @objc private func toggleEnabled() {
        enabled.toggle()
        if enabled {
            tryStart()
        } else {
            engine?.stop()
        }
        refreshMenu()
    }

    @objc private func resetAudio() {
        centerOutputBalance()
        enforceBuiltInMic()
        scheduleRestart()
    }

    @objc private func toggleBuiltInMic() {
        useBuiltInMic.toggle()
        if useBuiltInMic { setHighQualityMic(false) }
        resetAudio()
    }

    @objc private func toggleHighQualityMic() {
        setHighQualityMic(!highQualityMic.enabled)
        useBuiltInMic = !highQualityMic.enabled
        enforceBuiltInMic()
    }

    private func setHighQualityMic(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "highQualityMic")
        replaceExternalInput = on
        highQualityMic.enabled = on
    }

    @objc private func toggleBypass() {
        bypass.toggle()
    }

    @objc private func toggleKeepBalanceCentered() {
        keepBalanceCentered.toggle()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            showError("Launch at Login failed", error)
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    @objc private func measure() {
        Task { @MainActor in await runMeasurement() }
    }

    @MainActor private func runMeasurement() async {
        guard !measuring else { return }
        measuring = true
        engine?.stop()
        highQualityMic.paused = true  // call mode has no Spatial Audio to measure
        defer {
            measuring = false
            highQualityMic.paused = false
            tryStart()
        }

        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("spatialize-sweep.mov")
        do {
            try await Task.detached { try writeSweepMovie(to: movie) }.value
        } catch {
            return showError("Measurement failed", error)
        }
        // Playing makes Spatialize Stereo show up for this app in Control Center; the throwaway
        // tap raises the audio-capture permission prompt now instead of mid-measurement.
        let setup = try? launchSweepPlayer(movie, ["--setup"])
        _ = try? ProcessRecorder(audioProcess(pid: getpid()), frames: 1)
        let alert = NSAlert()
        alert.messageText = "Set Spatialize Stereo to Fixed"
        alert.informativeText = "Put your AirPods on and pause other audio. While this test sound plays, open Control Center → Sound and set Spatialize Stereo to Fixed for your AirPods."
        alert.addButton(withTitle: "Measure")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        let proceed = alert.runModal() == .alertFirstButtonReturn
        setup?.terminate()
        guard proceed else { return }

        do {
            let progress = showProgress(seconds: 2 + 2 * (passSeconds + 0.5))
            defer { progress.close() }
            try await Task.sleep(for: .seconds(2))  // switching the mode briefly reconfigures the output
            guard highQualityMic.state == .off else {
                throw SpatializerError(message: "An app is using the AirPods mic. Stop it and try again.")
            }
            // Read only now: the AirPods may have connected while the dialog was up.
            guard let output = OutputDevice.current else { throw SpatializerError(message: "No output device") }
            let fixed = try await recordPass(movie: movie, spatialize: true)
            let off = try await recordPass(movie: movie, spatialize: false)
            guard OutputDevice.current?.uid == output.uid else {
                throw SpatializerError(message: "The output changed while measuring. Try again.")
            }
            let irs = try extractIR(fixed: fixed, off: off)
            try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try irs.write(to: irURL(output.uid))
            loadEngine()
            NSSound(named: "Glass")?.play()  // the passes are silent, so mark the end
        } catch {
            showError("Measurement failed", error)
        }
    }

    /// Time-based, since the passes are silent and run a fixed length.
    private func showProgress(seconds: Double) -> NSWindow {
        let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 20, width: 300, height: 20))
        bar.isIndeterminate = false
        bar.maxValue = seconds
        bar.setAccessibilityLabel("Measuring Spatial Audio")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 60),
                            styleMask: .titled, backing: .buffered, defer: false)
        panel.title = "Measuring Spatial Audio"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false  // panels hide by default once focus returns to another app
        panel.level = .floating
        panel.contentView?.addSubview(bar)
        panel.center()
        panel.orderFrontRegardless()
        let start = Date()
        let ticker = Timer(timeInterval: 0.2, repeats: true) { [weak panel] timer in
            guard let panel, panel.isVisible else { return timer.invalidate() }
            bar.doubleValue = Date().timeIntervalSince(start)
        }
        RunLoop.main.add(ticker, forMode: .common)
        return panel
    }

    private func showError(_ title: String, _ error: Error) {
        let failed = NSAlert()
        failed.messageText = title
        failed.informativeText = error.localizedDescription
        NSApp.activate()
        failed.runModal()
    }
}

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--play-sweep" {
    runSweepPlayer(Array(CommandLine.arguments.dropFirst(2)))
}

let app = NSApplication.shared
let controller = AppController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
