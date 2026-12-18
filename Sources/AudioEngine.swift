import Accelerate
import AppKit
import AudioToolbox
import CoreAudio
import Foundation

struct OutputDevice: Identifiable, Equatable {
    let objectID: AudioObjectID
    let uid: String
    let name: String
    let streamCount: Int
    let isBluetooth: Bool
    var id: String { uid }
}

struct DeviceSettings {
    var delayMs: Int
    var gain: Float32
    var eqDB: [Double]
}

struct EngineError: LocalizedError {
    let errorDescription: String?
    init(_ what: String, _ status: OSStatus) {
        errorDescription = "\(what) failed (OSStatus \(status))"
    }
}

private let aggregateUIDPrefix = "audio-hub-"
// AVAudioEngine builds this aggregate while the microphone records for calibration; it is not a speaker.
private let micAggregateUIDPrefix = "CADefaultDeviceAggregate"

func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func readIDs(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> [AudioObjectID] {
    var addr = address(selector, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

private func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return "" }
    return (value?.takeRetainedValue() as String?) ?? ""
}

private func readValue<T>(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    default fallback: T
) -> T {
    var addr = address(selector, scope)
    var value = fallback
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0.baseAddress!)
    }
    return status == noErr ? value : fallback
}

func outputDevices() -> [OutputDevice] {
    readIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { id in
        let streams = readIDs(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).count
        let uid = readString(id, kAudioDevicePropertyDeviceUID)
        guard streams > 0, !uid.hasPrefix(aggregateUIDPrefix), !uid.hasPrefix(micAggregateUIDPrefix) else { return nil }
        let transport = readValue(id, kAudioDevicePropertyTransportType, default: UInt32(0))
        return OutputDevice(
            objectID: id,
            uid: uid,
            name: readString(id, kAudioObjectPropertyName),
            streamCount: streams,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
        )
    }
}

struct AudioApp: Identifiable, Equatable {
    /// Bundle identifier.
    let id: String
    let name: String
    let processes: [AudioObjectID]
}

// Private libSystem call. Browsers play from helper processes; this names the app that owns one.
@_silgen_name("responsibility_get_pid_responsible_for_pid")
private func responsiblePID(_ pid: pid_t) -> pid_t

/// Apps that have an audio connection open, each with every process that plays on its behalf.
func audioApps() -> [AudioApp] {
    var grouped: [String: (name: String, processes: [AudioObjectID])] = [:]
    for process in readIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
        let pid = readValue(process, kAudioProcessPropertyPID, default: pid_t(-1))
        guard pid > 0 else { continue }
        let owner = responsiblePID(pid)
        guard let app = NSRunningApplication(processIdentifier: owner > 0 ? owner : pid),
            app.activationPolicy == .regular, app.processIdentifier != getpid(),
            let bundleID = app.bundleIdentifier
        else { continue }
        grouped[bundleID, default: (app.localizedName ?? bundleID, [])].processes.append(process)
    }
    return grouped
        .map { AudioApp(id: $0.key, name: $0.value.name, processes: $0.value.processes.sorted()) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

func defaultOutputDevice() -> AudioObjectID {
    readValue(
        AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
        default: AudioObjectID(kAudioObjectUnknown))
}

/// The volume the Mac's volume keys move, 0...1; nil when the device has no volume control.
func systemVolume(of device: AudioObjectID) -> Float32? {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    var value: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
    return value
}

func setSystemVolume(_ volume: Float32, of device: AudioObjectID) {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    var value = min(max(volume, 0), 1)
    AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
}

func outputIsMuted(_ device: AudioObjectID) -> Bool {
    readValue(device, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, default: UInt32(0)) != 0
}

/// Five-band tone control: a low shelf, three peaks and a high shelf.
enum EQ {
    static let bandNames = ["150", "400", "1k", "2.5k", "5k"]
    static let frequencies = [150.0, 400.0, 1000.0, 2500.0, 5000.0]
    static let maxGainDB = 12.0
    static let flat = [Double](repeating: 0, count: bandNames.count)

    /// Normalised biquad [b0, b1, b2, a1, a2], from the RBJ Audio EQ Cookbook.
    static func coefficients(band: Int, gainDB: Double, sampleRate: Double) -> [Double] {
        let a = pow(10, gainDB / 40)
        let w = 2 * Double.pi * frequencies[band] / sampleRate
        let cosw = cos(w)
        let numerator: [Double]
        let denominator: [Double]
        if band > 0, band < bandNames.count - 1 {
            let alpha = sin(w) / (2 * 0.7)
            numerator = [1 + alpha * a, -2 * cosw, 1 - alpha * a]
            denominator = [1 + alpha / a, -2 * cosw, 1 - alpha / a]
        } else {
            // The low and high shelves are mirror images: only the sign of the cosine terms differs.
            let sign: Double = band == 0 ? 1 : -1
            let slope = 2 * a.squareRoot() * sin(w) / 2.0.squareRoot()
            numerator = [
                a * ((a + 1) - sign * (a - 1) * cosw + slope),
                2 * a * sign * ((a - 1) - sign * (a + 1) * cosw),
                a * ((a + 1) - sign * (a - 1) * cosw - slope),
            ]
            denominator = [
                (a + 1) + sign * (a - 1) * cosw + slope,
                -2 * sign * ((a - 1) + sign * (a + 1) * cosw),
                (a + 1) + sign * (a - 1) * cosw - slope,
            ]
        }
        return (numerator + denominator.dropFirst()).map { $0 / denominator[0] }
    }

    /// A flat band must pass audio untouched; +6 dB shelves must double their end of the spectrum only.
    static func selfTest() -> Bool {
        func gain(_ c: [Double], atNyquist: Bool) -> Double {
            let s: Double = atNyquist ? -1 : 1
            return (c[0] + s * c[1] + c[2]) / (1 + s * c[3] + c[4])
        }
        for band in bandNames.indices {
            let c = coefficients(band: band, gainDB: 0, sampleRate: 48000)
            guard abs(c[0] - 1) < 1e-12, abs(c[1] - c[3]) < 1e-12, abs(c[2] - c[4]) < 1e-12 else { return false }
        }
        let doubled = pow(10, 6.0 / 20)
        let low = coefficients(band: 0, gainDB: 6, sampleRate: 48000)
        let high = coefficients(band: bandNames.count - 1, gainDB: 6, sampleRate: 48000)
        return abs(gain(low, atNyquist: false) - doubled) < 1e-6 && abs(gain(low, atNyquist: true) - 1) < 1e-6
            && abs(gain(high, atNyquist: true) - doubled) < 1e-6 && abs(gain(high, atNyquist: false) - 1) < 1e-6
    }
}

/// Captures system audio, or one app's, and replays it on several outputs, each with its own delay, gain and EQ.
final class Engine {
    static let maxDelayMs = 1000

    private static let ringFrames = 1 << 17
    // ponytail: fixed table, 32 output streams; allocate per start if anyone has more.
    private static let maxBuffers = 32
    private static let maxChirpFrames = 16384
    private static let eqSetSize = EQ.bandNames.count * 5
    private static let eqStateSize = 2 * EQ.bandNames.count * 2

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Float64 = 48000

    // The audio thread must not lock or allocate: shared state is preallocated plain words
    // that live as long as the engine.
    private let ring = UnsafeMutablePointer<Float32>.allocate(capacity: ringFrames * 2)
    private let delayFrames = UnsafeMutablePointer<Int>.allocate(capacity: maxBuffers)
    private let bufferOwner = UnsafeMutablePointer<Int>.allocate(capacity: maxBuffers)
    private let bufferCount = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    private let writeFrame = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    private let peak = UnsafeMutablePointer<Float32>.allocate(capacity: 1)
    private let chirp = UnsafeMutablePointer<Float32>.allocate(capacity: maxChirpFrames)
    // [phase, startFrame, slotFrames, chirpFrames, slotCount, deviceCount];
    // phase: 0 off, 1 armed, 2 playing chirps, 3 finished.
    private let calibration = UnsafeMutablePointer<Int>.allocate(capacity: 6)
    // Per device, set from the UI.
    private let gains = UnsafeMutablePointer<Float32>.allocate(capacity: maxBuffers)
    // Per device: two coefficient sets (bands x [b0, b1, b2, a1, a2]); eqActiveSet names the live one.
    private let eqCoefficients = UnsafeMutablePointer<Double>.allocate(capacity: maxBuffers * 2 * eqSetSize)
    private let eqActiveSet = UnsafeMutablePointer<Int>.allocate(capacity: maxBuffers)
    // Per output buffer, touched only by the audio thread: the gain last applied, and the
    // filter memory (z1, z2) of every band of both channels.
    private let appliedGain = UnsafeMutablePointer<Float32>.allocate(capacity: maxBuffers)
    private let eqState = UnsafeMutablePointer<Double>.allocate(capacity: maxBuffers * eqStateSize)

    init() {
        ring.initialize(repeating: 0, count: Self.ringFrames * 2)
        delayFrames.initialize(repeating: 0, count: Self.maxBuffers)
        bufferOwner.initialize(repeating: 0, count: Self.maxBuffers)
        bufferCount.initialize(to: 0)
        writeFrame.initialize(to: 0)
        peak.initialize(to: 0)
        chirp.initialize(repeating: 0, count: Self.maxChirpFrames)
        calibration.initialize(repeating: 0, count: 6)
        gains.initialize(repeating: 1, count: Self.maxBuffers)
        appliedGain.initialize(repeating: 1, count: Self.maxBuffers)
        eqActiveSet.initialize(repeating: 0, count: Self.maxBuffers)
        eqState.initialize(repeating: 0, count: Self.maxBuffers * Self.eqStateSize)
        eqCoefficients.initialize(repeating: 0, count: Self.maxBuffers * 2 * Self.eqSetSize)
        // b0 = 1 makes every band a pass-through until real coefficients arrive.
        for band in 0..<(Self.maxBuffers * 2 * EQ.bandNames.count) { eqCoefficients[band * 5] = 1 }
    }

    /// `sourceProcesses` nil captures everything the Mac plays; otherwise only those processes.
    func start(devices: [OutputDevice], settings: [DeviceSettings], sourceProcesses: [AudioObjectID]?) throws {
        stop()
        do {
            try build(devices: devices, settings: settings, sourceProcesses: sourceProcesses)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        calibration[0] = 0
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    func setDelay(deviceIndex: Int, ms: Int) {
        guard deviceIndex < Self.maxBuffers else { return }
        let frames = Int(Double(min(max(ms, 0), Self.maxDelayMs)) * sampleRate / 1000)
        // Headroom so a delayed read never crosses the block being written.
        delayFrames[deviceIndex] = min(frames, Self.ringFrames - 16384)
    }

    func setGain(deviceIndex: Int, gain: Float32) {
        guard deviceIndex < Self.maxBuffers else { return }
        gains[deviceIndex] = min(max(gain, 0), 1)
    }

    func setEQ(deviceIndex: Int, gainsDB: [Double]) {
        guard deviceIndex < Self.maxBuffers else { return }
        // ponytail: two-slot swap instead of a lock. Two updates landing inside one audio
        // callback could tear a set for that block; use a lock-free queue if that is ever heard.
        let inactive = 1 - eqActiveSet[deviceIndex]
        let set = eqCoefficients + (deviceIndex * 2 + inactive) * Self.eqSetSize
        for band in EQ.bandNames.indices {
            let gainDB = band < gainsDB.count ? gainsDB[band] : 0
            let values = EQ.coefficients(band: band, gainDB: gainDB, sampleRate: sampleRate)
            for (index, value) in values.enumerated() { set[band * 5 + index] = value }
        }
        eqActiveSet[deviceIndex] = inactive
    }

    private static let spectrumFrames = 4096
    private let spectrumSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(spectrumFrames), .FORWARD)
    private let spectrumWindow = vDSP.window(
        ofType: Float.self, usingSequence: .hanningDenormalized, count: spectrumFrames, isHalfWindow: false)

    /// Levels 0...1 of the captured audio in `bandCount` log-spaced bands, for the analyser.
    func spectrum(bandCount: Int) -> [Float] {
        let count = Self.spectrumFrames
        guard let spectrumSetup, aggregateID != kAudioObjectUnknown else { return [] }
        let mask = Self.ringFrames - 1
        // Read without a lock: a block torn by the audio thread costs one odd frame of animation.
        let end = writeFrame.pointee
        var real = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let slot = ((end - count + index) & mask) * 2
            real[index] = (ring[slot] + ring[slot + 1]) * 0.5 * spectrumWindow[index]
        }
        let imaginary = [Float](repeating: 0, count: count)
        var outReal = [Float](repeating: 0, count: count)
        var outImaginary = [Float](repeating: 0, count: count)
        vDSP_DFT_Execute(spectrumSetup, real, imaginary, &outReal, &outImaginary)

        let lowest = 50.0
        let highest = min(16000.0, sampleRate / 2)
        return (0..<bandCount).map { band in
            let from = lowest * pow(highest / lowest, Double(band) / Double(bandCount))
            let to = lowest * pow(highest / lowest, Double(band + 1) / Double(bandCount))
            let first = Int(from * Double(count) / sampleRate)
            let last = min(max(first, Int(to * Double(count) / sampleRate) - 1), count / 2 - 1)
            var peak: Float = 0
            for bin in first...last { peak = max(peak, hypot(outReal[bin], outImaginary[bin])) }
            // After the window's gain a full-scale sine reads 0 dB; the bars span the 60 dB below it.
            let decibels = 20 * log10(max(peak * 4 / Float(count), 1e-6))
            return min(max((decibels + 60) / 60, 0), 1)
        }
    }

    func takePeak() -> Float32 {
        let value = peak.pointee
        peak.pointee = 0
        return value
    }

    /// Replaces playback with test chirps, one output per slot, until `calibrationFinished`.
    func startCalibration(deviceCount: Int) {
        let samples = Calibration.chirp(sampleRate: sampleRate).prefix(Self.maxChirpFrames)
        for (index, sample) in samples.enumerated() { chirp[index] = sample }
        calibration[2] = Int(Calibration.slotSeconds * sampleRate)
        calibration[3] = samples.count
        calibration[4] = deviceCount * Calibration.rounds
        calibration[5] = deviceCount
        // Written last: the audio thread starts reading the fields above once it sees this.
        calibration[0] = 1
    }

    var calibrationFinished: Bool { calibration[0] == 3 }

    func endCalibration() { calibration[0] = 0 }

    private func build(devices: [OutputDevice], settings: [DeviceSettings], sourceProcesses: [AudioObjectID]?) throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var pid = getpid()
        var status = noErr

        let tapDescription: CATapDescription
        if let sourceProcesses {
            tapDescription = CATapDescription(stereoMixdownOfProcesses: sourceProcesses)
        } else {
            // A muted global tap would also swallow what this process plays back, so it excludes itself.
            var ownProcess = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var translate = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
            status = AudioObjectGetPropertyData(
                system, &translate, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &ownProcess)
            guard status == noErr, ownProcess != kAudioObjectUnknown else {
                throw EngineError("Finding own audio process", status)
            }
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        }
        tapDescription.name = "Audio Hub"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .mutedWhenTapped
        status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard status == noErr else { throw EngineError("Creating audio tap", status) }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Audio Hub",
            kAudioAggregateDeviceUIDKey: "\(aggregateUIDPrefix)\(pid)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: devices[0].uid,
            kAudioAggregateDeviceSubDeviceListKey: devices.enumerated().map { index, device in
                [kAudioSubDeviceUIDKey: device.uid, kAudioSubDeviceDriftCompensationKey: index > 0] as [String: Any]
            },
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapDescription.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
                    as [String: Any]
            ],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr else { throw EngineError("Creating aggregate device", status) }

        sampleRate = readValue(aggregateID, kAudioDevicePropertyNominalSampleRate, default: Float64(48000))

        // Aggregate output buffers follow subdevice order, one buffer per stream.
        let owners = devices.enumerated()
            .flatMap { index, device in [Int](repeating: index, count: device.streamCount) }
            .prefix(Self.maxBuffers)
        for (bufferIndex, owner) in owners.enumerated() { bufferOwner[bufferIndex] = owner }
        bufferCount.pointee = owners.count
        for (index, setting) in settings.enumerated() {
            setDelay(deviceIndex: index, ms: setting.delayMs)
            setGain(deviceIndex: index, gain: setting.gain)
            setEQ(deviceIndex: index, gainsDB: setting.eqDB)
        }
        for (bufferIndex, owner) in owners.enumerated() { appliedGain[bufferIndex] = gains[owner] }
        eqState.update(repeating: 0, count: Self.maxBuffers * Self.eqStateSize)
        ring.update(repeating: 0, count: Self.ringFrames * 2)
        writeFrame.pointee = 0

        let ring = ring, delayFrames = delayFrames, bufferOwner = bufferOwner
        let bufferCount = bufferCount, writeFrame = writeFrame, peak = peak
        let chirp = chirp, calibration = calibration
        let gains = gains, appliedGain = appliedGain
        let eqCoefficients = eqCoefficients, eqActiveSet = eqActiveSet, eqState = eqState
        let mask = Self.ringFrames - 1
        let bandCount = EQ.bandNames.count
        let eqSetSize = Self.eqSetSize, eqStateSize = Self.eqStateSize
        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { _, inputData, _, outputData, _ in
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
            let outputs = UnsafeMutableAudioBufferListPointer(outputData)
            // The tap's stream comes after any input streams the subdevices bring.
            guard let tap = inputs.last, let source = tap.mData?.assumingMemoryBound(to: Float32.self) else { return }
            let inputChannels = Int(tap.mNumberChannels)
            guard inputChannels > 0 else { return }
            let frames = Int(tap.mDataByteSize) / (MemoryLayout<Float32>.size * inputChannels)
            let start = writeFrame.pointee

            var loudest = peak.pointee
            for frame in 0..<frames {
                let slot = ((start + frame) & mask) * 2
                let left = source[frame * inputChannels]
                let right = source[frame * inputChannels + min(1, inputChannels - 1)]
                ring[slot] = left
                ring[slot + 1] = right
                loudest = max(loudest, abs(left), abs(right))
            }
            peak.pointee = loudest

            if calibration[0] == 1 {
                calibration[1] = start
                calibration[0] = 2
            }
            let calibrationFrame = start - calibration[1]
            let slotFrames = calibration[2]
            // One silent slot after the last chirp lets the microphone catch its tail.
            if calibration[0] == 2, calibrationFrame >= (calibration[4] + 1) * slotFrames { calibration[0] = 3 }
            let playingChirps = calibration[0] == 2

            for (bufferIndex, buffer) in outputs.enumerated() {
                guard bufferIndex < bufferCount.pointee,
                    let destination = buffer.mData?.assumingMemoryBound(to: Float32.self)
                else { continue }
                let channels = Int(buffer.mNumberChannels)
                guard channels > 0 else { continue }
                let outputFrames = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * channels))
                let owner = bufferOwner[bufferIndex]
                if playingChirps {
                    for frame in 0..<outputFrames {
                        let position = calibrationFrame + frame
                        let slotIndex = position / slotFrames
                        let offset = position % slotFrames
                        let isOwnChirp =
                            slotIndex < calibration[4] && slotIndex % calibration[5] == owner
                            && offset < calibration[3]
                        let value: Float32 = isOwnChirp ? chirp[offset] : 0
                        for channel in 0..<channels {
                            destination[frame * channels + channel] = channel < 2 ? value : 0
                        }
                    }
                    continue
                }
                let delay = delayFrames[owner]
                let targetGain = gains[owner]
                var gain = appliedGain[bufferIndex]
                // Ramped across the block so a moved fader does not click.
                let gainStep = (targetGain - gain) / Float32(max(outputFrames, 1))
                let coefficients = eqCoefficients + (owner * 2 + eqActiveSet[owner]) * eqSetSize
                let state = eqState + bufferIndex * eqStateSize
                for frame in 0..<outputFrames {
                    let slot = ((start + frame - delay) & mask) * 2
                    gain += gainStep
                    for channel in 0..<channels {
                        guard channel < 2 else {
                            destination[frame * channels + channel] = 0
                            continue
                        }
                        var sample = Double(ring[slot + channel])
                        for band in 0..<bandCount {
                            let c = coefficients + band * 5
                            let z = state + (channel * bandCount + band) * 2
                            let filtered = c[0] * sample + z[0]
                            z[0] = c[1] * sample - c[3] * filtered + z[1]
                            z[1] = c[2] * sample - c[4] * filtered
                            sample = filtered
                        }
                        destination[frame * channels + channel] = Float32(sample) * gain
                    }
                }
                appliedGain[bufferIndex] = targetGain
            }
            writeFrame.pointee = start + frames
        }
        guard status == noErr else { throw EngineError("Creating audio callback", status) }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else { throw EngineError("Starting audio", status) }
    }
}
