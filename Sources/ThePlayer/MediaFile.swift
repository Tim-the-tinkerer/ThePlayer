import CoreGraphics
import CoreVideo
import Foundation
import CPlayer

struct PlaybackError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct AudioTrackInfo: Identifiable, Equatable {
    var streamIndex: Int
    var id: Int { streamIndex }
    var label: String
    var sampleRate: Int
    var channels: Int
    var codec: String
}

struct MediaProbe {
    var hasVideo: Bool
    var hasAudio: Bool
    var width: Int
    var height: Int
    var sampleRate: Int
    var sourceChannels: Int
    var duration: Double
    var fps: Double
    var rotation: Double
    var pixelAspect: Double
    var container: String
    var videoCodec: String
    var audioCodec: String
    var title: String
    var artist: String
    var cover: CGImage?
    var textSubtitles: Int
    var videoHardware: Bool
    var audioStream: Int
    var audioTracks: [AudioTrackInfo]
    var videoBitRate: Int64
    var audioBitRate: Int64
    var formatBitRate: Int64
}

enum DecodedPicture {
    case bgra(Data)
    case buffer(CVPixelBuffer)
}

enum MediaChunk {
    case video(pts: Double, width: Int, height: Int, picture: DecodedPicture)
    case audio(pts: Double, rate: Int, channels: Int, samples: [Float])
    case eof
}

enum MediaPull {
    case chunk(MediaChunk)
    case held
}

func cgImage(bgra: Data, width: Int, height: Int) -> CGImage? {
    let pixels = width.multipliedReportingOverflow(by: height)
    let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
    let expected = bytes.partialValue
    guard width > 0, height > 0, !pixels.overflow, !bytes.overflow, expected > 0, bgra.count >= expected else { return nil }
    guard let provider = CGDataProvider(data: bgra as CFData) else { return nil }
    let info = CGBitmapInfo(rawValue:
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: info,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

private func cString<T>(_ value: T) -> String {
    var copy = value
    return withUnsafePointer(to: &copy) {
        $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
            String(cString: $0)
        }
    }
}

final class MediaFile {
    let probe: MediaProbe
    private var media: OpaquePointer

    init(path: String) throws {
        var err = [CChar](repeating: 0, count: 512)
        let opened: OpaquePointer? = path.withCString { pointer in
            err.withUnsafeMutableBufferPointer { buffer in
                player_open(pointer, buffer.baseAddress, buffer.count)
            }
        }
        guard let opened else {
            let message = String(cString: err)
            throw PlaybackError(message: message.isEmpty ? "Could not open \(path)" : message)
        }

        var raw = PlayerProbe()
        guard player_probe(opened, &raw) == 0 else {
            player_close(opened)
            throw PlaybackError(message: "Could not read \(path)")
        }

        var coverImage: CGImage?
        var coverBytes: UnsafePointer<UInt8>?
        var coverW: Int32 = 0
        var coverH: Int32 = 0
        if player_cover(opened, &coverBytes, &coverW, &coverH) != 0, let coverBytes {
            let width = Int(coverW)
            let height = Int(coverH)
            let pixels = width.multipliedReportingOverflow(by: height)
            let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
            if width > 0, height > 0, !pixels.overflow, !bytes.overflow, bytes.partialValue > 0 {
                let data = Data(bytes: coverBytes, count: bytes.partialValue)
                coverImage = cgImage(bgra: data, width: width, height: height)
            }
        }

        let aspect = raw.pixel_aspect > 0 ? raw.pixel_aspect : 1
        media = opened
        probe = MediaProbe(
            hasVideo: raw.has_video != 0,
            hasAudio: raw.has_audio != 0,
            width: Int(raw.width),
            height: Int(raw.height),
            sampleRate: Int(raw.sample_rate),
            sourceChannels: Int(raw.source_channels),
            duration: raw.duration.isFinite && raw.duration > 0 ? raw.duration : 0,
            fps: raw.fps.isFinite && raw.fps > 0 ? raw.fps : 0,
            rotation: raw.rotation.isFinite ? raw.rotation : 0,
            pixelAspect: aspect,
            container: cString(raw.container),
            videoCodec: cString(raw.video_codec),
            audioCodec: cString(raw.audio_codec),
            title: cString(raw.title),
            artist: cString(raw.artist),
            cover: coverImage,
            textSubtitles: Int(raw.text_subtitles),
            videoHardware: raw.video_hardware != 0,
            audioStream: Int(raw.audio_stream),
            audioTracks: Self.audioTracks(from: opened),
            videoBitRate: raw.video_bit_rate,
            audioBitRate: raw.audio_bit_rate,
            formatBitRate: raw.format_bit_rate
        )
    }

    var expectsAudio: Bool {
        player_audio_expecting(media) != 0
    }

    var videoUsesHardware: Bool {
        player_video_hardware(media) != 0
    }

    var audioStream: Int {
        Int(player_audio_stream(media))
    }

    deinit {
        player_close(media)
    }

    func seek(to seconds: Double) throws {
        let result = player_seek(media, seconds)
        if result < 0 {
            throw PlaybackError(message: "Could not seek")
        }
    }

    func selectAudio(stream index: Int) throws {
        if index == Int(player_audio_stream(media)) { return }
        var err = [CChar](repeating: 0, count: 512)
        let result = err.withUnsafeMutableBufferPointer { buffer in
            player_select_audio(media, Int32(index), buffer.baseAddress, buffer.count)
        }
        if result != 0 {
            let message = String(cString: err)
            throw PlaybackError(message: message.isEmpty ? "Could not switch audio" : message)
        }
    }

    func next() throws -> MediaChunk {
        switch try pull(holdingVideo: false) {
        case let .chunk(chunk):
            return chunk
        case .held:
            return .eof
        }
    }

    func pull(holdingVideo: Bool) throws -> MediaPull {
        var event = PlayerEvent()
        let result = holdingVideo ? player_next_hold(media, &event) : player_next(media, &event)
        if result == 2 {
            return .held
        }
        if result == 0 || event.kind == PLAYER_EVENT_EOF {
            return .chunk(.eof)
        }
        if result < 0 || event.kind == PLAYER_EVENT_ERROR {
            let message = cString(event.message)
            throw PlaybackError(message: message.isEmpty ? "Decode failed" : message)
        }
        if event.kind == PLAYER_EVENT_VIDEO {
            var width = Int(event.width)
            var height = Int(event.height)
            if let raw = event.pixel_buffer {
                let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(raw).takeRetainedValue()
                if width <= 0 { width = CVPixelBufferGetWidth(buffer) }
                if height <= 0 { height = CVPixelBufferGetHeight(buffer) }
                return .chunk(.video(pts: event.pts, width: width, height: height, picture: .buffer(buffer)))
            }
            let size = Int(event.bgra_size)
            guard let pointer = event.bgra, size > 0 else {
                throw PlaybackError(message: "Empty picture")
            }
            return .chunk(.video(
                pts: event.pts,
                width: width,
                height: height,
                picture: .bgra(Data(bytes: pointer, count: size))
            ))
        }
        if event.kind == PLAYER_EVENT_AUDIO {
            let frames = Int(event.frames)
            let channels = Int(event.channels)
            let count = frames * channels
            guard let pointer = event.samples, count > 0 else {
                return .chunk(.audio(pts: event.pts, rate: Int(event.sample_rate), channels: channels, samples: []))
            }
            return .chunk(.audio(
                pts: event.pts,
                rate: Int(event.sample_rate),
                channels: channels,
                samples: Array(UnsafeBufferPointer(start: pointer, count: count))
            ))
        }
        throw PlaybackError(message: "Unknown decode event")
    }

    private static func audioTracks(from media: OpaquePointer) -> [AudioTrackInfo] {
        let cap = Int(PLAYER_AUDIO_TRACK_CAP)
        var raw = [PlayerAudioTrack](repeating: PlayerAudioTrack(), count: cap)
        let count = raw.withUnsafeMutableBufferPointer { buffer in
            Int(player_copy_audio_tracks(media, buffer.baseAddress, Int32(buffer.count)))
        }
        let tracks: [AudioTrackInfo] = (0..<min(count, cap)).map { index in
            let track = raw[index]
            let language = cString(track.language)
            let title = cString(track.title)
            let codec = cString(track.codec)
            let channels = Int(track.channels)
            let name = SubtitleDocument.displayName(
                language: language,
                title: title,
                fallback: "Track \(index + 1)"
            )
            var parts = [name]
            if !codec.isEmpty { parts.append(codec.uppercased()) }
            switch channels {
            case 1: parts.append("mono")
            case 2: parts.append("stereo")
            case let value where value > 2: parts.append("\(value) ch")
            default: break
            }
            return AudioTrackInfo(
                streamIndex: Int(track.stream_index),
                label: parts.joined(separator: "  "),
                sampleRate: Int(track.sample_rate),
                channels: channels,
                codec: codec
            )
        }
        var seen: [String: Int] = [:]
        return tracks.map { track in
            var copy = track
            let number = seen[track.label, default: 0] + 1
            seen[track.label] = number
            if number > 1 {
                copy.label = "\(track.label) (\(number))"
            }
            return copy
        }
    }
}

func ffmpegVersion() -> String {
    String(cString: player_ffmpeg_version())
}
