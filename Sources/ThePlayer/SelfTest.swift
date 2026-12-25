import CoreVideo
import Foundation

enum CueCommand {
    static func run(path: String) -> Int32 {
        let url = URL(fileURLWithPath: path)
        if SubtitleDocument.isSubtitleFile(url) {
            do {
                let track = try SubtitleDocument.load(url)
                print("\(track.label)  \(track.cues.count) cues")
                let sample = track.text(at: 7.5)
                if !sample.isEmpty {
                    print("7.500  \(sample.replacingOccurrences(of: "\n", with: " / "))")
                }
                return 0
            } catch {
                fputs("\(error)\n", stderr)
                return 1
            }
        }
        let stem = url.deletingPathExtension().lastPathComponent
        var any = false
        for file in SubtitleDocument.sidecars(for: url) {
            guard let track = try? SubtitleDocument.load(file, mediaStem: stem) else { continue }
            any = true
            print("file  \(track.label)  \(track.cues.count) cues  \(file.lastPathComponent)")
            let sample = track.text(at: 7.5)
            if !sample.isEmpty {
                print("7.500  \(sample.replacingOccurrences(of: "\n", with: " / "))")
            }
        }
        for track in EmbeddedSubtitles.load(path: path) {
            any = true
            print("embedded  \(track.label)  \(track.cues.count) cues")
        }
        if !any {
            print("no subtitles")
        }
        return 0
    }
}

enum SelfTest {
    static func run() -> String? {
        let version = ffmpegVersion()
        guard !version.isEmpty else { return "FFmpeg version string is empty" }
        print("ffmpeg \(version)")

        if let error = ringChecks() { return error }
        if let error = outputChecks() { return error }
        if let error = subtitleChecks() { return error }
        if let error = pictureOrderChecks() { return error }
        if let error = volumeChecks() { return error }
        if let error = equalizerChecks() { return error }
        if let error = paceChecks() { return error }
        if let error = clockChecks() { return error }
        if let error = fileInfoChecks() { return error }
        if let error = packagePathChecks() { return error }
        if let error = ffmpegCacheChecks() { return error }
        if let error = rejectTextFile() { return error }
        if let error = wavChecks() { return error }
        if let error = pictureChecks() { return error }
        return nil
    }

    private static func ringChecks() -> String? {
        let ring = PCMRing(rate: 8000, channels: 2, seconds: 1)
        let first = [Float](repeating: 0.25, count: 6000 * 2)
        let wrote = first.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: 6000) }
        if wrote != 6000 { return "ring write stored \(wrote) of 6000 frames" }
        var out = [Float](repeating: -1, count: 6000 * 2)
        let got = out.withUnsafeMutableBufferPointer { ring.read($0.baseAddress!, frames: 6000) }
        if got != 6000 { return "ring read returned \(got)" }
        if abs(out[0] - 0.25) > 0.0001 || abs(out[11999] - 0.25) > 0.0001 {
            return "ring samples were not preserved"
        }
        if abs(ring.mediaTime - (6000.0 / 8000.0)) > 0.0001 {
            return "ring clock is \(ring.mediaTime)"
        }

        var second = [Float](repeating: 0, count: 5000 * 2)
        for frame in 0..<5000 {
            second[frame * 2] = Float(frame)
            second[frame * 2 + 1] = Float(-frame)
        }
        var stored = 0
        second.withUnsafeBufferPointer { buffer in
            var frame = 0
            while frame < 5000 {
                let n = ring.write(buffer.baseAddress! + frame * 2, frames: 5000 - frame)
                if n == 0 { break }
                frame += n
                stored += n
            }
        }
        if stored != 5000 { return "ring wrap write stored \(stored)" }
        var wrapped = [Float](repeating: -99, count: 5000 * 2)
        let wrappedCount = wrapped.withUnsafeMutableBufferPointer { ring.read($0.baseAddress!, frames: 5000) }
        if wrappedCount != 5000 { return "ring wrap read returned \(wrappedCount)" }
        if wrapped[0] != 0 || wrapped[1] != 0 || wrapped[2] != 1 || wrapped[3] != -1 {
            return "ring wrap did not keep sample order"
        }
        if wrapped[9998] != 4999 || wrapped[9999] != -4999 {
            return "ring wrap lost the last sample"
        }
        print("ok  audio ring")
        return nil
    }

    /// The connection that aborted on drop: interleaved stereo into the mixer.
    private static func outputChecks() -> String? {
        let ring = PCMRing(rate: 44100, channels: 2, seconds: 1)
        let frames = 22050
        let silence = [Float](repeating: 0, count: frames * 2)
        let wrote = silence.withUnsafeBufferPointer { ring.write($0.baseAddress!, frames: frames) }
        if wrote != frames { return "output ring stored \(wrote)" }
        guard let output = AudioOutput(ring: ring) else {
            return "audio output refused stereo"
        }
        defer { output.stop() }
        do {
            try output.start()
        } catch {
            return "audio output did not start: \(error.localizedDescription)"
        }
        let deadline = Date().addingTimeInterval(1.5)
        while ring.mediaTime < 0.05 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if ring.mediaTime < 0.05 {
            return "audio output pulled no samples (time \(ring.mediaTime))"
        }
        print("ok  audio output")
        return nil
    }

    private static func subtitleChecks() -> String? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("the-player-subs-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let video = directory.appendingPathComponent("KLINGON STYLE.webm")
            try Data().write(to: video)
            let vtt = directory.appendingPathComponent("KLINGON STYLE.en.vtt")
            try """
            WEBVTT
            Kind: captions
            Language: en

            00:00:07.161 --> 00:00:08.083
            Oppan Klingon Style

            00:00:15.562 --> 00:00:18.391
            I salute you woman. You are a very pretty woman. <i>[Expletive]</i> success. Let's go!

            00:01:07.106 --> 00:01:08.245
            Second &amp; chorus

            """.write(to: vtt, atomically: true, encoding: .utf8)

            let found = SubtitleDocument.sidecars(for: video)
            if found.map(\.lastPathComponent) != [vtt.lastPathComponent] {
                return "sidecar match found \(found.map(\.lastPathComponent))"
            }
            let track = try SubtitleDocument.load(vtt, mediaStem: "KLINGON STYLE")
            if track.label != "English" { return "vtt label is \(track.label)" }
            if track.language != "en" { return "vtt language is \(track.language)" }
            if track.text(at: 7.5) != "Oppan Klingon Style" { return "vtt cue is \(track.text(at: 7.5))" }
            if !track.text(at: 8.2).isEmpty { return "vtt cue stayed on screen" }
            let salute = track.text(at: 16)
            if salute != "I salute you woman. You are a very pretty woman. [Expletive] success. Let's go!" {
                return "vtt tagged cue is \(salute)"
            }
            if track.text(at: 67.2) != "Second & chorus" { return "vtt entity cue is \(track.text(at: 67.2))" }

            let spoken = directory.appendingPathComponent("spoken.vtt")
            try """
            WEBVTT

            00:00:01.000 --> 00:00:02.000
            dialogue: is not a script

            """.write(to: spoken, atomically: true, encoding: .utf8)
            let spokenTrack = try SubtitleDocument.load(spoken)
            if spokenTrack.text(at: 1.2) != "dialogue: is not a script" {
                return "vtt dialogue line is \(spokenTrack.text(at: 1.2))"
            }
            let sampleCue = [SubtitleCue(start: 0, end: 1, text: "A")]
            let repeated = SubtitleDocument.disambiguate([
                SubtitleTrack(label: "English", language: "en", cues: sampleCue),
                SubtitleTrack(label: "English", language: "en", cues: sampleCue),
                SubtitleTrack(label: "English", language: "en", cues: sampleCue),
            ])
            if repeated.map(\.label) != ["English", "English (2)", "English (3)"] {
                return "subtitle labels are \(repeated.map(\.label))"
            }

            let ass = directory.appendingPathComponent("tone.ass")
            try """
            [Script Info]
            ScriptType: v4.00+

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Hello {\\i1}there{\\i0}

            """.write(to: ass, atomically: true, encoding: .utf8)
            let styled = try SubtitleDocument.load(ass)
            if styled.text(at: 1.2) != "Hello there" { return "ass cue is \(styled.text(at: 1.2))" }

            let srt = directory.appendingPathComponent("tone.srt")
            try """
            1
            00:00:01,000 --> 00:00:02,500
            Hello from the file

            2
            00:00:03,000 --> 00:00:04,000
            Second line

            """.write(to: srt, atomically: true, encoding: .utf8)
            let embedded = EmbeddedSubtitles.load(path: srt.path)
            if embedded.count != 1 { return "srt tracks \(embedded.count)" }
            if embedded[0].text(at: 1.2) != "Hello from the file" {
                return "srt cue is \(embedded[0].text(at: 1.2))"
            }
            if embedded[0].text(at: 3.2) != "Second line" {
                return "srt second cue is \(embedded[0].text(at: 3.2))"
            }
            if !embedded[0].text(at: 2.8).isEmpty { return "srt cue stayed on screen" }

            print("ok  subtitles")
            return nil
        } catch {
            return "subtitles: \(error.localizedDescription)"
        }
    }

    private static func pictureOrderChecks() -> String? {
        let ordered = [0.0, 1.0, 2.0]
        if PictureTiming.index(pts: ordered, at: 1.05) != 1 {
            return "ordered picture picked the wrong frame"
        }
        if PictureTiming.obsolete(pts: ordered, presented: 1.05) != [0] {
            return "ordered picture dropped the wrong frame"
        }
        if PictureTiming.obsolete(pts: ordered, presented: 0) != [] {
            return "ordered picture dropped the frame on screen"
        }
        let late = [2.0, 1.0, 1.5]
        if PictureTiming.index(pts: late, at: 1.6) != 2 {
            return "out-of-order picture skipped the frame that is due"
        }
        if PictureTiming.index(pts: late, at: 2.1) != 0 {
            return "out-of-order picture hid the newest due frame"
        }
        print("ok  picture order")
        return nil
    }

    private static func rejectTextFile() -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("the-player-not-media.txt")
        do {
            try Data("hello".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                _ = try MediaFile(path: url.path)
                return "a text file opened as media"
            } catch {
                print("ok  reject non-media")
                return nil
            }
        } catch {
            return "could not write the text fixture: \(error.localizedDescription)"
        }
    }

    private static func wavChecks() -> String? {
        let rate = 8000
        let total = rate * 2
        var samples = [Int16](repeating: 0, count: total)
        let loud = Int16(16000)
        for index in rate..<total {
            samples[index] = loud
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("the-player-seek.wav")
        do {
            try writeWAV(url: url, rate: rate, channels: 1, samples: samples)
            defer { try? FileManager.default.removeItem(at: url) }
            let media = try MediaFile(path: url.path)
            let probe = media.probe
            if !probe.hasAudio { return "wav probe has no audio" }
            if probe.hasVideo { return "wav probe reported video" }
            if probe.sampleRate != rate { return "wav sample rate is \(probe.sampleRate)" }
            if abs(probe.duration - 2) > 0.05 { return "wav duration is \(probe.duration)" }
            let info = FileInfo.make(url: url, probe: probe, track: nil)
            let rows = info.sections.flatMap(\.rows)
            if !rows.contains(where: { $0.label == "Size" && !$0.value.isEmpty }) {
                return "wav info omitted the file size"
            }
            if !rows.contains(where: { $0.label == "Codec" && $0.value.contains("PCM") }) {
                return "wav info codec is \(rows)"
            }
            if !rows.contains(where: { $0.label == "Sample rate" && $0.value == "8 kHz" }) {
                return "wav info sample rate is \(rows)"
            }
            if info.sections.contains(where: { $0.title == "Video" }) {
                return "wav info invented a video section"
            }

            var decoded = 0
            var peak = Float(0)
            while true {
                switch try media.next() {
                case .eof:
                    if decoded < rate { return "wav decoded only \(decoded) samples" }
                    if peak < 0.4 { return "wav peak is \(peak)" }
                    print("ok  wav decode")
                    return nil
                case .video:
                    return "wav produced a picture"
                case let .audio(_, fileRate, channels, chunk):
                    if fileRate != rate { return "wav decode rate is \(fileRate)" }
                    if channels != 2 { return "wav decode channels are \(channels)" }
                    if decoded == 0, let first = chunk.first, abs(first) > 0.02 {
                        return "wav started loud (\(first))"
                    }
                    for sample in chunk { peak = max(peak, abs(sample)) }
                    decoded += chunk.count / channels
                }
            }
        } catch {
            return "wav decode: \(error.localizedDescription)"
        }
    }

    private static func pictureChecks() -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("the-player-color.y4m")
        do {
            try writeColorY4M(url: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let media = try MediaFile(path: url.path)
            if !media.probe.hasVideo { return "y4m probe has no video" }
            if media.probe.videoHardware { return "y4m used a hardware decoder" }
            if media.probe.width != 16 || media.probe.height != 16 {
                return "y4m size is \(media.probe.width)x\(media.probe.height)"
            }
            var colors: [(r: Double, g: Double, b: Double)] = []
            while colors.count < 2 {
                switch try media.next() {
                case .eof:
                    return "y4m ended after \(colors.count) pictures"
                case .audio:
                    continue
                case let .video(_, width, height, picture):
                    if width != 16 || height != 16 { return "y4m frame is \(width)x\(height)" }
                    colors.append(sampleColor(picture))
                }
            }
            let red = colors[0]
            let green = colors[1]
            if red.r < red.g + 40 || red.r < red.b + 40 {
                return "first picture is not red (r \(red.r) g \(red.g) b \(red.b))"
            }
            if green.g < green.r + 40 || green.g < green.b + 20 {
                return "second picture is not green (r \(green.r) g \(green.g) b \(green.b))"
            }

            let wav = FileManager.default.temporaryDirectory.appendingPathComponent("the-player-seek.wav")
            if FileManager.default.fileExists(atPath: wav.path) == false {
                var samples = [Int16](repeating: 0, count: 16000)
                for index in 8000..<16000 { samples[index] = 16000 }
                try writeWAV(url: wav, rate: 8000, channels: 1, samples: samples)
            }
            defer { try? FileManager.default.removeItem(at: wav) }
            let tone = try MediaFile(path: wav.path)
            try tone.seek(to: 1.5)
            var loud = Float(0)
            var pts = -1.0
            var steps = 0
            while steps < 20 {
                switch try tone.next() {
                case .eof:
                    break
                case .video:
                    break
                case let .audio(chunkPTS, _, _, chunk):
                    pts = chunkPTS
                    for sample in chunk { loud = max(loud, abs(sample)) }
                    steps = 20
                }
                steps += 1
            }
            if pts < 1.2 { return "seek landed at \(pts)" }
            if loud < 0.4 { return "seeked audio peak is \(loud)" }
            print("ok  wav seek")
            print("ok  y4m pictures")
            if let error = playbackFixtureChecks() { return error }
            return nil
        } catch {
            return "picture decode: \(error.localizedDescription)"
        }
    }

    private static func volumeChecks() -> String? {
        let name = "the-player-volume-\(UUID().uuidString)"
        let writing = UserDefaults(suiteName: name)!
        defer { writing.removePersistentDomain(forName: name) }
        if VolumeStore.load(from: writing) != 1 {
            return "a missing volume did not default to full"
        }
        VolumeStore.save(0, to: writing)
        writing.synchronize()
        let reading = UserDefaults(suiteName: name)!
        if VolumeStore.load(from: reading) != 0 {
            return "a volume of zero was not restored"
        }
        VolumeStore.save(0.4, to: writing)
        if abs(VolumeStore.load(from: reading) - 0.4) > 0.001 {
            return "a volume of 0.4 was not restored"
        }
        writing.set(false, forKey: VolumeStore.key)
        if VolumeStore.load(from: reading) != 0 {
            return "a boolean zero volume was not restored"
        }
        print("ok  volume memory")
        return nil
    }

    private static func equalizerChecks() -> String? {
        if EqualizerPreset.bandCount != 10 { return "equalizer band count changed" }
        if EqualizerPreset.frequencies != [32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000] {
            return "equalizer frequencies changed"
        }
        guard let bass = EqualizerPreset.choice(id: "bass") else { return "bass preset is missing" }
        if bass.gains != [7, 6, 4, 2, 0, 0, 0, 0, 0, 0] { return "bass preset gains changed" }
        if EqualizerPreset.bandLabel(0) != "32" || EqualizerPreset.bandLabel(5) != "1k" {
            return "equalizer band labels changed"
        }
        if EqualizerPreset.gainLabel(4.4) != "+4" || EqualizerPreset.gainLabel(-3.6) != "-4" {
            return "equalizer gain labels changed"
        }

        let name = "the-player-eq-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let missing = EqualizerSettings.load(from: defaults)
        if missing.presetID != EqualizerPreset.flatID || missing.gains.contains(where: { $0 != 0 }) {
            return "a missing equalizer did not start flat"
        }
        EqualizerSettings.save(presetID: "bass", gains: [99], to: defaults)
        let restored = EqualizerSettings.load(from: defaults)
        if restored.presetID != "bass" || restored.gains != bass.gains {
            return "the bass preset was not restored"
        }
        var custom = Array(repeating: Float(0), count: 10)
        custom[0] = 3.5
        custom[9] = -14
        EqualizerSettings.save(presetID: EqualizerPreset.customID, gains: custom, to: defaults)
        let loaded = EqualizerSettings.load(from: defaults)
        if loaded.presetID != EqualizerPreset.customID || loaded.gains[0] != 3.5 || loaded.gains[9] != -12 {
            return "a custom curve was not restored: \(loaded.gains)"
        }
        EqualizerSettings.save(presetID: EqualizerPreset.customID, gains: [1], to: defaults)
        if EqualizerSettings.load(from: defaults).presetID != EqualizerPreset.flatID {
            return "a short custom curve was kept"
        }

        let rate: Float = 48_000
        let frames = 8192
        var tone = [Float](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let sample = 0.25 * sin(2 * Float.pi * 64 * Float(frame) / rate)
            tone[frame * 2] = sample
        }
        let original = tone
        let flat = EqualizerProcessor()
        flat.prepare(sampleRate: rate, channels: 2, interleaved: true)
        flat.setGains(Array(repeating: 0, count: 10))
        tone.withUnsafeMutableBufferPointer { buffer in
            flat.processInterleaved(buffer.baseAddress!, frames: frames, channels: 2)
        }
        for index in 0..<tone.count where abs(tone[index] - original[index]) > 0.0001 {
            return "flat equalizer changed a sample"
        }

        func shaped(_ gains: [Float]) -> Float {
            var samples = original
            let processor = EqualizerProcessor()
            processor.prepare(sampleRate: rate, channels: 2, interleaved: true)
            processor.setGains(gains)
            samples.withUnsafeMutableBufferPointer { buffer in
                processor.processInterleaved(buffer.baseAddress!, frames: frames, channels: 2)
            }
            var left: Float = 0
            var right: Float = 0
            for frame in 4000..<frames {
                left = max(left, abs(samples[frame * 2]))
                right = max(right, abs(samples[frame * 2 + 1]))
            }
            if right > 0.001 { return -1 }
            return left
        }
        let boosted = shaped(bass.gains)
        if boosted < 0 { return "bass boost leaked into the other channel" }
        if boosted < 0.34 { return "bass boost left a 64 Hz tone at \(boosted)" }
        guard let treble = EqualizerPreset.choice(id: "treble") else { return "treble preset is missing" }
        let bright = shaped(treble.gains)
        if bright < 0 { return "treble boost leaked into the other channel" }
        if bright >= boosted { return "treble boost raised 64 Hz more than bass (\(bright) vs \(boosted))" }

        var loud = Array(repeating: Float(40), count: 10)
        loud[3] = -40
        let clamped = shaped(loud)
        if clamped < 0 { return "clamped gains leaked into the other channel" }
        if clamped > 4 { return "a 40 dB request was not clamped (\(clamped))" }
        print("ok  equalizer")
        return nil
    }

    private static func paceChecks() -> String? {
        if DecodePace.videoCap(expectingAudio: false, fps: 24) != 8 {
            return "finished audio kept a long picture queue"
        }
        if DecodePace.shouldDecode(
            frameCount: 8, audioSeconds: 0, hasAudio: true, hasVideo: true,
            expectingAudio: false, playing: true, eof: false, primed: true, fps: 24
        ) {
            return "pictures kept decoding after the audio ended"
        }
        if !DecodePace.shouldDecode(
            frameCount: 3, audioSeconds: 0.2, hasAudio: true, hasVideo: true,
            expectingAudio: true, playing: true, eof: false, primed: true, fps: 24
        ) {
            return "decode stopped before the audio buffer filled"
        }
        if DecodePace.shouldDecode(
            frameCount: 4, audioSeconds: 1, hasAudio: true, hasVideo: true,
            expectingAudio: true, playing: true, eof: false, primed: true, fps: 24
        ) {
            return "decode ran with a full audio buffer and four pictures"
        }
        if DecodePace.videoCap(expectingAudio: true, fps: 24) > 96 {
            return "the picture ceiling is unbounded"
        }
        print("ok  picture pace")
        return nil
    }

    private static func fileInfoChecks() -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("the-player-info.bin")
        do {
            try Data(count: 1_500_000).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let probe = MediaProbe(
                hasVideo: true,
                hasAudio: true,
                width: 3840,
                height: 2160,
                sampleRate: 44100,
                sourceChannels: 2,
                duration: 10,
                fps: 59.94,
                rotation: -90,
                pixelAspect: 1,
                container: "QuickTime / MOV",
                videoCodec: "hevc",
                audioCodec: "aac",
                title: "Truck",
                artist: "",
                cover: nil,
                textSubtitles: 0,
                videoHardware: true,
                audioStream: 1,
                audioTracks: [
                    AudioTrackInfo(streamIndex: 1, label: "AAC", sampleRate: 44100, channels: 2, codec: "aac"),
                ],
                videoBitRate: 40_000_000,
                audioBitRate: 128_000,
                formatBitRate: 0
            )
            let info = FileInfo.make(url: url, probe: probe, track: probe.audioTracks[0])
            let rows = Dictionary(uniqueKeysWithValues: info.sections.flatMap { section in
                section.rows.map { ("\(section.title).\($0.label)", $0.value) }
            })
            func expect(_ key: String, _ value: String) -> String? {
                guard rows[key] == value else { return "\(key) is \(rows[key] ?? "missing")" }
                return nil
            }
            if info.name != "the-player-info.bin" { return "info name is \(info.name)" }
            if let error = expect("File.Size", "1.50 MB") { return error }
            if let error = expect("File.Format", "QuickTime / MOV") { return error }
            if let error = expect("File.Duration", "0:10") { return error }
            if let error = expect("File.Data rate", "1.20 Mb/s") { return error }
            if let error = expect("File.Title", "Truck") { return error }
            if rows["File.Artist"] != nil { return "empty artist was shown" }
            if let error = expect("Video.Codec", "HEVC") { return error }
            if let error = expect("Video.Dimensions", "3840×2160") { return error }
            if let error = expect("Video.Frame rate", "59.94 fps") { return error }
            if let error = expect("Video.Bit rate", "40.0 Mb/s") { return error }
            if let error = expect("Video.Decoder", "Hardware") { return error }
            if let error = expect("Video.Rotation", "-90°") { return error }
            if rows["Video.Pixel aspect"] != nil { return "square pixels reported an aspect" }
            if let error = expect("Audio.Codec", "AAC") { return error }
            if let error = expect("Audio.Sample rate", "44.1 kHz") { return error }
            if let error = expect("Audio.Channels", "stereo") { return error }
            if let error = expect("Audio.Bit rate", "128 kb/s") { return error }
            if rows["File.Where"]?.isEmpty != false { return "info omitted the folder" }

            var rated = probe
            rated.formatBitRate = 8_000_000
            let ratedRows = FileInfo.make(url: url, probe: rated, track: nil).sections
                .flatMap(\.rows)
            if ratedRows.first(where: { $0.label == "Data rate" })?.value != "8.00 Mb/s" {
                return "container data rate was \(ratedRows)"
            }
            print("ok  file info")
            return nil
        } catch {
            return "file info fixture: \(error.localizedDescription)"
        }
    }

    private static func clockChecks() -> String? {
        if PlaybackClock.shouldFollowHost(hasAudio: true, audioIncoming: true, queuedFrames: 0) {
            return "an audio underrun left the audio clock"
        }
        if PlaybackClock.shouldFollowHost(hasAudio: true, audioIncoming: false, queuedFrames: 4800) {
            return "the host clock started before the audio buffer played out"
        }
        if !PlaybackClock.shouldFollowHost(hasAudio: true, audioIncoming: false, queuedFrames: 0) {
            return "playback stayed on the audio clock after the track ended"
        }
        if !PlaybackClock.shouldFollowHost(hasAudio: false, audioIncoming: false, queuedFrames: 0) {
            return "a silent video did not use the host clock"
        }
        if !PlaybackClock.shouldReturnToAudio(hasAudio: true, audioIncoming: true, queuedFrames: 100) {
            return "a new audio track did not take the clock back"
        }
        if PlaybackClock.shouldReturnToAudio(hasAudio: true, audioIncoming: true, queuedFrames: 0) {
            return "the clock left the host before the new track buffered"
        }
        if PlaybackClock.shouldReturnToAudio(hasAudio: true, audioIncoming: false, queuedFrames: 100) {
            return "leftover samples took the clock back after the track ended"
        }
        print("ok  playback clock")
        return nil
    }

    private static func packagePathChecks() -> String? {
        let manifest = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Package.swift")
        guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return nil }
        if text.contains("/Users/") || text.contains("/home/") {
            return "Package.swift contains an absolute home directory"
        }
        print("ok  package path")
        return nil
    }

    /// The cached libraries remember the directory they were linked in.
    /// The bundled app loads copies with relative paths, so this only looks
    /// at ThirdParty when that cache is present in the working directory.
    private static func ffmpegCacheChecks() -> String? {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("ThirdParty/ffmpeg", isDirectory: true)
        let lib = root.appendingPathComponent("lib/libavcodec.dylib")
        guard FileManager.default.isReadableFile(atPath: lib.path) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        task.arguments = ["-L", lib.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return nil
        }
        guard task.terminationStatus == 0 else { return nil }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let prefix = root.path + "/"
        for line in text.split(separator: "\n").dropFirst() {
            let path = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            guard path.contains("ThirdParty/ffmpeg/") else { continue }
            if !path.hasPrefix(prefix) {
                return "cached FFmpeg was built for a different directory"
            }
        }
        print("ok  ffmpeg cache")
        return nil
    }

    private static func playbackFixtureChecks() -> String? {
        guard let ffmpeg = ffmpegBinary() else { return "ffmpeg is required for the playback fixtures" }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("the-player-fix-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let movie = directory.appendingPathComponent("short-audio.mp4")
            guard run(ffmpeg, [
                "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
                "-f", "lavfi", "-i", "color=c=red:s=640x360:r=25:d=2",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.2",
                "-map", "0:v", "-map", "1:a",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-t", "2",
                movie.path,
            ]) else { return "could not write the short-audio fixture" }

            let media = try MediaFile(path: movie.path)
            let kept = try picturesKept(in: media)
            if !media.videoUsesHardware { return "h264 did not use VideoToolbox" }
            if kept > 16 { return "kept \(kept) pictures after the short audio track" }
            if kept < 1 { return "the short-audio fixture produced no pictures" }

            let tracks = directory.appendingPathComponent("two-tracks.m4a")
            guard run(ffmpeg, [
                "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.5",
                "-f", "lavfi", "-i", "sine=frequency=1760:sample_rate=48000:duration=0.5",
                "-filter_complex", "[0:a]aformat=channel_layouts=stereo[a0];[1:a]aformat=channel_layouts=stereo[a1]",
                "-map", "[a0]", "-map", "[a1]",
                "-c:a", "aac",
                "-disposition:a:0", "default",
                "-disposition:a:1", "0",
                tracks.path,
            ]) else { return "could not write the two-track fixture" }

            let tones = try MediaFile(path: tracks.path)
            if tones.probe.audioTracks.count != 2 {
                return "two-track file reported \(tones.probe.audioTracks.count) audio tracks"
            }
            let low = try crossings(in: tones, seconds: 0.35)
            guard let other = tones.probe.audioTracks.first(where: { $0.streamIndex != tones.audioStream }) else {
                return "two-track file has no second stream"
            }
            try tones.selectAudio(stream: other.streamIndex)
            try tones.seek(to: 0)
            let high = try crossings(in: tones, seconds: 0.35)
            let quiet = max(1, min(low, high))
            let ratio = Double(max(low, high)) / Double(quiet)
            if quiet < 40 || ratio < 2 {
                return "audio track switch stayed at \(low) crossings then \(high)"
            }
            print("ok  hardware and audio tracks")
            if let error = try shortTrackSwitchChecks(ffmpeg: ffmpeg, directory: directory) { return error }
            if let error = try frameCadenceChecks(ffmpeg: ffmpeg, directory: directory) { return error }
            return nil
        } catch {
            return "playback fixtures: \(error.localizedDescription)"
        }
    }

    /// The default soundtrack ends while the picture continues. A later track
    /// must bring samples back, and the clock decision follows that.
    private static func shortTrackSwitchChecks(ffmpeg: String, directory: URL) throws -> String? {
        let movie = directory.appendingPathComponent("short-then-long.mp4")
        guard run(ffmpeg, [
            "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
            "-f", "lavfi", "-i", "color=c=red:s=320x180:r=25:d=1.2",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.2",
            "-f", "lavfi", "-i", "sine=frequency=1760:sample_rate=48000:duration=1.2",
            "-filter_complex", "[1:a]aformat=channel_layouts=stereo[a0];[2:a]aformat=channel_layouts=stereo[a1]",
            "-map", "0:v", "-map", "[a0]", "-map", "[a1]",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-disposition:a:0", "default",
            "-disposition:a:1", "0",
            movie.path,
        ]) else { return "could not write the short-track switch fixture" }

        let media = try MediaFile(path: movie.path)
        if media.probe.audioTracks.count != 2 {
            return "short-track fixture reported \(media.probe.audioTracks.count) audio tracks"
        }
        let shortIndex = media.probe.audioTracks[0].streamIndex
        if media.audioStream != shortIndex {
            return "short-track fixture opened stream \(media.audioStream) instead of the short track"
        }
        if !media.expectsAudio {
            return "the short soundtrack was not expected at the start"
        }

        var pictureTime = 0.0
        var sawPicture = false
        var heardShort = false
        var endedBeforeEOF = false
        for _ in 0..<8000 {
            switch try media.next() {
            case .eof:
                if !heardShort { return "the short soundtrack produced no audio" }
                if media.expectsAudio {
                    return "the short soundtrack was still expected at decoder EOF"
                }
                return "the picture was still at \(format(pictureTime)) when the file ended"
            case let .video(pts, _, _, _):
                pictureTime = pts
                sawPicture = true
            case .audio:
                heardShort = true
            }
            if heardShort && sawPicture && pictureTime >= 0.35 && !media.expectsAudio {
                endedBeforeEOF = true
                break
            }
        }
        if !endedBeforeEOF {
            if !heardShort { return "the short soundtrack produced no audio" }
            return "the short soundtrack did not end before the picture reached \(format(pictureTime))"
        }
        if !PlaybackClock.shouldFollowHost(hasAudio: true, audioIncoming: false, queuedFrames: 0) {
            return "the picture stayed on the audio clock after the short soundtrack"
        }

        guard let longer = media.probe.audioTracks.first(where: { $0.streamIndex != shortIndex }) else {
            return "short-track fixture has no longer stream"
        }
        try media.selectAudio(stream: longer.streamIndex)
        try media.seek(to: pictureTime)
        if !media.expectsAudio {
            return "the longer soundtrack was not expected after the switch"
        }

        var changes = 0
        var previous = Float(0)
        var seen = 0
        var frames = 0
        var rate = 48000
        var queued = 0
        while rate > 0 && Double(frames) / Double(rate) < 0.12 {
            switch try media.next() {
            case .eof:
                return "the longer soundtrack ended after \(changes) crossings"
            case .video:
                continue
            case let .audio(_, sampleRate, channels, chunk):
                if sampleRate > 0 { rate = sampleRate }
                let step = max(1, channels)
                var index = 0
                var chunkFrames = 0
                while index < chunk.count {
                    let sample = chunk[index]
                    if seen > 0 && ((previous <= 0 && sample > 0) || (previous >= 0 && sample < 0)) {
                        changes += 1
                    }
                    previous = sample
                    seen += 1
                    frames += 1
                    chunkFrames += 1
                    index += step
                }
                if queued == 0 && chunkFrames > 0 {
                    queued = chunkFrames
                    if !media.expectsAudio {
                        return "the longer soundtrack ended before its samples could play"
                    }
                    if !PlaybackClock.shouldReturnToAudio(
                        hasAudio: true, audioIncoming: true, queuedFrames: queued
                    ) {
                        return "buffered audio did not take the clock back"
                    }
                }
            }
        }
        // 440 Hz would cross about 100 times in this window. 1760 Hz crosses about four times as often.
        if changes < 200 {
            return "the longer soundtrack measured \(changes) crossings"
        }
        print("ok  short track switch")
        return nil
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// 120 fps and 240 fps video must not convert every picture. A 30 fps and
    /// a 60 fps clip still keep their frames.
    private static func frameCadenceChecks(ffmpeg: String, directory: URL) throws -> String? {
        let high = directory.appendingPathComponent("fps240.mp4")
        guard run(ffmpeg, [
            "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
            "-f", "lavfi", "-i", "color=c=gray:s=320x180:r=240:d=0.5",
            "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-bf", "0",
            high.path,
        ]) else { return "could not write the 240 fps fixture" }
        let highCount = try pictureCount(path: high.path, until: 0.45)
        if highCount < 20 || highCount > 40 {
            return "240 fps kept \(highCount) pictures"
        }

        let film = directory.appendingPathComponent("fps60.mp4")
        guard run(ffmpeg, [
            "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
            "-f", "lavfi", "-i", "color=c=gray:s=320x180:r=60:d=0.5",
            "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-bf", "0",
            film.path,
        ]) else { return "could not write the 60 fps fixture" }
        let filmCount = try pictureCount(path: film.path, until: 0.45)
        if filmCount < 24 {
            return "60 fps kept only \(filmCount) pictures"
        }

        let normal = directory.appendingPathComponent("fps30.mp4")
        guard run(ffmpeg, [
            "-hide_banner", "-loglevel", "error", "-y", "-nostdin",
            "-f", "lavfi", "-i", "color=c=gray:s=320x180:r=30:d=0.5",
            "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
            "-bf", "0",
            normal.path,
        ]) else { return "could not write the 30 fps fixture" }
        let normalCount = try pictureCount(path: normal.path, until: 0.45)
        if normalCount < 12 {
            return "30 fps kept only \(normalCount) pictures"
        }
        print("ok  frame cadence")
        return nil
    }

    private static func pictureCount(path: String, until: Double) throws -> Int {
        let media = try MediaFile(path: path)
        var count = 0
        for _ in 0..<4000 {
            switch try media.next() {
            case .eof, .audio:
                return count
            case let .video(pts, _, _, _):
                if pts > until { return count }
                count += 1
            }
        }
        return count
    }

    private static func picturesKept(in media: MediaFile) throws -> Int {
        var held = 0
        var audioSeconds = 0.0
        var samples = 0
        for _ in 0..<4000 {
            let expecting = media.expectsAudio
            if !DecodePace.shouldDecode(
                frameCount: held,
                audioSeconds: audioSeconds,
                hasAudio: media.probe.hasAudio,
                hasVideo: media.probe.hasVideo,
                expectingAudio: expecting,
                playing: true,
                eof: false,
                primed: held > 0,
                fps: media.probe.fps
            ) {
                return held
            }
            let hold = held >= DecodePace.videoCap(expectingAudio: expecting, fps: media.probe.fps)
            switch try media.pull(holdingVideo: hold) {
            case .held, .chunk(.eof):
                return held
            case let .chunk(.video(_, _, _, picture)):
                if hold { continue }
                if held == 0 {
                    let color = sampleColor(picture)
                    if color.r < color.g + 20 || color.r < 80 {
                        throw PlaybackError(message: "hardware picture is not red (r \(color.r) g \(color.g) b \(color.b))")
                    }
                }
                held += 1
            case let .chunk(.audio(_, rate, channels, chunk)):
                let frames = channels > 0 ? chunk.count / channels : 0
                samples += frames
                if rate > 0 { audioSeconds = Double(samples) / Double(rate) }
            }
        }
        return held
    }

    private static func crossings(in media: MediaFile, seconds: Double) throws -> Int {
        var changes = 0
        var previous = Float(0)
        var seen = 0
        var frames = 0
        while Double(frames) / 48000 < seconds {
            switch try media.next() {
            case .eof, .video:
                return changes
            case let .audio(_, _, channels, chunk):
                let step = max(1, channels)
                var index = 0
                while index < chunk.count {
                    let sample = chunk[index]
                    if seen > 0 && ((previous <= 0 && sample > 0) || (previous >= 0 && sample < 0)) {
                        changes += 1
                    }
                    previous = sample
                    seen += 1
                    frames += 1
                    index += step
                }
            }
        }
        return changes
    }

    private static func ffmpegBinary() -> String? {
        for path in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    @discardableResult
    private static func run(_ binary: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: binary)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return false
        }
        return task.terminationStatus == 0
    }

    private static func sampleColor(_ picture: DecodedPicture) -> (r: Double, g: Double, b: Double) {
        switch picture {
        case let .bgra(data):
            return average(data)
        case let .buffer(buffer):
            return average(buffer)
        }
    }

    private static func average(_ buffer: CVPixelBuffer) -> (r: Double, g: Double, b: Double) {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return (0, 0, 0) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return (0, 0, 0) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        if format == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(buffer) {
            return averageBGRA(
                base.assumingMemoryBound(to: UInt8.self),
                width: width,
                height: height,
                stride: CVPixelBufferGetBytesPerRow(buffer)
            )
        }
        let videoRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard videoRange || fullRange,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return (0, 0, 0) }
        let yBytes = yBase.assumingMemoryBound(to: UInt8.self)
        let uvBytes = uvBase.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        var r = 0.0
        var g = 0.0
        var b = 0.0
        let samples = 8
        var count = 0
        for gy in 0..<samples {
            for gx in 0..<samples {
                let x = min(width - 1, (width * (gx * 2 + 1)) / (samples * 2))
                let y = min(height - 1, (height * (gy * 2 + 1)) / (samples * 2))
                let luma = Double(yBytes[y * yStride + x])
                let uvIndex = (y / 2) * uvStride + (x / 2) * 2
                guard uvIndex + 1 < uvStride * ((height + 1) / 2) else { continue }
                let cb = Double(uvBytes[uvIndex])
                let cr = Double(uvBytes[uvIndex + 1])
                let rgb = yuvToRGB(y: luma, cb: cb, cr: cr, videoRange: videoRange)
                r += rgb.0
                g += rgb.1
                b += rgb.2
                count += 1
            }
        }
        guard count > 0 else { return (0, 0, 0) }
        return (r / Double(count), g / Double(count), b / Double(count))
    }

    private static func averageBGRA(_ bytes: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> (r: Double, g: Double, b: Double) {
        var r = 0.0
        var g = 0.0
        var b = 0.0
        let samples = 8
        var count = 0
        for gy in 0..<samples {
            for gx in 0..<samples {
                let x = min(width - 1, (width * (gx * 2 + 1)) / (samples * 2))
                let y = min(height - 1, (height * (gy * 2 + 1)) / (samples * 2))
                let offset = y * stride + x * 4
                b += Double(bytes[offset])
                g += Double(bytes[offset + 1])
                r += Double(bytes[offset + 2])
                count += 1
            }
        }
        return (r / Double(count), g / Double(count), b / Double(count))
    }

    private static func yuvToRGB(y: Double, cb: Double, cr: Double, videoRange: Bool) -> (Double, Double, Double) {
        let luma: Double
        let u: Double
        let v: Double
        if videoRange {
            luma = (y - 16) / 219
            u = (cb - 128) / 224
            v = (cr - 128) / 224
        } else {
            luma = y / 255
            u = (cb - 128) / 128
            v = (cr - 128) / 128
        }
        let red = min(1, max(0, luma + 1.5748 * v)) * 255
        let green = min(1, max(0, luma - 0.1873 * u - 0.4681 * v)) * 255
        let blue = min(1, max(0, luma + 1.8556 * u)) * 255
        return (red, green, blue)
    }

    private static func average(_ bgra: Data) -> (r: Double, g: Double, b: Double) {
        var r = 0.0
        var g = 0.0
        var b = 0.0
        let pixels = bgra.count / 4
        guard pixels > 0 else { return (0, 0, 0) }
        bgra.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for pixel in 0..<pixels {
                let offset = pixel * 4
                b += Double(bytes[offset])
                g += Double(bytes[offset + 1])
                r += Double(bytes[offset + 2])
            }
        }
        return (r / Double(pixels), g / Double(pixels), b / Double(pixels))
    }

    private static func writeWAV(url: URL, rate: Int, channels: Int, samples: [Int16]) throws {
        var data = Data()
        func appendASCII(_ text: String) { data.append(contentsOf: text.utf8) }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 2))
        }
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            data.append(Data(bytes: &little, count: 4))
        }
        let dataBytes = samples.count * 2
        appendASCII("RIFF")
        append32(UInt32(36 + dataBytes))
        appendASCII("WAVE")
        appendASCII("fmt ")
        append32(16)
        append16(1)
        append16(UInt16(channels))
        append32(UInt32(rate))
        append32(UInt32(rate * channels * 2))
        append16(UInt16(channels * 2))
        append16(16)
        appendASCII("data")
        append32(UInt32(dataBytes))
        for sample in samples {
            append16(UInt16(bitPattern: sample))
        }
        try data.write(to: url)
    }

    private static func writeColorY4M(url: URL) throws {
        let width = 16
        let height = 16
        var data = Data("YUV4MPEG2 W16 H16 F25:1 Ip A1:1 C444\n".utf8)
        let frames = [
            (UInt8(220), UInt8(10), UInt8(10)),
            (UInt8(10), UInt8(200), UInt8(20)),
        ]
        for rgb in frames {
            data.append(contentsOf: "FRAME\n".utf8)
            var yPlane = [UInt8]()
            var uPlane = [UInt8]()
            var vPlane = [UInt8]()
            yPlane.reserveCapacity(width * height)
            let yuv = rgbToYUV(rgb.0, rgb.1, rgb.2)
            for _ in 0..<(width * height) {
                yPlane.append(yuv.0)
                uPlane.append(yuv.1)
                vPlane.append(yuv.2)
            }
            data.append(contentsOf: yPlane)
            data.append(contentsOf: uPlane)
            data.append(contentsOf: vPlane)
        }
        try data.write(to: url)
    }

    private static func rgbToYUV(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> (UInt8, UInt8, UInt8) {
        let rf = Double(r)
        let gf = Double(g)
        let bf = Double(b)
        let y = 0.299 * rf + 0.587 * gf + 0.114 * bf
        let u = 128 + (-0.168736 * rf - 0.331264 * gf + 0.5 * bf)
        let v = 128 + (0.5 * rf - 0.418688 * gf - 0.081312 * bf)
        return (clampByte(y), clampByte(u), clampByte(v))
    }

    private static func clampByte(_ value: Double) -> UInt8 {
        if value < 0 { return 0 }
        if value > 255 { return 255 }
        return UInt8(value.rounded())
    }
}

enum ProbeCommand {
    static func run(path: String) -> Int32 {
        do {
            let media = try MediaFile(path: path)
            let probe = media.probe
            print(URL(fileURLWithPath: path).lastPathComponent)
            if !probe.container.isEmpty { print("container  \(probe.container)") }
            if probe.duration > 0 { print(String(format: "duration   %.3f s", probe.duration)) }
            if probe.hasVideo {
                let hardware = probe.videoHardware ? "  hardware" : ""
                print("video      \(probe.videoCodec) \(probe.width)x\(probe.height) \(String(format: "%.3f", probe.fps)) fps\(hardware)")
            }
            if probe.hasAudio {
                print("audio      \(probe.audioCodec) \(probe.sampleRate) Hz \(probe.sourceChannels) ch")
            }
            if probe.audioTracks.count > 1 {
                for track in probe.audioTracks {
                    let mark = track.streamIndex == probe.audioStream ? "*" : " "
                    print("track     \(mark) \(track.label)")
                }
            }
            if !probe.title.isEmpty { print("title      \(probe.title)") }
            if !probe.artist.isEmpty { print("artist     \(probe.artist)") }
            return 0
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}

enum DecodeCommand {
    static func run(path: String, seconds: Double) -> Int32 {
        do {
            let media = try MediaFile(path: path)
            var pictures = 0
            var audioFrames = 0
            var peak = Float(0)
            var limit = seconds
            if limit <= 0 { limit = media.probe.duration > 0 ? media.probe.duration : 1_000_000 }
            while true {
                switch try media.next() {
                case .eof:
                    report(pictures: pictures, audioFrames: audioFrames, peak: peak)
                    return (pictures > 0 || audioFrames > 0) ? 0 : 1
                case let .video(pts, _, _, _):
                    pictures += 1
                    if pts > limit { report(pictures: pictures, audioFrames: audioFrames, peak: peak); return 0 }
                case let .audio(pts, _, _, samples):
                    audioFrames += samples.count / 2
                    for sample in samples { peak = max(peak, abs(sample)) }
                    if pts > limit { report(pictures: pictures, audioFrames: audioFrames, peak: peak); return 0 }
                }
            }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func report(pictures: Int, audioFrames: Int, peak: Float) {
        print("pictures \(pictures)")
        print("audio-frames \(audioFrames)")
        print(String(format: "peak %.4f", peak))
    }
}
