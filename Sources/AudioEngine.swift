import CoreAudio
import Foundation

struct OutputDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    let streamCount: Int
    let isBluetooth: Bool
    var id: String { uid }
}

struct EngineError: LocalizedError {
    let errorDescription: String?
    init(_ what: String, _ status: OSStatus) {
        errorDescription = "\(what) failed (OSStatus \(status))"
    }
}

private let aggregateUIDPrefix = "audio-hub-"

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

private func readValue<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, default fallback: T) -> T {
    var addr = address(selector)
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
        guard streams > 0, !uid.hasPrefix(aggregateUIDPrefix) else { return nil }
        let transport = readValue(id, kAudioDevicePropertyTransportType, default: UInt32(0))
        return OutputDevice(
            uid: uid,
            name: readString(id, kAudioObjectPropertyName),
            streamCount: streams,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE
        )
    }
}

/// Captures all system audio and replays it on several outputs, each with its own delay.
final class Engine {
    static let maxDelayMs = 1000

    private static let ringFrames = 1 << 17
    // ponytail: fixed table, 32 output streams; allocate per start if anyone has more.
    private static let maxBuffers = 32
    private static let maxChirpFrames = 16384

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

    init() {
        chirp.initialize(repeating: 0, count: Self.maxChirpFrames)
        calibration.initialize(repeating: 0, count: 6)
        ring.initialize(repeating: 0, count: Self.ringFrames * 2)
        delayFrames.initialize(repeating: 0, count: Self.maxBuffers)
        bufferOwner.initialize(repeating: 0, count: Self.maxBuffers)
        bufferCount.initialize(to: 0)
        writeFrame.initialize(to: 0)
        peak.initialize(to: 0)
    }

    func start(devices: [OutputDevice], delaysMs: [Int]) throws {
        stop()
        do {
            try build(devices: devices, delaysMs: delaysMs)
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

    private func build(devices: [OutputDevice], delaysMs: [Int]) throws {
        let system = AudioObjectID(kAudioObjectSystemObject)

        // A muted global tap would also swallow what this process plays back, so it excludes itself.
        var pid = getpid()
        var ownProcess = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var translate = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var status = AudioObjectGetPropertyData(
            system, &translate, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &ownProcess)
        guard status == noErr, ownProcess != kAudioObjectUnknown else {
            throw EngineError("Finding own audio process", status)
        }

        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
        tapDescription.name = "Audio Hub"
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .mutedWhenTapped
        status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard status == noErr else { throw EngineError("Creating system audio tap", status) }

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
        for (index, ms) in delaysMs.enumerated() { setDelay(deviceIndex: index, ms: ms) }
        ring.update(repeating: 0, count: Self.ringFrames * 2)
        writeFrame.pointee = 0

        let ring = ring, delayFrames = delayFrames, bufferOwner = bufferOwner
        let bufferCount = bufferCount, writeFrame = writeFrame, peak = peak
        let chirp = chirp, calibration = calibration
        let mask = Self.ringFrames - 1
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
                for frame in 0..<outputFrames {
                    let slot = ((start + frame - delay) & mask) * 2
                    for channel in 0..<channels {
                        destination[frame * channels + channel] = channel < 2 ? ring[slot + channel] : 0
                    }
                }
            }
            writeFrame.pointee = start + frames
        }
        guard status == noErr else { throw EngineError("Creating audio callback", status) }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else { throw EngineError("Starting audio", status) }
    }
}
