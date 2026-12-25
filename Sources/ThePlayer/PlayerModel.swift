import AppKit
import CoreVideo
import Foundation

enum VolumeStore {
    static let key = "volume"

    static func load(from defaults: UserDefaults = .standard) -> Float {
        guard let object = defaults.object(forKey: key), let number = object as? NSNumber else { return 1 }
        // A stored 0 can come back as a boolean. Silence is a real setting.
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? 1 : 0
        }
        let saved = number.doubleValue
        guard saved >= 0, saved <= 1 else { return 1 }
        return Float(saved)
    }

    static func save(_ volume: Float, to defaults: UserDefaults = .standard) {
        let clamped = min(max(volume, 0), 1)
        defaults.set(NSNumber(value: Double(clamped)), forKey: key)
    }
}

struct PlaylistItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var name: String { url.deletingPathExtension().lastPathComponent }
}

private struct Picture {
    var pts: Double
    var image: CGImage?
    var buffer: CVPixelBuffer?
    var pixelAspect: Double
}

private struct OpenRequest {
    var url: URL
    var autoplay: Bool
    var token: Int
}

private final class HostClock {
    private var origin = 0.0
    private var anchor = CACurrentMediaTime()
    private var frozen = 0.0
    private var running = false

    func reset(to time: Double, running: Bool) {
        origin = time
        frozen = time
        anchor = CACurrentMediaTime()
        self.running = running
    }

    func setRunning(_ on: Bool) {
        if on == running { return }
        if on {
            origin = frozen
            anchor = CACurrentMediaTime()
            running = true
        } else {
            frozen = mediaTime
            running = false
        }
    }

    var mediaTime: Double {
        running ? origin + (CACurrentMediaTime() - anchor) : frozen
    }
}

final class PlayerModel: ObservableObject {
    @Published var playlist: [PlaylistItem] = []
    @Published var currentID: UUID?
    @Published var title = "The Player"
    @Published var artist = ""
    @Published var detail = ""
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var isPlaying = false
    @Published var volume: Float = 1
    @Published var isMuted = false
    @Published var hasVideo = false
    @Published var hasAudio = false
    @Published var status = "Drop audio or video"
    @Published var showPlaylist = false
    @Published var cover: CGImage?
    @Published var ended = false
    @Published var isScrubbing = false
    @Published var subtitleTracks: [SubtitleTrack] = []
    @Published var subtitleText = ""
    @Published var subtitlesEnabled = true
    @Published var activeSubtitleID: UUID?
    @Published var audioTracks: [AudioTrackInfo] = []
    @Published var activeAudioStream = -1
    @Published var isFullScreen = false
    @Published var fileInfo: FileInfo?
    @Published var equalizerPresetID = EqualizerPreset.flatID
    @Published var equalizerGains = Array(repeating: Float(0), count: EqualizerPreset.bandCount)

    var equalizerPresetName: String { EqualizerPreset.name(for: equalizerPresetID) }
    let equalizerProcessor = EqualizerProcessor()

    weak var window: NSWindow?
    var onPointer: (() -> Void)?
    private weak var videoView: PlayerVideoView?
    private let clock = HostClock()
    private var timer: Timer?
    private var audio: AudioOutput?
    private var boundRing: PCMRing?
    private var session = 0
    private var rotation = 0.0
    private var pixelAspect = 1.0
    private var fps = 0.0
    private var sawVideo = false
    private var videoTail = false
    private var accepting = true
    private var queuedSubtitleFiles: [URL] = []
    private var subtitleJob = 0
    private var fileSubtitles: [SubtitleTrack] = []
    private var embeddedSubtitles: [SubtitleTrack] = []
    private var subtitleChoiceIsManual = false
    private var mediaReady = false
    private var infoProbe: MediaProbe?
    private var infoURL: URL?
    private var menuDepth = 0
    private var menuObservers: [NSObjectProtocol] = []
    private let subtitleQueue = DispatchQueue(label: "com.tim.theplayer.subtitles", qos: .utility)

    private let state = State()
    private let thread: DecodeThread

    static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpeg", "mpg", "ts", "m2ts", "mts",
        "vob", "ogv", "ogg", "ogm", "3gp", "3g2", "asf", "rm", "rmvb", "divx", "f4v", "mxf", "nut",
        "y4m", "ivf", "hevc", "h264", "264", "m2v", "mpv", "dv", "mjpeg", "mjpg",
        "mp3", "m4a", "aac", "wav", "wave", "aiff", "aif", "aifc", "flac", "opus", "oga", "wma",
        "alac", "caf", "ac3", "eac3", "dts", "mka", "ape", "wv", "tta", "tak", "spx", "amr", "au",
        "snd", "mp2", "mpa", "ra", "mpc", "dsf", "dff", "m4b", "aa", "aax", "wma", "pcm",
    ]

    init() {
        volume = VolumeStore.load()
        let storedEQ = EqualizerSettings.load()
        equalizerPresetID = storedEQ.presetID
        equalizerGains = storedEQ.gains
        equalizerProcessor.setGains(storedEQ.gains)
        let thread = DecodeThread()
        self.thread = thread
        thread.owner = self
        thread.start()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let center = NotificationCenter.default
        menuObservers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.menuDepth += 1
        })
        menuObservers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.menuDepth = max(0, self.menuDepth - 1)
        })
    }

    func shutdown() {
        accepting = false
        state.mutate { $0.stop = true }
        audio?.stop()
        audio = nil
        timer?.invalidate()
        timer = nil
        for observer in menuObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        menuObservers.removeAll()
        thread.join()
    }

    func attach(videoView: PlayerVideoView) {
        self.videoView = videoView
    }

    func open(urls: [URL]) {
        let gathered = gather(urls)
        if gathered.media.isEmpty {
            if !gathered.subtitles.isEmpty, currentID != nil {
                addSubtitleFiles(gathered.subtitles)
                return
            }
            status = gathered.subtitles.isEmpty
                ? "No audio or video in that folder"
                : "Open a video before the subtitle file."
            return
        }
        queuedSubtitleFiles = gathered.subtitles
        let items = gathered.media.map { PlaylistItem(url: $0) }
        playlist = items
        showPlaylist = items.count > 1
        play(item: items[0].id, autoplay: true)
    }

    func openPanel(directories: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = !directories
        panel.title = directories ? "Open Folder" : "Open"
        panel.prompt = "Open"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        open(urls: panel.urls)
    }

    func play(item id: UUID, autoplay: Bool) {
        guard let index = playlist.firstIndex(where: { $0.id == id }) else { return }
        currentID = id
        let url = playlist[index].url
        session += 1
        let token = session
        ended = false
        mediaReady = false
        isPlaying = false
        position = 0
        duration = 0
        hasVideo = false
        hasAudio = false
        audioTracks = []
        activeAudioStream = -1
        cover = nil
        artist = ""
        detail = ""
        infoProbe = nil
        infoURL = nil
        fileInfo = nil
        title = playlist[index].name
        status = "Opening…"
        window?.title = playlist[index].name
        videoView?.clear()
        sawVideo = false
        videoTail = false
        let extras = queuedSubtitleFiles
        queuedSubtitleFiles = []
        beginSubtitles(for: url, token: token, extras: extras)
        // Drop the previous engine now. Waiting until the new file finishes
        // opening left a silent video attached to the previous soundtrack.
        releaseAudio()
        clock.reset(to: 0, running: false)
        state.mutate {
            $0.pending = OpenRequest(url: url, autoplay: autoplay, token: token)
            $0.seek = nil
            $0.audioStream = nil
            $0.eof = false
            $0.playing = false
            $0.audioIncoming = true
            $0.frames.removeAll()
            $0.presented = 0
        }
    }

    func togglePlay() {
        if playlist.isEmpty { return }
        if ended {
            seek(to: 0)
            play()
            return
        }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard currentID != nil, mediaReady else { return }
        ended = false
        isPlaying = true
        state.mutate { $0.playing = true }
        let incoming = state.read { $0.audioIncoming }
        let queued = boundRing?.availableFrames ?? 0
        if videoTail && PlaybackClock.shouldReturnToAudio(hasAudio: hasAudio, audioIncoming: incoming, queuedFrames: queued) {
            videoTail = false
        }
        // After the audio track has finished, the picture follows the host clock.
        if !hasAudio || videoTail {
            clock.setRunning(true)
            return
        }
        clock.setRunning(false)
        startAudioEngine()
    }

    private func startAudioEngine() {
        // A video file has no samples of its own. Starting the previous file's
        // engine here would play that soundtrack under the new picture.
        guard let output = audio else {
            status = "The speakers rejected this audio."
            pause()
            return
        }
        output.setVolume(isMuted ? 0 : volume)
        do {
            try output.start()
            output.setVolume(isMuted ? 0 : volume)
        } catch {
            status = error.localizedDescription
            pause()
        }
    }

    func pause() {
        isPlaying = false
        state.mutate { $0.playing = false }
        clock.setRunning(false)
        audio?.pause()
    }

    func next() {
        guard let id = currentID, let index = playlist.firstIndex(where: { $0.id == id }) else { return }
        let nextIndex = index + 1
        guard playlist.indices.contains(nextIndex) else { return }
        play(item: playlist[nextIndex].id, autoplay: true)
    }

    func previous() {
        if position > 3 {
            seek(to: 0)
            return
        }
        guard let id = currentID, let index = playlist.firstIndex(where: { $0.id == id }) else { return }
        if index == 0 {
            seek(to: 0)
            return
        }
        play(item: playlist[index - 1].id, autoplay: true)
    }

    func seek(to time: Double) {
        let limit = duration > 0 ? duration : max(time, 0)
        let clamped = min(max(0, time), limit)
        position = clamped
        ended = false
        boundRing?.reset(origin: clamped)
        clock.reset(to: clamped, running: isPlaying && !hasAudio)
        sawVideo = false
        videoTail = false
        state.mutate {
            $0.seek = clamped
            $0.eof = false
            $0.frames.removeAll()
            $0.presented = clamped
            // The decoder clears the run-out flag on seek. Assume more audio
            // until it says otherwise, or an empty ring hands the clock over again.
            if hasAudio { $0.audioIncoming = true }
        }
    }

    func setScrubbing(_ editing: Bool) {
        isScrubbing = editing
        if !editing {
            seek(to: position)
        }
    }

    func nudge(by seconds: Double) {
        let base = isScrubbing ? position : displayTime()
        seek(to: base + seconds)
    }

    func setVolume(_ value: Float) {
        volume = min(max(0, value), 1)
        if volume > 0 { isMuted = false }
        VolumeStore.save(volume)
        audio?.setVolume(isMuted ? 0 : volume)
    }

    func selectEqualizerPreset(_ id: String) {
        let presetID: String
        let gains: [Float]
        if id == EqualizerPreset.customID {
            presetID = EqualizerPreset.customID
            gains = equalizerGains
        } else if let choice = EqualizerPreset.choice(id: id) {
            presetID = choice.id
            gains = choice.gains
        } else {
            return
        }
        applyEqualizer(presetID: presetID, gains: gains)
    }

    func setEqualizerBand(_ index: Int, gain: Float) {
        guard equalizerGains.indices.contains(index) else { return }
        let clamped = min(12, max(-12, gain))
        guard equalizerGains[index] != clamped || equalizerPresetID != EqualizerPreset.customID else { return }
        var gains = equalizerGains
        gains[index] = clamped
        applyEqualizer(presetID: EqualizerPreset.customID, gains: gains)
    }

    private func applyEqualizer(presetID: String, gains: [Float]) {
        equalizerPresetID = presetID
        equalizerGains = gains
        equalizerProcessor.setGains(gains)
        EqualizerSettings.save(presetID: presetID, gains: gains)
    }

    func toggleMute() {
        isMuted.toggle()
        audio?.setVolume(isMuted ? 0 : volume)
    }

    func selectAudio(stream index: Int) {
        guard audioTracks.contains(where: { $0.streamIndex == index }) else { return }
        guard index != activeAudioStream else { return }
        activeAudioStream = index
        state.mutate { $0.audioStream = index }
        publishFileInfo()
    }

    func togglePlaylist() {
        showPlaylist.toggle()
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard window != nil, NSApp.keyWindow === window || NSApp.keyWindow === nil else { return false }
        if menuDepth > 0 { return false }
        if event.modifierFlags.contains(.command) { return false }
        if event.keyCode == 49 {
            if !event.isARepeat { togglePlay() }
            return true
        }
        if event.keyCode == 123 {
            nudge(by: event.modifierFlags.contains(.shift) ? -30 : -5)
            return true
        }
        if event.keyCode == 124 {
            nudge(by: event.modifierFlags.contains(.shift) ? 30 : 5)
            return true
        }
        if event.keyCode == 126 {
            setVolume(volume + 0.05)
            return true
        }
        if event.keyCode == 125 {
            setVolume(volume - 0.05)
            return true
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "m":
            if !event.isARepeat { toggleMute() }
            return true
        case "f":
            if !event.isARepeat { toggleFullScreen() }
            return true
        case "l":
            if !event.isARepeat { togglePlaylist() }
            return true
        case "s", "c":
            if !event.isARepeat { toggleSubtitles() }
            return true
        default:
            return false
        }
    }

    func toggleSubtitles() {
        subtitleChoiceIsManual = true
        if subtitlesEnabled, activeSubtitleID != nil {
            subtitlesEnabled = false
            subtitleText = ""
            return
        }
        guard let track = subtitleTracks.first(where: { $0.id == activeSubtitleID }) ?? preferredTrack(in: subtitleTracks) else {
            status = "No subtitles"
            return
        }
        subtitlesEnabled = true
        activeSubtitleID = track.id
        updateSubtitle(at: isScrubbing ? position : displayTime())
    }

    func selectSubtitle(_ id: UUID?) {
        subtitleChoiceIsManual = true
        if let id, subtitleTracks.contains(where: { $0.id == id }) {
            subtitlesEnabled = true
            activeSubtitleID = id
            updateSubtitle(at: isScrubbing ? position : displayTime())
            return
        }
        subtitlesEnabled = false
        activeSubtitleID = nil
        subtitleText = ""
    }

    func openSubtitlePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.title = "Open Subtitle"
        panel.prompt = "Open"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        if currentID == nil {
            open(urls: panel.urls)
            return
        }
        addSubtitleFiles(panel.urls)
    }

    func takeDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let box = URLBox()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                defer { group.leave() }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let found = item as? URL {
                    url = found
                } else if let text = item as? String {
                    url = URL(string: text)
                } else {
                    url = nil
                }
                if let url { box.add(url) }
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.open(urls: box.urls)
        }
        return true
    }

    // MARK: - Decode thread

    fileprivate func decodeLoop() {
        var media: MediaFile?
        var access: SecurityAccess?
        var ring: PCMRing?
        var ringOriginSet = false
        var fileHasAudio = false
        var fileHasVideo = false
        var fileFPS = 0.0
        var aspect = 1.0

        while !state.read({ $0.stop }) {
            if let request = state.takePending() {
                media = nil
                access = nil
                ring = nil
                ringOriginSet = false
                fileHasAudio = false
                fileHasVideo = false
                fileFPS = 0
                openFile(
                    request,
                    media: &media,
                    access: &access,
                    ring: &ring,
                    ringOriginSet: &ringOriginSet,
                    fileHasAudio: &fileHasAudio,
                    fileHasVideo: &fileHasVideo,
                    fileFPS: &fileFPS,
                    aspect: &aspect
                )
                continue
            }
            if media != nil, let stream = state.takeAudioStream(), let media {
                let previous = media.audioStream
                do {
                    try media.selectAudio(stream: stream)
                    let at = state.read { $0.presented }
                    performSeek(
                        target: max(0, at),
                        media: media,
                        ring: &ring,
                        ringOriginSet: &ringOriginSet
                    )
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if self.activeAudioStream == stream {
                            self.activeAudioStream = previous
                        }
                        self.status = message
                    }
                }
                continue
            }
            if let target = state.takeSeek() {
                performSeek(
                    target: target,
                    media: media,
                    ring: &ring,
                    ringOriginSet: &ringOriginSet
                )
                continue
            }
            guard media != nil else {
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            discardShownFrames()
            let playing = state.read { $0.playing }
            let eof = state.read { $0.eof }
            let frameCount = state.read { $0.frames.count }
            let audioSeconds = ring?.availableSeconds ?? 0
            _ = access?.url
            let expecting = media?.expectsAudio ?? false
            state.mutate { $0.audioIncoming = expecting }
            let primed = (!fileHasAudio || audioSeconds > 0.15) && (!fileHasVideo || frameCount >= 1)
            let decode = DecodePace.shouldDecode(
                frameCount: frameCount,
                audioSeconds: audioSeconds,
                hasAudio: fileHasAudio,
                hasVideo: fileHasVideo,
                expectingAudio: expecting,
                playing: playing,
                eof: eof,
                primed: primed,
                fps: fileFPS
            )
            if !decode {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            let cap = DecodePace.videoCap(expectingAudio: expecting, fps: fileFPS)
            pump(
                media: media,
                ring: &ring,
                ringOriginSet: &ringOriginSet,
                aspect: aspect,
                holdVideo: fileHasVideo && frameCount >= cap
            )
        }
        media = nil
    }

    private func openFile(
        _ request: OpenRequest,
        media: inout MediaFile?,
        access: inout SecurityAccess?,
        ring: inout PCMRing?,
        ringOriginSet: inout Bool,
        fileHasAudio: inout Bool,
        fileHasVideo: inout Bool,
        fileFPS: inout Double,
        aspect: inout Double
    ) {
        let scoped = SecurityAccess(request.url)
        do {
            let opened = try MediaFile(path: request.url.path)
            media = opened
            access = scoped
            var probe = opened.probe
            fileHasAudio = probe.hasAudio
            fileHasVideo = probe.hasVideo
            fileFPS = probe.fps
            aspect = probe.pixelAspect
            state.mutate {
                $0.frames.removeAll()
                $0.eof = false
                $0.lastVideoPTS = nil
                $0.lastVideoDuration = probe.fps > 1 ? 1 / probe.fps : 0.04
            }
            if probe.hasAudio, probe.sampleRate > 0 {
                let created = PCMRing(rate: probe.sampleRate, channels: 2, seconds: 3)
                ring = created
                ringOriginSet = false
                publishRing(created, token: request.token)
            } else {
                ring = nil
            }
            var steps = 0
            while steps < 8000 && !state.read({ $0.stop || $0.pending != nil || $0.seek != nil }) {
                let audioReady = !probe.hasAudio || (ring?.availableSeconds ?? 0) >= 0.2
                let videoReady = !probe.hasVideo || state.read { !$0.frames.isEmpty }
                let done = state.read { $0.eof }
                if (audioReady && videoReady) || done { break }
                let count = state.read { $0.frames.count }
                let expecting = opened.expectsAudio
                let cap = DecodePace.videoCap(expectingAudio: expecting, fps: probe.fps)
                if count >= cap && !expecting { break }
                pump(
                    media: media,
                    ring: &ring,
                    ringOriginSet: &ringOriginSet,
                    aspect: aspect,
                    holdVideo: count >= cap
                )
                steps += 1
            }
            probe.videoHardware = opened.videoUsesHardware
            let incoming = opened.expectsAudio
            state.mutate { $0.audioIncoming = incoming }
            publishOpen(probe, url: request.url, autoplay: request.autoplay, token: request.token)
        } catch {
            media = nil
            access = nil
            ring = nil
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == request.token else { return }
                self.mediaReady = false
                self.isPlaying = false
                self.clock.setRunning(false)
                self.state.mutate { $0.playing = false }
                self.status = message
                self.hasVideo = false
                self.hasAudio = false
                self.audioTracks = []
                self.activeAudioStream = -1
                self.releaseAudio()
            }
        }
    }

    private func performSeek(target: Double, media: MediaFile?, ring: inout PCMRing?, ringOriginSet: inout Bool) {
        guard let media else { return }
        do {
            try media.seek(to: target)
            ring?.reset(origin: target)
            equalizerProcessor.noteDiscontinuity()
            ringOriginSet = true
            state.mutate {
                $0.frames.removeAll()
                $0.eof = false
                $0.lastVideoPTS = nil
                $0.audioIncoming = media.expectsAudio
            }
        } catch {
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                self?.status = message
            }
        }
    }

    private func pump(
        media: MediaFile?,
        ring: inout PCMRing?,
        ringOriginSet: inout Bool,
        aspect: Double,
        holdVideo: Bool = false
    ) {
        guard let media else { return }
        if state.read({ $0.pending != nil || $0.seek != nil || $0.stop }) { return }
        do {
            let pulled = try media.pull(holdingVideo: holdVideo)
            let chunk: MediaChunk
            switch pulled {
            case .held:
                Thread.sleep(forTimeInterval: 0.01)
                return
            case let .chunk(value):
                chunk = value
            }
            switch chunk {
            case .eof:
                state.mutate { $0.eof = true }
            case let .audio(pts, rate, channels, samples):
                guard channels == 2, rate > 0, !samples.isEmpty else { return }
                if ring == nil || ring?.rate != rate {
                    let created = PCMRing(rate: rate, channels: 2, seconds: 3)
                    ring = created
                    ringOriginSet = false
                    let token = state.read { $0.token }
                    publishRing(created, token: token)
                }
                guard let ring else { return }
                if !ringOriginSet {
                    ring.reset(origin: pts)
                    ringOriginSet = true
                }
                write(samples, to: ring)
            case let .video(pts, width, height, decoded):
                if holdVideo { return }
                let picture: Picture
                switch decoded {
                case let .bgra(bgra):
                    guard let image = cgImage(bgra: bgra, width: width, height: height) else { return }
                    picture = Picture(pts: pts, image: image, buffer: nil, pixelAspect: aspect)
                case let .buffer(buffer):
                    picture = Picture(pts: pts, image: nil, buffer: buffer, pixelAspect: aspect)
                }
                state.mutate { box in
                    box.frames.append(picture)
                    box.lastVideoPTS = pts
                    dropPlayedFrames(&box)
                }
            }
        } catch {
            let message = error.localizedDescription
            state.mutate { $0.eof = true }
            DispatchQueue.main.async { [weak self] in
                self?.status = message
            }
        }
    }

    private func discardShownFrames() {
        state.mutate { dropPlayedFrames(&$0) }
    }

    private func dropPlayedFrames(_ box: inout DecodeBox) {
        let stamps = box.frames.map(\.pts)
        let gone = PictureTiming.obsolete(pts: stamps, presented: box.presented)
        guard !gone.isEmpty else { return }
        for index in gone.sorted(by: >) {
            box.frames.remove(at: index)
        }
    }

    private func write(_ samples: [Float], to ring: PCMRing) {
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var frame = 0
            let total = buffer.count / 2
            while frame < total {
                if state.read({ $0.pending != nil || $0.seek != nil || $0.stop }) { return }
                let wrote = ring.write(base + frame * 2, frames: total - frame)
                if wrote == 0 {
                    Thread.sleep(forTimeInterval: 0.004)
                    continue
                }
                frame += wrote
            }
        }
    }

    private func publishRing(_ ring: PCMRing, token: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == token else { return }
            self.bind(ring: ring)
        }
    }

    private func publishOpen(_ probe: MediaProbe, url: URL, autoplay: Bool, token: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == token else { return }
            self.apply(probe, url: url, autoplay: autoplay)
        }
    }

    private func bind(ring: PCMRing) {
        guard accepting else { return }
        if boundRing === ring, audio != nil { return }
        audio?.stop()
        boundRing = ring
        guard let output = AudioOutput(ring: ring, equalizer: equalizerProcessor) else {
            audio = nil
            status = "The speakers rejected this audio."
            if isPlaying { pause() }
            return
        }
        audio = output
        output.setVolume(isMuted ? 0 : volume)
        if isPlaying {
            do {
                try output.start()
                output.setVolume(isMuted ? 0 : volume)
            } catch {
                status = error.localizedDescription
                pause()
            }
        }
    }

    private func releaseAudio() {
        audio?.stop()
        audio = nil
        boundRing = nil
    }

    private func apply(_ probe: MediaProbe, url: URL, autoplay: Bool) {
        guard accepting else { return }
        hasVideo = probe.hasVideo
        hasAudio = probe.hasAudio
        duration = probe.duration
        rotation = normalizedRotation(probe.rotation)
        pixelAspect = probe.pixelAspect
        fps = probe.fps
        cover = probe.cover
        title = probe.title.isEmpty ? url.deletingPathExtension().lastPathComponent : probe.title
        artist = probe.artist
        detail = describe(probe)
        status = ""
        window?.title = url.lastPathComponent
        position = 0
        ended = false
        audioTracks = probe.audioTracks
        if state.read({ $0.audioStream == nil }) {
            activeAudioStream = probe.audioStream
        }
        infoProbe = probe
        infoURL = url
        publishFileInfo()
        if !probe.hasAudio {
            releaseAudio()
        }
        mediaReady = true
        if probe.textSubtitles > 0 {
            let path = url.path
            let token = session
            let job = subtitleJob
            subtitleQueue.async { [weak self] in
                let embedded = EmbeddedSubtitles.load(path: path)
                DispatchQueue.main.async {
                    guard let self, self.session == token, self.subtitleJob == job else { return }
                    guard !embedded.isEmpty else { return }
                    self.embeddedSubtitles = embedded
                    self.publishSubtitles()
                }
            }
        }
        if autoplay {
            play()
        }
    }

    private func tick() {
        let time = displayTime()
        updateSubtitle(at: isScrubbing ? position : time)
        present(at: time)
        state.mutate { $0.presented = time }
        if !isScrubbing, currentID != nil {
            if abs(time - position) >= 0.04 {
                position = max(0, time)
            }
        }
        guard isPlaying, !ended else { return }
        let incoming = state.read { $0.audioIncoming }
        let queued = boundRing?.availableFrames ?? 0
        if videoTail {
            // A later audio track can start after the picture has already
            // moved onto the host clock. Wait until its samples are buffered.
            if PlaybackClock.shouldReturnToAudio(hasAudio: hasAudio, audioIncoming: incoming, queuedFrames: queued) {
                videoTail = false
                clock.setRunning(false)
                startAudioEngine()
            }
        } else if hasAudio && PlaybackClock.shouldFollowHost(hasAudio: true, audioIncoming: incoming, queuedFrames: queued) {
            // The audio clock stops when the track runs out. The rest of the picture
            // follows the host clock. Waiting for decoder EOF would sit here, because
            // the picture queue stays bounded and the file is not read to the end.
            videoTail = true
            clock.reset(to: time, running: true)
        }
        let eof = state.read { $0.eof }
        guard eof else { return }
        let available = boundRing?.availableFrames ?? 0
        let audioDrained = available == 0
        let snapshot = state.read { ($0.lastVideoPTS, $0.lastVideoDuration) }
        if hasAudio && !audioDrained { return }
        if hasVideo, let last = snapshot.0 {
            let end = last + snapshot.1
            if time + 0.05 < end {
                if hasAudio && audioDrained && !videoTail {
                    videoTail = true
                    clock.reset(to: time, running: true)
                }
                return
            }
        }
        finish()
    }

    private func present(at time: Double) {
        let picture = state.read { box -> Picture? in
            let stamps = box.frames.map(\.pts)
            guard let index = PictureTiming.index(pts: stamps, at: time) else { return nil }
            return box.frames[index]
        }
        if let picture {
            sawVideo = true
            videoView?.present(
                image: picture.image,
                buffer: picture.buffer,
                pixelAspect: picture.pixelAspect,
                rotation: rotation
            )
        }
    }

    private func finish() {
        guard isPlaying else { return }
        pause()
        ended = true
        if duration > 0 { position = duration }
        guard let id = currentID, let index = playlist.firstIndex(where: { $0.id == id }) else { return }
        let nextIndex = index + 1
        guard playlist.indices.contains(nextIndex) else { return }
        play(item: playlist[nextIndex].id, autoplay: true)
    }

    private func displayTime() -> Double {
        if !videoTail, hasAudio, let boundRing {
            return boundRing.mediaTime
        }
        return clock.mediaTime
    }

    private func gather(_ urls: [URL]) -> (media: [URL], subtitles: [URL]) {
        var media: [URL] = []
        var subtitles: [URL] = []
        func take(_ url: URL) {
            if SubtitleDocument.isSubtitleFile(url) {
                subtitles.append(url)
            } else {
                media.append(url)
            }
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let children = (try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                let files = children.filter { child in
                    var childIsDirectory: ObjCBool = false
                    FileManager.default.fileExists(atPath: child.path, isDirectory: &childIsDirectory)
                    if childIsDirectory.boolValue { return false }
                    if SubtitleDocument.isSubtitleFile(child) { return false }
                    return Self.mediaExtensions.contains(child.pathExtension.lowercased())
                }.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                media.append(contentsOf: files)
            } else {
                take(url)
            }
        }
        return (media, subtitles)
    }

    private func beginSubtitles(for url: URL, token: Int, extras: [URL]) {
        subtitleJob += 1
        let job = subtitleJob
        subtitleChoiceIsManual = false
        fileSubtitles = []
        embeddedSubtitles = []
        subtitleTracks = []
        activeSubtitleID = nil
        subtitleText = ""
        let stem = url.deletingPathExtension().lastPathComponent
        subtitleQueue.async { [weak self] in
            var tracks: [SubtitleTrack] = []
            var seen = Set<String>()
            let files = SubtitleDocument.sidecars(for: url) + extras
            for file in files {
                let key = file.standardizedFileURL.path
                if !seen.insert(key).inserted { continue }
                guard SubtitleDocument.isSubtitleFile(file) else { continue }
                if let track = try? SubtitleDocument.load(file, mediaStem: stem) {
                    tracks.append(track)
                }
            }
            DispatchQueue.main.async {
                guard let self, self.session == token, self.subtitleJob == job else { return }
                // Number labels once, when file cues and embedded cues are combined.
                self.fileSubtitles = tracks + self.fileSubtitles
                self.publishSubtitles()
            }
        }
    }

    private func addSubtitleFiles(_ urls: [URL]) {
        guard currentID != nil else {
            status = "Open a video before the subtitle file."
            return
        }
        let token = session
        let job = subtitleJob
        subtitleQueue.async { [weak self] in
            var added: [SubtitleTrack] = []
            for url in urls {
                if SubtitleDocument.isSubtitleFile(url), let track = try? SubtitleDocument.load(url) {
                    added.append(track)
                    continue
                }
                added.append(contentsOf: EmbeddedSubtitles.load(path: url.path))
            }
            DispatchQueue.main.async {
                guard let self, self.session == token, self.subtitleJob == job else { return }
                guard !added.isEmpty else {
                    self.status = "No subtitles in that file."
                    return
                }
                let chosen = added.last?.id
                self.fileSubtitles.append(contentsOf: added)
                self.status = ""
                self.publishSubtitles(prefer: chosen)
            }
        }
    }

    private func publishSubtitles(prefer id: UUID? = nil) {
        subtitleTracks = SubtitleDocument.disambiguate(fileSubtitles + embeddedSubtitles)
        if let id, subtitleTracks.contains(where: { $0.id == id }) {
            subtitleChoiceIsManual = true
            subtitlesEnabled = true
            activeSubtitleID = id
            updateSubtitle(at: isScrubbing ? position : displayTime())
            return
        }
        chooseSubtitle(keepCurrent: subtitleChoiceIsManual)
    }

    private func chooseSubtitle(keepCurrent: Bool) {
        if keepCurrent, subtitlesEnabled, let id = activeSubtitleID, subtitleTracks.contains(where: { $0.id == id }) {
            updateSubtitle(at: isScrubbing ? position : displayTime())
            return
        }
        guard subtitlesEnabled, let track = preferredTrack(in: subtitleTracks) else {
            if subtitleTracks.isEmpty {
                activeSubtitleID = nil
            }
            if !subtitlesEnabled || subtitleTracks.isEmpty {
                subtitleText = ""
            }
            return
        }
        activeSubtitleID = track.id
        updateSubtitle(at: isScrubbing ? position : displayTime())
    }

    private func preferredTrack(in tracks: [SubtitleTrack]) -> SubtitleTrack? {
        tracks.first(where: \.prefersEnglish) ?? tracks.first
    }

    private func updateSubtitle(at time: Double) {
        guard subtitlesEnabled, let id = activeSubtitleID, let track = subtitleTracks.first(where: { $0.id == id }) else {
            if !subtitleText.isEmpty { subtitleText = "" }
            return
        }
        let next = track.text(at: time)
        if next != subtitleText {
            subtitleText = next
        }
    }

    private func publishFileInfo() {
        guard let infoProbe, let infoURL else {
            fileInfo = nil
            return
        }
        let track = infoProbe.audioTracks.first { $0.streamIndex == activeAudioStream }
        fileInfo = FileInfo.make(url: infoURL, probe: infoProbe, track: track)
    }

    private func describe(_ probe: MediaProbe) -> String {
        var parts: [String] = []
        if probe.hasVideo {
            let codec = probe.videoCodec.isEmpty ? "Video" : probe.videoCodec.uppercased()
            var video = codec
            if probe.width > 0 && probe.height > 0 {
                video += "  \(probe.width)×\(probe.height)"
            }
            if probe.videoHardware {
                video += "  hardware"
            }
            parts.append(video)
        }
        if probe.hasAudio {
            let codec = probe.audioCodec.isEmpty ? "Audio" : probe.audioCodec.uppercased()
            let rate: String
            if probe.sampleRate > 0, probe.sampleRate % 1000 == 0 {
                rate = "\(probe.sampleRate / 1000) kHz"
            } else if probe.sampleRate > 0 {
                rate = "\(probe.sampleRate) Hz"
            } else {
                rate = ""
            }
            let channels: String
            switch probe.sourceChannels {
            case 1: channels = "mono"
            case 2: channels = "stereo"
            case let count where count > 2: channels = "\(count) ch"
            default: channels = ""
            }
            parts.append([codec, rate, channels].filter { !$0.isEmpty }.joined(separator: "  "))
        }
        return parts.joined(separator: "    ·    ")
    }

    private func normalizedRotation(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        let snapped = (value / 90).rounded() * 90
        if abs(snapped - value) < 5 { return snapped }
        return value
    }
}

private final class SecurityAccess {
    let url: URL
    let active: Bool
    init(_ url: URL) {
        self.url = url
        active = url.startAccessingSecurityScopedResource()
    }
    deinit {
        if active { url.stopAccessingSecurityScopedResource() }
    }
}

private final class URLBox {
    private let lock = NSLock()
    private var stored: [URL] = []
    func add(_ url: URL) {
        lock.lock()
        stored.append(url)
        lock.unlock()
    }
    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private struct DecodeBox {
    var frames: [Picture] = []
    var eof = false
    var seek: Double?
    var stop = false
    var playing = false
    var pending: OpenRequest?
    var token = 0
    var lastVideoPTS: Double?
    var lastVideoDuration = 0.04
    var presented = 0.0
    var audioStream: Int?
    /// More audio samples are still expected. A drained ring is not, by itself, the end of the track.
    var audioIncoming = true
}

private final class State {
    private let lock = NSLock()
    private var box = DecodeBox()

    func read<T>(_ body: (DecodeBox) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(box)
    }

    func mutate(_ body: (inout DecodeBox) -> Void) {
        lock.lock()
        body(&box)
        if let pending = box.pending {
            box.token = pending.token
        }
        lock.unlock()
    }

    func takePending() -> OpenRequest? {
        lock.lock()
        defer { lock.unlock() }
        let request = box.pending
        box.pending = nil
        if let request {
            box.token = request.token
        }
        return request
    }

    func takeSeek() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        let seek = box.seek
        box.seek = nil
        return seek
    }

    func takeAudioStream() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        let stream = box.audioStream
        box.audioStream = nil
        return stream
    }
}

enum PlaybackClock {
    /// True when the picture should follow the host clock.
    /// An empty audio buffer still belongs to the audio clock while more samples are coming.
    static func shouldFollowHost(hasAudio: Bool, audioIncoming: Bool, queuedFrames: Int) -> Bool {
        if !hasAudio { return true }
        if audioIncoming { return false }
        return queuedFrames == 0
    }

    /// The host clock gives the picture back once another track has samples waiting.
    static func shouldReturnToAudio(hasAudio: Bool, audioIncoming: Bool, queuedFrames: Int) -> Bool {
        hasAudio && audioIncoming && queuedFrames > 0
    }
}

enum DecodePace {
    /// How many pictures may sit in memory. A finished audio stream keeps a short queue.
    static func videoCap(expectingAudio: Bool, fps: Double) -> Int {
        if !expectingAudio { return 8 }
        let rate = fps > 1 ? fps : 24
        let frames = Int((rate * 1.5).rounded(.up))
        return min(96, max(12, frames))
    }

    static func shouldDecode(
        frameCount: Int,
        audioSeconds: Double,
        hasAudio: Bool,
        hasVideo: Bool,
        expectingAudio: Bool,
        playing: Bool,
        eof: Bool,
        primed: Bool,
        fps: Double
    ) -> Bool {
        if eof || (!playing && primed) { return false }
        let ceiling = videoCap(expectingAudio: expectingAudio, fps: fps)
        let audioFull = !hasAudio || !expectingAudio || audioSeconds >= 1
        if hasVideo && frameCount >= ceiling {
            return !audioFull
        }
        let videoSteady = !hasVideo || frameCount >= 4
        if videoSteady && audioFull { return false }
        return true
    }
}

enum PictureTiming {
    /// Index of the picture to show. Stamps may arrive out of presentation order.
    static func index(pts: [Double], at time: Double) -> Int? {
        guard !pts.isEmpty else { return nil }
        var best: Int?
        let due = time + 0.04
        for (offset, stamp) in pts.enumerated() where stamp <= due {
            if let current = best {
                if stamp >= pts[current] { best = offset }
            } else {
                best = offset
            }
        }
        if let best { return best }
        return pts.indices.min { pts[$0] < pts[$1] }
    }

    /// Indexes of pictures that are already behind the one on screen.
    static func obsolete(pts: [Double], presented: Double) -> [Int] {
        guard let shown = index(pts: pts, at: presented) else { return [] }
        let cutoff = pts[shown]
        return pts.indices.filter { pts[$0] + 0.0001 < cutoff }
    }
}

private final class DecodeThread: Thread {
    weak var owner: PlayerModel?
    private let stopped = DispatchSemaphore(value: 0)

    override func main() {
        owner?.decodeLoop()
        stopped.signal()
    }

    func join() {
        stopped.wait()
    }
}
