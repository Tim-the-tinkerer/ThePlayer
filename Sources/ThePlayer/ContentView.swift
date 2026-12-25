import AppKit
import SwiftUI

/// AppKit slider. A SwiftUI slider writes its value while the view appears,
/// and a saved volume of zero was replaced before the next launch could read it.
private struct VolumeSlider: NSViewRepresentable {
    @ObservedObject var model: PlayerModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(
            value: Double(model.isMuted ? 0 : model.volume),
            minValue: 0,
            maxValue: 1,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        slider.controlSize = .small
        slider.isContinuous = true
        if #available(macOS 14.0, *) {
            slider.trackFillColor = NSColor(srgbRed: 0.62, green: 0.60, blue: 0.55, alpha: 1)
        }
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        let shown = Double(model.isMuted ? 0 : model.volume)
        if abs(slider.doubleValue - shown) > 0.0008 {
            slider.doubleValue = shown
        }
    }

    final class Coordinator: NSObject {
        let model: PlayerModel
        init(model: PlayerModel) { self.model = model }

        @objc func changed(_ slider: NSSlider) {
            model.setVolume(Float(slider.doubleValue))
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: PlayerModel
    @StateObject private var chrome = FullScreenChrome()
    @State private var dropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            if model.showPlaylist {
                playlist
                    .frame(width: 240)
            }
            stage
        }
        .background(Theme.background)
        .background { PointerRelay(model: model, chrome: chrome) }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            model.takeDrop(providers)
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Theme.accent, lineWidth: 2)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.isFullScreen) { full in
            if full {
                chrome.enteredFullScreen()
            } else {
                chrome.leftFullScreen()
            }
        }
        .onChange(of: model.isScrubbing) { editing in
            chrome.setScrubbing(editing)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            chrome.menuBegan()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            chrome.menuEnded()
        }
    }

    private var stage: some View {
        VStack(spacing: 0) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.isFullScreen {
                controls
            }
        }
        .overlay(alignment: .bottom) {
            if model.isFullScreen && chrome.controlsVisible {
                controls
                    .fixedSize(horizontal: false, vertical: true)
                    .onHover { chrome.setOverControls($0) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.22), value: chrome.controlsVisible)
    }

    private var picture: some View {
        ZStack {
            VideoSurface(model: model)
            if !model.hasVideo {
                if let cover = model.cover {
                    Image(decorative: cover, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                    if !model.status.isEmpty {
                        Text(model.status)
                            .font(.callout)
                            .foregroundStyle(Theme.text)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.black.opacity(0.55), in: Capsule())
                            .frame(maxWidth: 420)
                            .allowsHitTesting(false)
                    }
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: model.currentID == nil ? "play.circle" : "waveform")
                            .font(.system(size: 64, weight: .light))
                            .foregroundStyle(Theme.accent)
                            .allowsHitTesting(false)
                        if model.currentID == nil {
                            Text("Drop audio or video")
                                .font(.title3)
                                .foregroundStyle(Theme.text)
                                .allowsHitTesting(false)
                            Button("Open…") { model.openPanel(directories: false) }
                                .buttonStyle(.borderedProminent)
                                .tint(Theme.accent)
                        } else if !model.status.isEmpty {
                            Text(model.status)
                                .font(.callout)
                                .foregroundStyle(Theme.dim)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(32)
                }
            } else if !model.status.isEmpty && model.position == 0 && !model.isPlaying {
                Text(model.status)
                    .font(.callout)
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            subtitleOverlay
        }
        .background(Color.black)
    }

    @ViewBuilder
    private var subtitleOverlay: some View {
        if !model.subtitleText.isEmpty {
            Text(model.subtitleText)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 36)
                .padding(.bottom, model.isFullScreen && chrome.controlsVisible ? 176 : 28)
                .frame(maxWidth: 920)
                .allowsHitTesting(false)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.headline)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                if !model.artist.isEmpty {
                    Text(model.artist)
                        .font(.subheadline)
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
                if !model.detail.isEmpty {
                    Text(model.detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.dim)
                        .lineLimit(1)
                }
            }

            Slider(
                value: Binding(
                    get: {
                        let upper = max(model.duration, 0.01)
                        return min(max(0, model.position), upper)
                    },
                    set: { model.position = $0 }
                ),
                in: 0...max(model.duration, 0.01),
                onEditingChanged: { model.setScrubbing($0) }
            )
            .disabled(model.duration <= 0)
            .tint(Theme.accent)

            HStack(spacing: 16) {
                Text(timeText(model.position))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.dim)
                    .frame(width: 64, alignment: .leading)

                transport

                Text(model.duration > 0 ? timeText(model.duration) : "—")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.dim)
                    .frame(width: 64, alignment: .trailing)

                Spacer(minLength: 12)
                volume
                EqualizerButton(model: model)
                if model.audioTracks.count > 1 {
                    audioMenu
                }
                subtitleMenu
                Button {
                    model.togglePlaylist()
                } label: {
                    Image(systemName: "list.bullet")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.showPlaylist ? Theme.accent : Theme.dim)
                .help("Playlist")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Theme.bar)
        .overlay(alignment: .top) {
            Theme.hairline.frame(height: 1)
        }
    }

    private var transport: some View {
        HStack(spacing: 8) {
            Button { model.previous() } label: {
                Image(systemName: "backward.end.fill")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.text)
            .help("Previous")

            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 22))
                    .frame(width: 40, height: 36)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            .help(model.isPlaying ? "Pause" : "Play")

            Button { model.next() } label: {
                Image(systemName: "forward.end.fill")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.text)
            .help("Next")
        }
    }

    private var volume: some View {
        HStack(spacing: 6) {
            Button { model.toggleMute() } label: {
                Image(systemName: volumeSymbol)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.dim)
            .help(model.isMuted ? "Unmute" : "Mute")

            VolumeSlider(model: model)
                .frame(width: 90, height: 18)
        }
    }

    private var audioMenu: some View {
        Menu {
            ForEach(model.audioTracks) { track in
                Button(track.streamIndex == model.activeAudioStream ? "✓  \(track.label)" : track.label) {
                    model.selectAudio(stream: track.streamIndex)
                }
            }
        } label: {
            Image(systemName: "waveform")
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(Theme.dim)
        .help("Audio track")
    }

    private var subtitleMenu: some View {
        Menu {
            Button("Off") { model.selectSubtitle(nil) }
            if !model.subtitleTracks.isEmpty {
                Divider()
            }
            ForEach(model.subtitleTracks) { track in
                Button(track.id == model.activeSubtitleID && model.subtitlesEnabled ? "✓  \(track.label)" : track.label) {
                    model.selectSubtitle(track.id)
                }
            }
            Divider()
            Button("Open Subtitle File…") { model.openSubtitlePanel() }
        } label: {
            Text("CC")
                .font(.caption.weight(.bold))
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(model.subtitlesEnabled && model.activeSubtitleID != nil ? Theme.accent : Theme.dim)
        .help("Subtitles")
    }

    private var volumeSymbol: String {
        if model.isMuted || model.volume <= 0.001 { return "speaker.slash.fill" }
        if model.volume < 0.4 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }

    private var playlist: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Playlist")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.dim)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.playlist) { item in
                        Button {
                            model.play(item: item.id, autoplay: true)
                        } label: {
                            Text(item.url.lastPathComponent)
                                .font(.callout)
                                .foregroundStyle(item.id == model.currentID ? Theme.accent : Theme.text)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(item.id == model.currentID ? Theme.accent.opacity(0.12) : Color.clear)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .background(Theme.sidebar)
        .overlay(alignment: .trailing) {
            Theme.hairline.frame(width: 1)
        }
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

private final class FullScreenChrome: ObservableObject {
    @Published var controlsVisible = true
    private var isFullScreen = false
    private var scrubbing = false
    private var overControls = false
    private var menuDepth = 0
    private var hideWork: DispatchWorkItem?

    func pointerMoved() {
        guard isFullScreen else { return }
        if !controlsVisible { controlsVisible = true }
        scheduleHide()
    }

    func enteredFullScreen() {
        isFullScreen = true
        overControls = false
        controlsVisible = true
        scheduleHide()
    }

    func leftFullScreen() {
        isFullScreen = false
        overControls = false
        cancelHide()
        controlsVisible = true
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func setScrubbing(_ editing: Bool) {
        scrubbing = editing
        guard isFullScreen else { return }
        if editing {
            cancelHide()
            controlsVisible = true
        } else {
            scheduleHide()
        }
    }

    func menuBegan() {
        menuDepth += 1
        guard isFullScreen else { return }
        cancelHide()
        controlsVisible = true
    }

    func menuEnded() {
        menuDepth = max(0, menuDepth - 1)
        guard isFullScreen, menuDepth == 0 else { return }
        scheduleHide()
    }

    func setOverControls(_ inside: Bool) {
        overControls = inside
        guard isFullScreen else { return }
        if inside {
            cancelHide()
            if !controlsVisible { controlsVisible = true }
        } else {
            scheduleHide()
        }
    }

    private func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isFullScreen else { return }
            if self.scrubbing || self.overControls || self.menuDepth > 0 { return }
            self.controlsVisible = false
            if NSApp.isActive {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func cancelHide() {
        hideWork?.cancel()
        hideWork = nil
    }
}

private struct PointerRelay: NSViewRepresentable {
    let model: PlayerModel
    let chrome: FullScreenChrome

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, chrome: chrome)
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.bind()
        let view = NSView(frame: .zero)
        view.isHidden = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.model = model
        context.coordinator.chrome = chrome
        context.coordinator.bind()
    }

    final class Coordinator {
        var model: PlayerModel
        var chrome: FullScreenChrome

        init(model: PlayerModel, chrome: FullScreenChrome) {
            self.model = model
            self.chrome = chrome
        }

        func bind() {
            let chrome = chrome
            model.onPointer = { [weak chrome] in
                chrome?.pointerMoved()
            }
        }
    }
}
