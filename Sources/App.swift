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

        // Earlier versions ignored the default output's saved ratio; a stale one would shift every level.
        if !defaults.bool(forKey: "defaultHasRatio") {
            let device = defaultOutputDevice()
            if let uid = outputDevices().first(where: { $0.objectID == device })?.uid { ratios[uid] = nil }
            defaults.set(ratios, forKey: "volumes")
            defaults.set(true, forKey: "defaultHasRatio")
        }

        var devicesAddress = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main) {
            [weak self] _, _ in self?.reload()
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        // Common modes: the default one stands still while a fader is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        reload()
        if ProcessInfo.processInfo.environment["AUDIO_HUB_CALIBRATE"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.calibrate() }
        }
    }

    /// An output's share of the master, as its fader shows it; it plays at the master times this.
    func share(_ uid: String) -> Double { min(ratios[uid] ?? 1, 1) }
    func eq(_ uid: String) -> [Double] {
        guard let bands = eqs[uid] else { return EQ.flat }
        // Settings saved by the three-band versions: low, mid, high.
        return bands.count == 3 ? [bands[0], 0, bands[1], 0, bands[2]] : bands
    }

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
        ratios[uid] = min(max(position, 0), 1)
        defaults.set(ratios, forKey: "volumes")
        applyGains()
        pushVolumes()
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
        pushVolumes()
    }

    /// Sets every other playing output to the master times its share, at once: a fader that
    /// waits for the next poll is heard as a jump.
    private func pushVolumes() {
        let defaultDevice = defaultOutputDevice()
        let effective = muted ? 0 : master
        mirroredVolume = effective
        for output in running where output.objectID != defaultDevice {
            setSystemVolume(Float32(Double(effective) * share(output.uid)), of: output.objectID)
        }
    }

    /// The default output's volume is the master itself, so its share is applied to its samples
    /// instead; every other output gets its share through its own hardware volume.
    private func gain(_ output: OutputDevice) -> Float32 {
        output.objectID == defaultOutputDevice() ? Float32(share(output.uid)) : 1
    }

    private func applyGains() {
        for (index, output) in running.enumerated() { engine.setGain(deviceIndex: index, gain: gain(output)) }
    }

    func spectrum(bandCount: Int) -> [Float] { running.isEmpty ? [] : engine.spectrum(bandCount: bandCount) }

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
                DeviceSettings(delayMs: Int(delays[$0.uid] ?? 0), gain: gain($0), eqDB: eq($0.uid))
            }
            try engine.start(devices: active, settings: settings, sourceProcesses: processes)
            log("started: \(active.map(\.name)) source: \(source.isEmpty ? "system" : source) \(processes ?? [])")
        } catch {
            self.error = error.localizedDescription
            log("start failed: \(error.localizedDescription)")
        }
    }

    private func tick() {
        let level = running.isEmpty ? 0 : engine.takePeak()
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
        if uid != defaultUID {
            defaultUID = uid
            // The old default goes back to hardware volume and the new one to sample gain.
            mirroredVolume = nil
            applyGains()
        }

        // The Mac's volume keys move only the default output; the other playing outputs
        // follow it, each keeping its own share of the master.
        let effective = isMuted ? 0 : master
        guard effective != mirroredVolume else { return }
        pushVolumes()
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

extension View {
    /// The pointing hand over anything clickable.
    @ViewBuilder func pointer() -> some View {
        if #available(macOS 15, *) {
            pointerStyle(.link)
        } else {
            onHover { $0 ? NSCursor.pointingHand.push() : NSCursor.pop() }
        }
    }

    /// The frame every strip sits in, as tall as its tallest block.
    func card() -> some View {
        padding(12)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: 12).fill(.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
    }

    /// Tab stops here whatever the system's keyboard-navigation setting says: macOS skips
    /// everything but text fields by default.
    func tabStop() -> some View { focusable(interactions: .edit) }

    /// A click target that Tab also reaches; Space and Return press it.
    func pressable(_ action: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .onTapGesture(perform: action)
            .tabStop()
            .onKeyPress(keys: [.space, .return]) { _ in
                action()
                return .handled
            }
            .pointer()
    }
}

/// A mixer fader: a vertical track with a bar for a thumb, filled from `origin` to the value.
struct Fader: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// Where the fill starts: the bottom for a level, the middle for a boost or cut.
    let origin: Double
    /// What one arrow key moves it by.
    let step: Double

    private static let thumb = CGSize(width: 20, height: 8)

    private func offset(_ level: Double, in height: CGFloat) -> CGFloat {
        let fraction = (level - range.lowerBound) / (range.upperBound - range.lowerBound)
        return Self.thumb.height / 2 + (height - Self.thumb.height) * (1 - fraction)
    }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let middle = geometry.size.width / 2
            let at = offset(value, in: height)
            let zero = offset(origin, in: height)
            ZStack {
                Capsule().fill(.quaternary).frame(width: 4).padding(.vertical, Self.thumb.height / 2)
                if origin > range.lowerBound {
                    Rectangle().fill(.tertiary).frame(width: 14, height: 1).position(x: middle, y: zero)
                }
                Capsule().fill(.tint)
                    .frame(width: 4, height: abs(at - zero))
                    .position(x: middle, y: (at + zero) / 2)
                RoundedRectangle(cornerRadius: 3).fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                    .frame(width: Self.thumb.width, height: Self.thumb.height)
                    .position(x: middle, y: at)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { drag in
                    let fraction = 1 - (drag.location.y - Self.thumb.height / 2) / (height - Self.thumb.height)
                    value = range.lowerBound + min(max(fraction, 0), 1) * (range.upperBound - range.lowerBound)
                })
        }
        .tabStop()
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let delta = (press.key == .upArrow ? step : -step) * (press.modifiers.contains(.shift) ? 10 : 1)
            value = min(max(value + delta, range.lowerBound), range.upperBound)
            return .handled
        }
        .pointer()
        .accessibilityRepresentation { Slider(value: $value, in: range) }
    }
}

/// Every column in a card has this shape, so the panels come out the same height:
/// a readout line, the control, a caption line.
struct FaderColumn: View {
    let readout: String
    let caption: String
    let fader: Fader

    static let width: CGFloat = 40
    static let readoutHeight: CGFloat = 16
    static let controlHeight: CGFloat = 76
    static let captionHeight: CGFloat = 14

    var body: some View {
        VStack(spacing: 4) {
            Text(readout).font(.caption).monospacedDigit().frame(height: Self.readoutHeight)
            fader.frame(width: 28, height: Self.controlHeight)
            Text(caption).font(.caption2).foregroundStyle(.secondary).frame(height: Self.captionHeight)
        }
        .frame(width: Self.width)
    }
}

/// A number with plus above and minus below; the number itself stays typeable. As tall as
/// a FaderColumn, so its panel lines up with the faders'.
struct DelayStepper: View {
    let value: Int
    let set: (Double) -> Void
    let step: (Double) -> Void
    @State private var text = ""

    private func button(_ symbol: String, _ direction: Double) -> some View {
        Button {
            step(direction * (NSEvent.modifierFlags.contains(.shift) ? 10 : 1))
        } label: {
            Image(systemName: symbol)
                .fontWeight(.semibold)
                .foregroundStyle(.tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(.tint.opacity(0.2)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .pointer()
    }

    var body: some View {
        VStack(spacing: 4) {
            VStack(spacing: 0) {
                button("plus", 1)
                TextField("ms", text: $text)
                    .textFieldStyle(.plain)
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .frame(maxHeight: .infinity)
                    // Held to digits within the engine's range as it is typed: a number formatter
                    // only checks on Return, and a long entry runs out of the panel.
                    .onChange(of: text) { _, typed in
                        let entered = min(Int(typed.filter(\.isWholeNumber).prefix(5)) ?? 0, Engine.maxDelayMs)
                        if String(entered) != typed { text = String(entered) }
                        if entered != value { set(Double(entered)) }
                    }
                    .onChange(of: value, initial: true) { _, current in
                        if Int(text) != current { text = String(current) }
                    }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        step((press.key == .upArrow ? 1 : -1) * (press.modifiers.contains(.shift) ? 10 : 1))
                        return .handled
                    }
                button("minus", -1)
            }
            .frame(height: FaderColumn.readoutHeight + 4 + FaderColumn.controlHeight)
            Text("ms").font(.caption2).foregroundStyle(.secondary).frame(height: FaderColumn.captionHeight)
        }
        .frame(width: FaderColumn.width)
    }
}

struct DeviceStrip: View {
    @ObservedObject var model: HubModel
    let device: OutputDevice

    private func panel(
        _ title: String, @ViewBuilder accessory: () -> some View = { EmptyView() }, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                accessory()
            }
            .frame(height: 16)
            .padding(.horizontal, 4)
            HStack(spacing: 0) { content() }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.06)))
        }
        .fixedSize()
    }

    private func status(isOn: Bool, isPlaying: Bool) -> String {
        let state = isPlaying ? "Playing" : isOn ? "Waiting" : "Off"
        let kind = [device.uid == model.defaultUID ? "Default" : nil, device.isBluetooth ? "Bluetooth" : nil]
        return ([state] + kind.compactMap { $0 }).joined(separator: " · ")
    }

    private func decibels(_ value: Double) -> String { value == 0 ? "0" : String(format: "%+g", value) }

    var body: some View {
        let uid = device.uid
        let isOn = model.selected.contains(uid)
        let isPlaying = model.running.contains(device)
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text(status(isOn: isOn, isPlaying: isPlaying))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(height: 16)
                    // The title's gap plus the panels' inner padding: the name starts where their readouts do.
                    .padding(.bottom, 12)
                Text(device.name).font(.headline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Toggle(device.name, isOn: Binding(get: { isOn }, set: { model.setSelected(uid, $0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tabStop()
                    .onKeyPress(keys: [.space, .return]) { _ in
                        model.setSelected(uid, !isOn)
                        return .handled
                    }
                    .pointer()
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Group {
                panel("Delay") {
                    DelayStepper(
                        value: Int(model.delays[uid] ?? 0),
                        set: { model.setDelay(uid, $0) },
                        // Read at the moment of the step: a held button repeats faster than the view rebuilds.
                        step: { model.setDelay(uid, (model.delays[uid] ?? 0) + $0) })
                }
                panel("Volume") {
                    FaderColumn(
                        readout: percent(model.share(uid)),
                        caption: "Share",
                        fader: Fader(
                            value: Binding(get: { model.share(uid) }, set: { model.setVolume(uid, $0) }),
                            range: 0...1, origin: 0, step: 0.01))
                }
                panel("EQ") {
                    let isFlat = model.eq(uid) == EQ.flat
                    Text("Flat")
                        .font(.caption)
                        .foregroundStyle(isFlat ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                        .pressable { model.resetEQ(uid) }
                        .disabled(isFlat)
                        .accessibilityAddTraits(.isButton)
                } content: {
                    ForEach(EQ.bandNames.indices, id: \.self) { band in
                        FaderColumn(
                            readout: decibels(model.eq(uid)[band]),
                            caption: EQ.bandNames[band],
                            fader: Fader(
                                value: Binding(
                                    get: { model.eq(uid)[band] },
                                    set: { model.setEQ(uid, band: band, dB: ($0 * 2).rounded() / 2) }),
                                range: -EQ.maxGainDB...EQ.maxGainDB, origin: 0, step: 0.5)
                        )
                        .help("\(Int(EQ.frequencies[band])) Hz")
                    }
                }
            }
            .opacity(isOn ? 1 : 0.55)
        }
        .card()
    }
}

/// Winamp-style analyser: bars drop back slowly and each leaves a peak cap falling behind it.
final class SpectrumMeter: ObservableObject {
    static let bandCount = 48

    @Published private(set) var bars = [Float](repeating: 0, count: bandCount)
    @Published private(set) var caps = [Float](repeating: 0, count: bandCount)
    private var timer: Timer?

    func start(_ read: @escaping () -> [Float]) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.step(read()) }
        // Common modes: the default one stands still while a fader is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func step(_ levels: [Float]) {
        var bars = bars
        var caps = caps
        for band in bars.indices {
            bars[band] = max(band < levels.count ? levels[band] : 0, bars[band] - 0.06)
            caps[band] = max(bars[band], caps[band] - 0.012)
        }
        // Silence settles to all zeros and then stops redrawing.
        guard bars != self.bars || caps != self.caps else { return }
        self.bars = bars
        self.caps = caps
    }
}

struct SpectrumView: View {
    @ObservedObject var meter: SpectrumMeter

    var body: some View {
        Canvas { context, size in
            let count = meter.bars.count
            let gap: CGFloat = 3
            let width = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
            // The colour belongs to the height, not to the bar: every bar is cut from the same gradient.
            let shading = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [.green, .yellow, .red]),
                startPoint: CGPoint(x: 0, y: size.height), endPoint: .zero)
            for band in 0..<count {
                let x = CGFloat(band) * (width + gap)
                let height = size.height * CGFloat(meter.bars[band])
                context.fill(Path(CGRect(x: x, y: size.height - height, width: width, height: height)), with: shading)
                let cap = min(size.height * (1 - CGFloat(meter.caps[band])), size.height - 2)
                context.fill(Path(CGRect(x: x, y: cap, width: width, height: 2)), with: .color(.white.opacity(0.7)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.35)))
        .accessibilityLabel("Signal spectrum")
    }
}

/// The master's card: its fader on the left, the source's spectrum on the right.
struct MasterStrip: View {
    @ObservedObject var model: HubModel
    let meter: SpectrumMeter

    private func title(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).frame(height: 16).padding(.horizontal, 4)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                title("Master")
                FaderColumn(
                    readout: model.muted ? "muted" : percent(Double(model.master)),
                    caption: "Level",
                    fader: Fader(
                        value: Binding(get: { Double(model.master) }, set: { model.setMaster(Float32($0)) }),
                        range: 0...1, origin: 0, step: 0.01)
                )
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.06)))
            }
            .fixedSize()
            .help("Follows the Mac's volume keys and moves every active output with it, keeping their shares.")

            VStack(alignment: .leading, spacing: 4) {
                title("Signal")
                SpectrumView(meter: meter)
            }
        }
        .card()
    }
}

struct ContentView: View {
    @ObservedObject var model: HubModel
    @State private var listHeight: CGFloat = 0
    @StateObject private var meter = SpectrumMeter()

    // ponytail: the 340 is the rest of the window measured by eye; measure it if the layout grows.
    private static let maxListHeight = max(300, (NSScreen.main?.visibleFrame.height ?? 900) - 340)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker(selection: Binding(get: { model.source }, set: { model.setSource($0) })) {
                    Text("Whole system").tag("")
                    Divider()
                    ForEach(model.sourceChoices) { app in Text(app.name).tag(app.id) }
                } label: {
                    Text("Source").fontWeight(.semibold)
                }
                .fixedSize()
                .tabStop()
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    let ids = [""] + model.sourceChoices.map(\.id)
                    let index = (ids.firstIndex(of: model.source) ?? 0) + (press.key == .downArrow ? 1 : -1)
                    if ids.indices.contains(index) { model.setSource(ids[index]) }
                    return .handled
                }
                .pointer()
                Spacer()
                Button(model.calibrating ? "Calibrating…" : "Calibrate") { model.calibrate() }
                    .disabled(model.calibrating || model.running.count < 2)
                    .tabStop()
                    .onKeyPress(keys: [.space, .return]) { _ in
                        model.calibrate()
                        return .handled
                    }
                    .pointer()
                    .help("Plays test chirps on each active output and sets the delays by microphone. Keep the room quiet.")
            }
            Text(
                model.source.isEmpty
                    ? "Everything the Mac plays goes to the active outputs, notification sounds included."
                    : model.waitingForSource
                        ? "Waiting for the app to open audio. Other sound plays as usual."
                        : "Only this app goes to the active outputs. Other sound plays as usual."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            MasterStrip(model: model, meter: meter)
                .onAppear { meter.start { model.spectrum(bandCount: SpectrumMeter.bandCount) } }
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(model.devices) { device in DeviceStrip(model: model, device: device) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            }
            .frame(height: min(listHeight, Self.maxListHeight))
            if model.devices.isEmpty { Text("No output devices found") }
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
        .frame(width: 560)
        // Otherwise the first delay field opens focused, with its ring on.
        .onAppear { DispatchQueue.main.async { NSApp.windows.first?.makeFirstResponder(nil) } }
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
