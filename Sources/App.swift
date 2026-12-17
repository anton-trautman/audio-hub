import AVFoundation
import CoreAudio
import SwiftUI

final class HubModel: ObservableObject {
    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var selected: Set<String>
    @Published private(set) var delays: [String: Double]
    @Published private(set) var level: Float = 0
    @Published private(set) var error: String?

    private let engine = Engine()
    private let defaults = UserDefaults.standard
    private let logging = ProcessInfo.processInfo.environment["AUDIO_HUB_LOG"] != nil
    @Published private(set) var running: [OutputDevice] = []
    @Published private(set) var calibrating = false

    private enum CalibrationStage {
        case idle
        case waitingForMic(ticksLeft: Int)
        case playing(micStart: Int)
    }
    private var stage = CalibrationStage.idle
    private let mic = MicRecorder()
    private var timer: Timer?
    private var ticks = 0
    private var loggedPeak: Float = 0

    init() {
        selected = Set(defaults.stringArray(forKey: "selected") ?? [])
        delays = defaults.dictionary(forKey: "delays") as? [String: Double] ?? [:]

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

    func setSelected(_ uid: String, _ isOn: Bool) {
        if isOn { selected.insert(uid) } else { selected.remove(uid) }
        defaults.set(Array(selected), forKey: "selected")
        apply()
    }

    func setDelay(_ uid: String, _ ms: Double) {
        let ms = min(max(ms, 0), Double(Engine.maxDelayMs))
        delays[uid] = ms
        defaults.set(delays, forKey: "delays")
        if let index = running.firstIndex(where: { $0.uid == uid }) {
            engine.setDelay(deviceIndex: index, ms: Int(ms))
        }
    }

    private func reload() {
        devices = outputDevices()
        apply()
    }

    private func apply() {
        // A wired device makes a steadier clock master than a Bluetooth one, so it goes first.
        let active = devices.filter { selected.contains($0.uid) }.sorted { !$0.isBluetooth && $1.isBluetooth }
        guard active != running else { return }
        // Set before starting: creating the aggregate fires the device listener again.
        let interrupted = calibrating
        if interrupted { endCalibration(error: nil) }
        running = active
        engine.stop()
        error = interrupted ? "Outputs changed during calibration" : nil
        guard !active.isEmpty else { return log("stopped") }
        do {
            try engine.start(devices: active, delaysMs: active.map { Int(delays[$0.uid] ?? 0) })
            log("started: \(active.map(\.name))")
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
        }
        advanceCalibration()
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

struct ContentView: View {
    @ObservedObject var model: HubModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.devices) { device in
                HStack {
                    Toggle(
                        device.name,
                        isOn: Binding(
                            get: { model.selected.contains(device.uid) },
                            set: { model.setSelected(device.uid, $0) })
                    )
                    .toggleStyle(.checkbox)
                    .frame(width: 200, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { model.delays[device.uid] ?? 0 },
                            set: { model.setDelay(device.uid, $0) }),
                        in: 0...Double(Engine.maxDelayMs),
                        step: 1)
                    TextField(
                        "ms",
                        value: Binding(
                            get: { Int(model.delays[device.uid] ?? 0) },
                            set: { model.setDelay(device.uid, Double($0)) }),
                        format: .number
                    )
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        let step: Double = press.modifiers.contains(.shift) ? 10 : 1
                        let current = model.delays[device.uid] ?? 0
                        model.setDelay(device.uid, current + (press.key == .upArrow ? step : -step))
                        return .handled
                    }
                    Text("ms")
                }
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
        if CommandLine.arguments.contains("--selftest") { exit(Calibration.selfTest() ? 0 : 1) }
    }

    var body: some Scene {
        Window("Audio Hub", id: "main") {
            ContentView(model: model)
        }
        .windowResizability(.contentSize)
    }
}
