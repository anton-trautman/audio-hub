import AVFoundation
import CoreAudio
import SwiftUI

final class HubModel: ObservableObject {
    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var selected: Set<String>
    @Published private(set) var delays: [String: Double]
    /// Each output's level relative to the master; 1 plays at the master's own level.
    @Published private(set) var ratios: [String: Double]
    @Published private(set) var defaultUID = ""
    @Published private(set) var eqs: [String: [Double]]
    @Published private(set) var master: Float32 = 0
    @Published private(set) var muted = false
    @Published private(set) var level: Float = 0
    @Published private(set) var error: String?
    @Published private(set) var running: [OutputDevice] = []
    @Published private(set) var calibrating = false
    @Published private(set) var apps: [AudioApp] = []
    /// Bundle identifier of the app to capture; empty captures the whole system.
    @Published private(set) var source: String

    private var sourceName: String
    private var appliedDevices: [OutputDevice] = []
    private var appliedProcesses: [AudioObjectID]?

    private enum CalibrationStage {
        case idle
        case waitingForMic(ticksLeft: Int)
        case playing(micStart: Int)
    }

    private let engine = Engine()
    private let defaults = UserDefaults.standard
    private let logging = ProcessInfo.processInfo.environment["AUDIO_HUB_LOG"] != nil
    private var stage = CalibrationStage.idle
    private let mic = MicRecorder()
    private var mirroredVolume: Float32?
    private var timer: Timer?
    private var ticks = 0
    private var loggedPeak: Float = 0

    init() {
        selected = Set(defaults.stringArray(forKey: "selected") ?? [])
        delays = defaults.dictionary(forKey: "delays") as? [String: Double] ?? [:]
        ratios = defaults.dictionary(forKey: "volumes") as? [String: Double] ?? [:]
        eqs = defaults.dictionary(forKey: "eqs") as? [String: [Double]] ?? [:]
        source = defaults.string(forKey: "source") ?? ""
        sourceName = defaults.string(forKey: "sourceName") ?? ""
        apps = audioApps()

        var devicesAddress = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main) {
            [weak self] _, _ in self?.reload()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        reload()
        if ProcessInfo.processInfo.environment["AUDIO_HUB_CALIBRATE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.calibrate() }
        }
    }

    /// The level an output plays at, as its fader shows it.
    func volume(_ uid: String) -> Double { min(Double(master) * ratio(uid), 1) }
    func eq(_ uid: String) -> [Double] { eqs[uid] ?? EQ.flat }

    /// The picker's apps; a chosen app that is not playing stays listed so the choice is visible.
    var sourceChoices: [AudioApp] {
        guard !source.isEmpty, !apps.contains(where: { $0.id == source }) else { return apps }
        return apps + [AudioApp(id: source, name: "\(sourceName) (not playing)", processes: [])]
    }

    var waitingForSource: Bool { appliedProcesses?.isEmpty == true && !appliedDevices.isEmpty }

    func setSource(_ bundleID: String) {
        source = bundleID
        sourceName = apps.first { $0.id == bundleID }?.name ?? sourceName
        defaults.set(source, forKey: "source")
        defaults.set(sourceName, forKey: "sourceName")
        apply()
    }

    func setSelected(_ uid: String, _ isOn: Bool) {
        if isOn { selected.insert(uid) } else { selected.remove(uid) }
        defaults.set(Array(selected), forKey: "selected")
        apply()
    }

    func setDelay(_ uid: String, _ ms: Double) {
        let ms = min(max(ms, 0), Double(Engine.maxDelayMs))
        delays[uid] = ms
        defaults.set(delays, forKey: "delays")
        if let index = runningIndex(uid) { engine.setDelay(deviceIndex: index, ms: Int(ms)) }
    }

    func setVolume(_ uid: String, _ position: Double) {
        let level = min(max(position, 0), 1)
        // The default output's level is the master itself.
        guard uid != defaultUID else { return setMaster(Float32(level)) }
        // Floor and cap keep the ratio finite when the master sits at zero.
        ratios[uid] = min(level / max(Double(master), 0.01), 100)
        defaults.set(ratios, forKey: "volumes")
        mirroredVolume = nil
    }

    func setEQ(_ uid: String, band: Int, dB: Double) {
        var bands = eq(uid)
        bands[band] = min(max(dB, -EQ.maxGainDB), EQ.maxGainDB)
        storeEQ(uid, bands)
    }

    func resetEQ(_ uid: String) { storeEQ(uid, EQ.flat) }

    /// Moves the same volume the Mac's volume keys move.
    func setMaster(_ value: Float32) {
        master = value
        setSystemVolume(value, of: defaultOutputDevice())
    }

    func calibrate() {
        guard running.count > 1, !calibrating else { return }
        calibrating = true
        error = nil
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                guard granted else { return self.endCalibration(error: "Microphone access was denied") }
                do {
                    try self.mic.start()
                    self.stage = .waitingForMic(ticksLeft: 30)
                } catch {
                    self.endCalibration(error: "Microphone failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func runningIndex(_ uid: String) -> Int? { running.firstIndex { $0.uid == uid } }

    private func ratio(_ uid: String) -> Double { uid == defaultUID ? 1 : ratios[uid] ?? 1 }

    private func storeEQ(_ uid: String, _ bands: [Double]) {
        eqs[uid] = bands
        defaults.set(eqs, forKey: "eqs")
        if let index = runningIndex(uid) { engine.setEQ(deviceIndex: index, gainsDB: bands) }
    }

    private func reload() {
        devices = outputDevices()
        apply()
    }

    private func apply() {
        // A wired device makes a steadier clock master than a Bluetooth one, so it goes first.
        let active = devices.filter { selected.contains($0.uid) }.sorted { !$0.isBluetooth && $1.isBluetooth }
        // An app's helper processes come and go; the tap is rebuilt whenever the set changes.
        let processes = source.isEmpty ? nil : apps.first { $0.id == source }?.processes ?? []
        guard active != appliedDevices || processes != appliedProcesses else { return }
        let interrupted = calibrating
        if interrupted { endCalibration(error: nil) }
        // Set before starting: creating the aggregate fires the device listener again.
        appliedDevices = active
        appliedProcesses = processes
        // A tap on no processes captures nothing, so the engine waits until the app opens audio.
        let playable = processes?.isEmpty == true ? [] : active
        running = playable
        mirroredVolume = nil
        engine.stop()
        error = interrupted ? "Outputs changed during calibration" : nil
        guard !playable.isEmpty else { return log("stopped") }
        do {
            let settings = active.map {
                DeviceSettings(delayMs: Int(delays[$0.uid] ?? 0), gain: 1, eqDB: eq($0.uid))
            }
            try engine.start(devices: active, settings: settings, sourceProcesses: processes)
            log("started: \(active.map(\.name)) source: \(source.isEmpty ? "system" : source) \(processes ?? [])")
        } catch {
            self.error = error.localizedDescription
            log("start failed: \(error.localizedDescription)")
        }
    }

    private func tick() {
        level = running.isEmpty ? 0 : engine.takePeak()
        loggedPeak = max(loggedPeak, level)
        ticks += 1
        if ticks % 10 == 0 {
            if !running.isEmpty { log("peak \(loggedPeak)") }
            loggedPeak = 0
            let current = audioApps()
            if current != apps {
                apps = current
                log("apps: \(current.map { "\($0.id) \($0.processes)" })")
                apply()
            }
        }
        followSystemVolume()
        advanceCalibration()
    }

    private func followSystemVolume() {
        let defaultDevice = defaultOutputDevice()
        guard let volume = systemVolume(of: defaultDevice) else { return }
        let isMuted = outputIsMuted(defaultDevice)
        if abs(volume - master) > 0.0005 { master = volume }
        if isMuted != muted { muted = isMuted }

        let uid = devices.first { $0.objectID == defaultDevice }?.uid ?? ""
        if uid != defaultUID { defaultUID = uid }

        // The Mac's volume keys move only the default output; the other playing outputs
        // follow it, each keeping its own ratio to the master.
        let effective = isMuted ? 0 : volume
        guard effective != mirroredVolume else { return }
        mirroredVolume = effective
        for output in running where output.objectID != defaultDevice {
            setSystemVolume(Float32(min(Double(effective) * ratio(output.uid), 1)), of: output.objectID)
        }
        if !running.isEmpty { log("master \(effective)") }
    }

    private func advanceCalibration() {
        switch stage {
        case .idle:
            return
        case .waitingForMic(let ticksLeft):
            // Chirps start only once the microphone is delivering, so none is played unheard.
            let recorded = mic.count
            if recorded > 0 {
                engine.startCalibration(deviceCount: running.count)
                stage = .playing(micStart: recorded)
            } else if ticksLeft == 0 {
                endCalibration(error: "Microphone delivered no audio")
            } else {
                stage = .waitingForMic(ticksLeft: ticksLeft - 1)
            }
        case .playing(let micStart):
            guard engine.calibrationFinished else { return }
            let recording = mic.stop()
            defer { log("calibration slots: \(Calibration.lastSlotReport)") }
            do {
                let arrivals = try Calibration.arrivals(
                    recording: recording, micStart: micStart, sampleRate: mic.sampleRate, deviceCount: running.count)
                let latest = arrivals.max() ?? 0
                for (device, arrival) in zip(running, arrivals) {
                    setDelay(device.uid, (latest - arrival).rounded())
                }
                log("calibration arrivals ms: \(zip(running, arrivals).map { "\($0.name) \(Int($1.rounded()))" })")
                endCalibration(error: nil)
            } catch CalibrationError.notHeard(let device) {
                endCalibration(error: "Could not hear \(running[device].name) — raise its volume and retry")
            } catch {
                endCalibration(error: "Calibration recording was too short")
            }
        }
    }

    private func endCalibration(error message: String?) {
        _ = mic.stop()
        engine.endCalibration()
        stage = .idle
        calibrating = false
        error = message
        if let message { log("calibration failed: \(message)") }
    }

    private func log(_ message: String) {
        guard logging else { return }
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    }
}

private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded())) %" }

struct DeviceStrip: View {
    @ObservedObject var model: HubModel
    let device: OutputDevice

    var body: some View {
        let uid = device.uid
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                device.name,
                isOn: Binding(get: { model.selected.contains(uid) }, set: { model.setSelected(uid, $0) })
            )
            .toggleStyle(.checkbox)
            .fontWeight(.semibold)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Delay")
                    Slider(
                        value: Binding(get: { model.delays[uid] ?? 0 }, set: { model.setDelay(uid, $0) }),
                        in: 0...Double(Engine.maxDelayMs),
                        step: 1)
                    HStack(spacing: 4) {
                        TextField(
                            "ms",
                            value: Binding(
                                get: { Int(model.delays[uid] ?? 0) }, set: { model.setDelay(uid, Double($0)) }),
                            format: .number
                        )
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                            let step: Double = press.modifiers.contains(.shift) ? 10 : 1
                            let current = model.delays[uid] ?? 0
                            model.setDelay(uid, current + (press.key == .upArrow ? step : -step))
                            return .handled
                        }
                        Text("ms")
                    }
                }
                GridRow {
                    Text("Volume")
                    Slider(value: Binding(get: { model.volume(uid) }, set: { model.setVolume(uid, $0) }), in: 0...1)
                    Text(percent(model.volume(uid))).monospacedDigit()
                }
            }

            DisclosureGroup("EQ") {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    ForEach(EQ.bandNames.indices, id: \.self) { band in
                        GridRow {
                            Text("\(EQ.bandNames[band]) \(Int(EQ.frequencies[band])) Hz")
                            Slider(
                                value: Binding(
                                    get: { model.eq(uid)[band] }, set: { model.setEQ(uid, band: band, dB: $0) }),
                                in: -EQ.maxGainDB...EQ.maxGainDB,
                                step: 0.5)
                            Text(String(format: "%+.1f dB", model.eq(uid)[band])).monospacedDigit()
                        }
                    }
                }
                Button("Flat") { model.resetEQ(uid) }
                    .disabled(model.eq(uid) == EQ.flat)
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: HubModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(selection: Binding(get: { model.source }, set: { model.setSource($0) })) {
                Text("Whole system").tag("")
                Divider()
                ForEach(model.sourceChoices) { app in Text(app.name).tag(app.id) }
            } label: {
                Text("Source").fontWeight(.semibold)
            }
            Text(
                model.source.isEmpty
                    ? "Everything the Mac plays goes to the ticked outputs, notification sounds included."
                    : model.waitingForSource
                        ? "Waiting for the app to open audio. Other sound plays as usual."
                        : "Only this app goes to the ticked outputs. Other sound plays as usual."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider()
            HStack {
                Text("Master").fontWeight(.semibold)
                Slider(value: Binding(get: { Double(model.master) }, set: { model.setMaster(Float32($0)) }), in: 0...1)
                Text(model.muted ? "muted" : percent(Double(model.master))).monospacedDigit()
            }
            Text("Follows the Mac's volume keys and moves every ticked output with it, keeping their balance.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            ForEach(model.devices) { device in
                DeviceStrip(model: model, device: device)
            }
            if model.devices.isEmpty { Text("No output devices found") }
            Divider()
            HStack {
                Text("Signal")
                ProgressView(value: Double(min(model.level, 1)))
            }
            HStack {
                Button(model.calibrating ? "Calibrating…" : "Calibrate with microphone") { model.calibrate() }
                    .disabled(model.calibrating || model.running.count < 2)
                Text("Plays test chirps on each selected output. Keep the room quiet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
        .frame(width: 560)
    }
}

@main
struct AudioHubApp: App {
    @StateObject private var model = HubModel()

    init() {
        if CommandLine.arguments.contains("--selftest") {
            exit(Calibration.selfTest() && EQ.selfTest() ? 0 : 1)
        }
    }

    var body: some Scene {
        Window("Audio Hub", id: "main") {
            ContentView(model: model)
        }
        .windowResizability(.contentSize)
    }
}
