import AVFoundation
import Accelerate

enum CalibrationError: Error {
    case recordingTooShort
    case notHeard(device: Int)
}

/// Test chirps are played on one output per slot, round-robin; the microphone recording is then
/// matched against the chirp to find when each output's sound arrived.
enum Calibration {
    // A slot must outlast the slowest output's latency plus the microphone's delivery lag.
    static let slotSeconds = 0.8
    static let rounds = 3
    static let chirpSeconds = 0.05

    static func chirp(sampleRate: Double) -> [Float] {
        let count = Int(chirpSeconds * sampleRate)
        return (0..<count).map { index in
            let time = Double(index) / sampleRate
            let phase = 2 * Double.pi * (1000 * time + 5000 * time * time / (2 * chirpSeconds))
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(count - 1))
            return Float(0.5 * sin(phase) * window)
        }
    }

    /// Arrival time of each device's chirp inside its slot, in ms. `micStart` is the number of
    /// recorded samples at the moment playback was armed.
    static func arrivals(recording: [Float], micStart: Int, sampleRate: Double, deviceCount: Int) throws -> [Double] {
        let template = chirp(sampleRate: sampleRate)
        let slot = Int(slotSeconds * sampleRate)
        let slotCount = deviceCount * rounds
        guard recording.count >= micStart + slotCount * slot + template.count else {
            throw CalibrationError.recordingTooShort
        }

        var correlation = [Float](repeating: 0, count: recording.count - template.count + 1)
        let length = vDSP_Length(correlation.count)
        vDSP_conv(recording, 1, template, 1, &correlation, 1, length, vDSP_Length(template.count))
        vDSP_vabs(correlation, 1, &correlation, 1, length)

        var positions = [[Int]](repeating: [], count: deviceCount)
        var weakest = [Float](repeating: .infinity, count: deviceCount)
        var slots: [String] = []
        for slotIndex in 0..<slotCount {
            let device = slotIndex % deviceCount
            var peak: Float = 0
            var peakIndex: vDSP_Length = 0
            var mean: Float = 0
            correlation.withUnsafeBufferPointer { buffer in
                let segment = buffer.baseAddress! + micStart + slotIndex * slot
                vDSP_maxvi(segment, 1, &peak, &peakIndex, vDSP_Length(slot))
                vDSP_meanv(segment, 1, &mean, vDSP_Length(slot))
            }
            let ratio = mean > 0 ? peak / mean : 0
            positions[device].append(Int(peakIndex))
            weakest[device] = min(weakest[device], ratio)
            slots.append("d\(device) \(Int(Double(peakIndex) * 1000 / sampleRate))ms x\(Int(ratio))")
        }
        lastSlotReport = slots.joined(separator: ", ")

        return try positions.enumerated().map { device, found in
            let sorted = found.sorted()
            // A chirp that is really there towers over the slot's average; room noise does not.
            // Rounds that disagree mean the peaks were noise or echoes, not the direct sound.
            guard weakest[device] > 8, Double(sorted[sorted.count - 1] - sorted[0]) / sampleRate < 0.005 else {
                throw CalibrationError.notHeard(device: device)
            }
            return Double(sorted[sorted.count / 2]) * 1000 / sampleRate
        }
    }

    /// Per-slot peak position and peak-to-average ratio of the last analysis, for the debug log.
    private(set) static var lastSlotReport = ""

    /// Synthetic recording: two outputs 157 ms apart, with noise and an echo. Run with `--selftest`.
    static func selfTest() -> Bool {
        let rate = 48000.0
        let slot = Int(slotSeconds * rate)
        let micStart = 5000
        let deliveryLag = 3000
        let offsets = [Int(0.020 * rate), Int(0.177 * rate)]
        let template = chirp(sampleRate: rate)

        var seed: UInt32 = 1
        var recording = (0..<(micStart + deliveryLag + (2 * rounds + 1) * slot)).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.1
        }
        for slotIndex in 0..<(2 * rounds) {
            let start = micStart + deliveryLag + slotIndex * slot + offsets[slotIndex % 2]
            for (index, value) in template.enumerated() {
                recording[start + index] += 0.2 * value
                recording[start + index + 336] += 0.1 * value
            }
        }

        guard let found = try? arrivals(recording: recording, micStart: micStart, sampleRate: rate, deviceCount: 2)
        else { return false }
        return abs((found[1] - found[0]) - 157) < 0.5
    }
}

final class MicRecorder {
    // Lives only while recording: a kept engine leaves its aggregate device in the system.
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var isRunning = false
    private(set) var sampleRate: Double = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    func start() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(
                domain: "AudioHub", code: 1, userInfo: [NSLocalizedDescriptionKey: "no input device"])
        }
        sampleRate = format.sampleRate
        samples = []
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            self.lock.lock()
            self.samples.append(contentsOf: chunk)
            self.lock.unlock()
        }
        try engine.start()
        self.engine = engine
        isRunning = true
    }

    func stop() -> [Float] {
        guard isRunning else { return [] }
        isRunning = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}
