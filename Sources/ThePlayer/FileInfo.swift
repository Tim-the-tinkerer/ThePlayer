import SwiftUI

struct InfoRow: Equatable, Identifiable {
    var label: String
    var value: String
    var id: String { label }
}

struct InfoSection: Equatable, Identifiable {
    var title: String
    var rows: [InfoRow]
    var id: String { title }
}

struct FileInfo: Equatable {
    var name: String
    var sections: [InfoSection]

    static func make(url: URL, probe: MediaProbe, track: AudioTrackInfo?) -> FileInfo {
        var file: [InfoRow] = []
        if let bytes = byteCount(of: url), let size = fileSize(bytes) {
            file.append(InfoRow(label: "Size", value: size))
        }
        if let duration = durationText(probe.duration) {
            file.append(InfoRow(label: "Duration", value: duration))
        }
        if !probe.container.isEmpty {
            file.append(InfoRow(label: "Format", value: probe.container))
        }
        if let rate = fileDataRate(bytes: byteCount(of: url) ?? 0, duration: probe.duration, formatBitRate: probe.formatBitRate) {
            file.append(InfoRow(label: "Data rate", value: rate))
        }
        if !probe.title.isEmpty {
            file.append(InfoRow(label: "Title", value: probe.title))
        }
        if !probe.artist.isEmpty {
            file.append(InfoRow(label: "Artist", value: probe.artist))
        }
        let wherePath = url.deletingLastPathComponent().path
        if !wherePath.isEmpty, wherePath != "/" {
            file.append(InfoRow(label: "Where", value: wherePath))
        }

        var sections: [InfoSection] = []
        if !file.isEmpty {
            sections.append(InfoSection(title: "File", rows: file))
        }

        if probe.hasVideo {
            var video: [InfoRow] = []
            let codec = probe.videoCodec.isEmpty ? "Video" : probe.videoCodec.uppercased()
            video.append(InfoRow(label: "Codec", value: codec))
            if probe.width > 0, probe.height > 0 {
                video.append(InfoRow(label: "Dimensions", value: "\(probe.width)×\(probe.height)"))
            }
            if let fps = frameRate(probe.fps) {
                video.append(InfoRow(label: "Frame rate", value: fps))
            }
            if let rate = bitRate(probe.videoBitRate) {
                video.append(InfoRow(label: "Bit rate", value: rate))
            }
            if let aspect = aspectText(probe.pixelAspect) {
                video.append(InfoRow(label: "Pixel aspect", value: aspect))
            }
            if let rotation = rotationText(probe.rotation) {
                video.append(InfoRow(label: "Rotation", value: rotation))
            }
            video.append(InfoRow(label: "Decoder", value: probe.videoHardware ? "Hardware" : "Software"))
            sections.append(InfoSection(title: "Video", rows: video))
        }

        if probe.hasAudio {
            let rawCodec: String
            if let track, !track.codec.isEmpty {
                rawCodec = track.codec
            } else if !probe.audioCodec.isEmpty {
                rawCodec = probe.audioCodec
            } else {
                rawCodec = "Audio"
            }
            let codec = rawCodec.uppercased()
            let rate = track?.sampleRate ?? probe.sampleRate
            let channels = track?.channels ?? probe.sourceChannels
            var audio: [InfoRow] = [InfoRow(label: "Codec", value: codec)]
            if let sample = sampleRateText(rate) {
                audio.append(InfoRow(label: "Sample rate", value: sample))
            }
            if let layout = channelText(channels) {
                audio.append(InfoRow(label: "Channels", value: layout))
            }
            let sameStream = track == nil || track?.streamIndex == probe.audioStream
            if sameStream, let bits = bitRate(probe.audioBitRate) {
                audio.append(InfoRow(label: "Bit rate", value: bits))
            }
            if probe.audioTracks.count > 1 {
                audio.append(InfoRow(label: "Tracks", value: "\(probe.audioTracks.count)"))
            }
            sections.append(InfoSection(title: "Audio", rows: audio))
        }

        return FileInfo(name: url.lastPathComponent, sections: sections)
    }

    static func fileSize(_ bytes: Int64) -> String? {
        guard bytes >= 0 else { return nil }
        if bytes < 1000 {
            return bytes == 1 ? "1 byte" : "\(bytes) bytes"
        }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1000
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        if value >= 100 {
            return String(format: "%.0f %@", value, units[unit])
        }
        if value >= 10 {
            return String(format: "%.1f %@", value, units[unit])
        }
        return String(format: "%.2f %@", value, units[unit])
    }

    static func bitRate(_ bitsPerSecond: Int64) -> String? {
        guard bitsPerSecond > 0 else { return nil }
        let mbps = Double(bitsPerSecond) / 1_000_000
        if mbps >= 10 { return String(format: "%.1f Mb/s", mbps) }
        if mbps >= 1 { return String(format: "%.2f Mb/s", mbps) }
        let kbps = Double(bitsPerSecond) / 1_000
        if kbps >= 10 { return String(format: "%.0f kb/s", kbps) }
        if kbps >= 1 { return String(format: "%.1f kb/s", kbps) }
        return "\(bitsPerSecond) b/s"
    }

    static func frameRate(_ fps: Double) -> String? {
        guard fps.isFinite, fps > 0 else { return nil }
        let whole = fps.rounded()
        if abs(fps - whole) < 0.05 {
            return "\(Int(whole)) fps"
        }
        var text = String(format: "%.3f", fps)
        while text.last == "0" { text.removeLast() }
        return "\(text) fps"
    }

    static func sampleRateText(_ rate: Int) -> String? {
        guard rate > 0 else { return nil }
        let khz = Double(rate) / 1000
        if rate % 1000 == 0 { return "\(rate / 1000) kHz" }
        if rate % 100 == 0 { return String(format: "%.1f kHz", khz) }
        if rate % 10 == 0 { return String(format: "%.2f kHz", khz) }
        return "\(rate) Hz"
    }

    private static func byteCount(of url: URL) -> Int64? {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize, size >= 0 {
            return Int64(size)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        let bytes = size.int64Value
        return bytes >= 0 ? bytes : nil
    }

    private static func fileDataRate(bytes: Int64, duration: Double, formatBitRate: Int64) -> String? {
        if let known = bitRate(formatBitRate) { return known }
        guard bytes > 0, duration.isFinite, duration > 0.05 else { return nil }
        let bits = Double(bytes) * 8 / duration
        guard bits.isFinite, bits > 0, bits < Double(Int64.max) else { return nil }
        return bitRate(Int64(bits.rounded()))
    }

    private static func durationText(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private static func channelText(_ channels: Int) -> String? {
        switch channels {
        case 1: return "mono"
        case 2: return "stereo"
        case let count where count > 2: return "\(count) channels"
        default: return nil
        }
    }

    private static func aspectText(_ aspect: Double) -> String? {
        guard aspect.isFinite, aspect > 0, abs(aspect - 1) > 0.01 else { return nil }
        return String(format: "%.2f", aspect)
    }

    private static func rotationText(_ degrees: Double) -> String? {
        guard degrees.isFinite else { return nil }
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        let snapped = (value / 90).rounded() * 90
        if abs(snapped - value) < 5 { value = snapped }
        if abs(value) < 0.5 { return nil }
        return "\(Int(value.rounded()))°"
    }
}

struct FileInfoView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ScrollView {
            if let info = model.fileInfo {
                VStack(alignment: .leading, spacing: 16) {
                    Text(info.name)
                        .font(.headline)
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(info.sections) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.title)
                                .font(.caption)
                                .foregroundStyle(Theme.accent)
                            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                                ForEach(section.rows) { row in
                                    GridRow {
                                        Text(row.label)
                                            .foregroundStyle(Theme.dim)
                                            .frame(width: 108, alignment: .leading)
                                        Text(row.value)
                                            .foregroundStyle(Theme.text)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                            .font(.system(size: 13))
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No file is open.")
                    .font(.body)
                    .foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(18)
            }
        }
        .background(Theme.background)
    }
}
