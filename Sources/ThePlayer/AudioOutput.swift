import AVFoundation
import Foundation

/// Interleaved float ring. The decode thread writes. The audio render callback reads.
final class PCMRing: @unchecked Sendable {
    let rate: Int
    let channels: Int
    private let capacity: Int
    private var storage: UnsafeMutablePointer<Float>
    private var readFrame = 0
    private var count = 0
    private var played: Int64 = 0
    private var originSeconds: Double = 0
    private let lock = NSLock()

    init(rate: Int, channels: Int, seconds: Double) {
        self.rate = max(1, rate)
        self.channels = max(1, channels)
        self.capacity = max(Int(Double(self.rate) * seconds), 1024)
        let samples = self.capacity * self.channels
        storage = .allocate(capacity: samples)
        storage.initialize(repeating: 0, count: samples)
    }

    deinit {
        storage.deinitialize(count: capacity * channels)
        storage.deallocate()
    }

    var availableFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    var availableSeconds: Double {
        Double(availableFrames) / Double(rate)
    }

    var mediaTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return originSeconds + Double(played) / Double(rate)
    }

    func reset(origin: Double) {
        lock.lock()
        readFrame = 0
        count = 0
        played = 0
        originSeconds = origin
        lock.unlock()
    }

    /// Frames actually copied. A short write means the ring is full.
    func write(_ src: UnsafePointer<Float>, frames: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let framesToCopy = min(frames, capacity - count)
        guard framesToCopy > 0 else { return 0 }
        blit(src, srcFrame: 0, dst: storage, dstFrame: (readFrame + count) % capacity, frames: framesToCopy)
        count += framesToCopy
        return framesToCopy
    }

    /// Frames actually copied. A short read means the ring is empty.
    func read(_ dst: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let framesToCopy = min(frames, count)
        guard framesToCopy > 0 else { return 0 }
        blit(storage, srcFrame: readFrame, dst: dst, dstFrame: 0, frames: framesToCopy)
        readFrame = (readFrame + framesToCopy) % capacity
        count -= framesToCopy
        played += Int64(framesToCopy)
        return framesToCopy
    }

    private func blit(
        _ src: UnsafePointer<Float>,
        srcFrame: Int,
        dst: UnsafeMutablePointer<Float>,
        dstFrame: Int,
        frames: Int
    ) {
        let ch = channels
        var left = frames
        var srcCursor = srcFrame
        var dstCursor = dstFrame
        while left > 0 {
            let srcRun = min(left, capacity - srcCursor)
            let dstRun = min(left, capacity - dstCursor)
            let run = min(srcRun, dstRun)
            (dst + dstCursor * ch).update(from: src + srcCursor * ch, count: run * ch)
            left -= run
            srcCursor = (srcCursor + run) % capacity
            dstCursor = (dstCursor + run) % capacity
        }
    }
}

/// Plays decoded stereo float. Core Audio converts the file's sample rate for the device.
final class AudioOutput {
    private let engine = AVAudioEngine()
    private let ring: PCMRing
    private var source: AVAudioSourceNode?
    private(set) var isRunning = false

    init?(ring: PCMRing, equalizer: EqualizerProcessor? = nil) {
        self.ring = ring
        let rate = Double(ring.rate)
        let channelCount = AVAudioChannelCount(ring.channels)
        // The mixer bus rejects interleaved stereo (OSStatus -10868) and the
        // old connect call turns that into an abort. The block still writes
        // interleaved frames. The source node converts them onto this bus.
        guard let blockFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: channelCount,
            interleaved: true
        ), let busFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: rate,
            channels: channelCount,
            interleaved: false
        ) else {
            return nil
        }
        equalizer?.prepare(sampleRate: Float(rate), channels: Int(channelCount), interleaved: true)
        equalizer?.noteDiscontinuity()
        let node = AVAudioSourceNode(format: blockFormat) { [ring, equalizer] isSilence, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let data = buffers.first?.mData else {
                isSilence.pointee = true
                return noErr
            }
            let destination = data.assumingMemoryBound(to: Float.self)
            let needed = Int(frameCount)
            let got = ring.read(destination, frames: needed)
            let channels = Int(ring.channels)
            if got < needed {
                (destination + got * channels).update(repeating: 0, count: (needed - got) * channels)
            }
            equalizer?.processInterleaved(destination, frames: needed, channels: channels)
            isSilence.pointee = ObjCBool(got == 0)
            return noErr
        }
        engine.attach(node)
        if !connect(node, format: busFormat) {
            engine.detach(node)
            return nil
        }
        engine.prepare()
        source = node
    }

    private func connect(_ node: AVAudioNode, format: AVAudioFormat) -> Bool {
        if #available(macOS 27, *) {
            do {
                try engine.connectNode(node, to: engine.mainMixerNode, format: format)
                return true
            } catch {
                return false
            }
        }
        engine.connect(node, to: engine.mainMixerNode, format: format)
        return true
    }

    func setVolume(_ volume: Float) {
        engine.mainMixerNode.outputVolume = volume
    }

    func start() throws {
        if !engine.isRunning {
            try engine.start()
        }
        isRunning = true
    }

    func pause() {
        engine.pause()
        isRunning = false
    }

    func stop() {
        engine.stop()
        isRunning = false
    }
}
