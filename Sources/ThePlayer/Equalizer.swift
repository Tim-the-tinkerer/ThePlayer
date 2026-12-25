import AVFoundation
import Foundation
import SwiftUI

/// Ten-band graphic equalizer. The bands, Q, and presets match Sonora.
enum EqualizerPreset {
    static let customID = "custom"
    static let flatID = "flat"
    static let bandCount = 10
    static let frequencies: [Float] = [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    /// About one octave wide, so neighboring bands meet without a deep hole.
    static let q: Float = 1.41

    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        let gains: [Float]
    }

    static let builtIn: [Choice] = [
        Choice(id: flatID, name: "Flat", gains: Array(repeating: 0, count: bandCount)),
        Choice(id: "bass", name: "Bass Boost", gains: [7, 6, 4, 2, 0, 0, 0, 0, 0, 0]),
        Choice(id: "treble", name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 3, 5, 6, 7]),
        Choice(id: "vocal", name: "Vocal", gains: [-2, -1, 0, 1, 4, 4, 3, 2, 1, 0]),
        Choice(id: "spoken", name: "Spoken Word", gains: [-4, -2, 0, 2, 4, 5, 3, 1, -1, -2]),
        Choice(id: "rock", name: "Rock", gains: [5, 4, 2, 0, -1, -1, 1, 3, 4, 5]),
        Choice(id: "pop", name: "Pop", gains: [-1, 2, 4, 4, 2, 0, -1, 1, 2, 3]),
        Choice(id: "jazz", name: "Jazz", gains: [3, 2, 1, 2, -2, -2, 0, 1, 2, 3]),
        Choice(id: "classical", name: "Classical", gains: [4, 3, 2, 1, -1, -1, 0, 2, 3, 4]),
        Choice(id: "electronic", name: "Electronic", gains: [5, 4, 1, 0, -2, 1, 1, 2, 4, 5]),
        Choice(id: "acoustic", name: "Acoustic", gains: [4, 3, 1, 0, 1, 1, 2, 3, 3, 2]),
        Choice(id: "hiphop", name: "Hip-Hop", gains: [6, 5, 2, 1, -1, -1, 1, 2, 2, 3]),
        Choice(id: "rnb", name: "R&B", gains: [2, 5, 4, 1, -2, -1, 2, 2, 3, 3]),
        Choice(id: "loudness", name: "Loudness", gains: [6, 4, 0, -1, -2, -2, 0, 2, 4, 5]),
    ]

    static func choice(id: String) -> Choice? {
        builtIn.first { $0.id == id }
    }

    static func name(for id: String) -> String {
        choice(id: id)?.name ?? "Custom"
    }

    static func bandLabel(_ index: Int) -> String {
        guard frequencies.indices.contains(index) else { return "" }
        let frequency = frequencies[index]
        if frequency >= 1_000 {
            return "\(Int(frequency / 1_000))k"
        }
        return "\(Int(frequency))"
    }

    static func gainLabel(_ gain: Float) -> String {
        let rounded = Int(gain.rounded())
        if rounded > 0 { return "+\(rounded)" }
        return "\(rounded)"
    }
}

enum EqualizerSettings {
    static let presetKey = "equalizerPreset"
    static let gainsKey = "equalizerGains"

    struct Stored: Equatable {
        var presetID: String
        var gains: [Float]
    }

    static func load(from defaults: UserDefaults = .standard) -> Stored {
        if defaults.object(forKey: presetKey) != nil {
            return decode(id: defaults.string(forKey: presetKey), gains: defaults.array(forKey: gainsKey))
        }
        return decode(id: nil, gains: nil)
    }

    private static func decode(id: String?, gains: [Any]?) -> Stored {
        let storedID = id ?? EqualizerPreset.flatID
        if let choice = EqualizerPreset.choice(id: storedID) {
            return Stored(presetID: choice.id, gains: choice.gains)
        }
        if storedID == EqualizerPreset.customID, let gains, gains.count == EqualizerPreset.bandCount {
            let values = gains.compactMap { value -> Float? in
                guard let number = value as? NSNumber else { return nil }
                return min(12, max(-12, number.floatValue))
            }
            if values.count == EqualizerPreset.bandCount {
                return Stored(presetID: EqualizerPreset.customID, gains: values)
            }
        }
        let flat = EqualizerPreset.choice(id: EqualizerPreset.flatID)!
        return Stored(presetID: flat.id, gains: flat.gains)
    }

    static func save(presetID: String, gains: [Float], to defaults: UserDefaults = .standard) {
        defaults.set(presetID, forKey: presetKey)
        defaults.set(gains.map { Double($0) }, forKey: gainsKey)
    }
}

/// Peaking filters on the playback samples. Gain changes apply on the next buffer.
final class EqualizerProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var gains = Array(repeating: Float(0), count: EqualizerPreset.bandCount)
    private var sampleRate: Float = 44_100
    private var channelCount = 0
    private var isFloat = false
    private var isNonInterleaved = true
    private var filters: [[Biquad]] = []
    private var makeup: Float = 1

    func setGains(_ gains: [Float]) {
        var next = Array(repeating: Float(0), count: EqualizerPreset.bandCount)
        for index in next.indices where gains.indices.contains(index) {
            next[index] = min(12, max(-12, gains[index]))
        }
        lock.lock()
        self.gains = next
        rebuildCoefficientsLocked(resetState: false)
        lock.unlock()
    }

    /// Clears filter memory after a seek or a new file so the last sound does not ring into this one.
    func noteDiscontinuity() {
        lock.lock()
        for channel in filters.indices {
            for band in filters[channel].indices {
                filters[channel][band].z1 = 0
                filters[channel][band].z2 = 0
            }
        }
        lock.unlock()
    }

    func prepare(sampleRate: Float, channels: Int, interleaved: Bool) {
        guard channels > 0, sampleRate > 0 else { return }
        var format = AudioStreamBasicDescription()
        format.mSampleRate = Float64(sampleRate)
        format.mFormatID = kAudioFormatLinearPCM
        format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        if !interleaved {
            format.mFormatFlags |= kAudioFormatFlagIsNonInterleaved
        }
        format.mBitsPerChannel = 32
        format.mChannelsPerFrame = UInt32(channels)
        format.mFramesPerPacket = 1
        format.mBytesPerFrame = interleaved ? UInt32(channels * 4) : 4
        format.mBytesPerPacket = format.mBytesPerFrame
        prepare(format: format)
    }

    func prepare(format: AudioStreamBasicDescription) {
        let channels = Int(format.mChannelsPerFrame)
        let rate = Float(format.mSampleRate)
        guard channels > 0, rate > 0 else { return }
        lock.lock()
        let layoutChanged = channels != channelCount || abs(rate - sampleRate) > 0.5
        sampleRate = rate
        channelCount = channels
        isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
        isNonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        if layoutChanged || filters.count != channels {
            filters = (0..<channels).map { _ in
                Array(repeating: Biquad(), count: EqualizerPreset.bandCount)
            }
            rebuildCoefficientsLocked(resetState: true)
        }
        lock.unlock()
    }

    func processInterleaved(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        guard frames > 0, channels > 0 else { return }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(frames * channels * MemoryLayout<Float>.stride),
                mData: UnsafeMutableRawPointer(samples)
            )
        )
        process(&list, frameCount: frames)
    }

    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard isFloat, frameCount > 0, !filters.isEmpty else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        if isNonInterleaved {
            let count = min(buffers.count, filters.count)
            for channel in 0..<count {
                guard let data = buffers[channel].mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let available = Int(buffers[channel].mDataByteSize) / MemoryLayout<Float>.size
                render(samples, frames: min(frameCount, available), channel: channel, stride: 1)
            }
        } else if let data = buffers.first?.mData {
            let samples = data.assumingMemoryBound(to: Float.self)
            let available = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(frameCount, available / max(channelCount, 1))
            for channel in 0..<min(channelCount, filters.count) {
                render(samples.advanced(by: channel), frames: frames, channel: channel, stride: channelCount)
            }
        }
    }

    private func render(_ samples: UnsafeMutablePointer<Float>, frames: Int, channel: Int, stride: Int) {
        guard filters.indices.contains(channel) else { return }
        for frame in 0..<frames {
            var sample = samples[frame * stride]
            for band in filters[channel].indices {
                sample = filters[channel][band].process(sample)
            }
            samples[frame * stride] = sample * makeup
        }
    }

    private func rebuildCoefficientsLocked(resetState: Bool) {
        let peak = gains.max() ?? 0
        makeup = pow(10, -max(0, peak) * 0.35 / 20)
        for channel in filters.indices {
            for band in filters[channel].indices {
                let state1 = filters[channel][band].z1
                let state2 = filters[channel][band].z2
                filters[channel][band].setPeaking(
                    frequency: EqualizerPreset.frequencies[band],
                    q: EqualizerPreset.q,
                    gainDB: gains[band],
                    sampleRate: sampleRate
                )
                if resetState {
                    filters[channel][band].z1 = 0
                    filters[channel][band].z2 = 0
                } else {
                    filters[channel][band].z1 = state1
                    filters[channel][band].z2 = state2
                }
            }
        }
    }
}

private struct Biquad {
    var b0: Float = 1
    var b1: Float = 0
    var b2: Float = 0
    var a1: Float = 0
    var a2: Float = 0
    var z1: Float = 0
    var z2: Float = 0

    mutating func setPeaking(frequency: Float, q: Float, gainDB: Float, sampleRate: Float) {
        guard frequency > 0, frequency < sampleRate * 0.45, abs(gainDB) >= 0.05 else {
            b0 = 1
            b1 = 0
            b2 = 0
            a1 = 0
            a2 = 0
            return
        }
        let amplitude = pow(10, gainDB / 40)
        let omega = 2 * Float.pi * frequency / sampleRate
        let alpha = sin(omega) / (2 * q)
        let cosine = cos(omega)
        let a0 = 1 + alpha / amplitude
        b0 = (1 + alpha * amplitude) / a0
        b1 = (-2 * cosine) / a0
        b2 = (1 - alpha * amplitude) / a0
        a1 = (-2 * cosine) / a0
        a2 = (1 - alpha / amplitude) / a0
    }

    mutating func process(_ input: Float) -> Float {
        let output = b0 * input + z1
        z1 = b1 * input - a1 * output + z2
        z2 = b2 * input - a2 * output
        return output
    }
}

struct EqualizerButton: View {
    @ObservedObject var model: PlayerModel
    @State private var isPresented = false

    private var isFlat: Bool { model.equalizerPresetID == EqualizerPreset.flatID }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Text("EQ")
                .font(.caption.weight(.bold))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isFlat ? Theme.dim : Theme.accent)
        .help("Equalizer: \(model.equalizerPresetName)")
        .accessibilityLabel("Equalizer, \(model.equalizerPresetName)")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            EqualizerPanel(model: model)
        }
    }
}

struct EqualizerPanel: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Equalizer")
                    .font(.headline)
                    .foregroundStyle(Theme.text)
                Spacer()
                Picker("Preset", selection: Binding(
                    get: { model.equalizerPresetID },
                    set: { model.selectEqualizerPreset($0) }
                )) {
                    ForEach(EqualizerPreset.builtIn) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                    Text("Custom").tag(EqualizerPreset.customID)
                }
                .labelsHidden()
                .frame(maxWidth: 180)
            }

            VStack(spacing: 6) {
                ForEach(0..<EqualizerPreset.bandCount, id: \.self) { index in
                    HStack(spacing: 8) {
                        Text(EqualizerPreset.bandLabel(index))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Theme.dim)
                            .frame(width: 36, alignment: .trailing)
                        Slider(
                            value: Binding(
                                get: { Double(model.equalizerGains[index]) },
                                set: { model.setEqualizerBand(index, gain: Float($0)) }
                            ),
                            in: -12...12
                        )
                        .tint(Theme.accent)
                        Text(EqualizerPreset.gainLabel(model.equalizerGains[index]))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Theme.dim)
                            .frame(width: 32, alignment: .trailing)
                    }
                }
            }

            Text("Bands are in Hz. Gains run from −12 dB to +12 dB. Moving a slider saves a custom preset.")
                .font(.caption)
                .foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 360)
        .background(Theme.bar)
    }
}
