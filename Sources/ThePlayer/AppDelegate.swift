import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let shared = AppDelegate()
    let model = PlayerModel()
    private var window: NSWindow?
    private var infoWindow: NSPanel?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        showWindow()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.model.handleKey(event) ? nil : event
        }
        if !Launch.urls.isEmpty {
            model.open(urls: Launch.urls)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        model.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidResignActive(_ notification: Notification) {
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        model.open(urls: urls)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    private func showWindow() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingView(rootView: ContentView(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = AppInfo.name
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0.05, green: 0.05, blue: 0.055, alpha: 1)
        window.contentView = host
        window.setFrameAutosaveName("ThePlayerMain")
        window.center()
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        self.window = window
        model.window = window
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fullScreenChanged(_:)),
            name: NSWindow.willEnterFullScreenNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fullScreenChanged(_:)),
            name: NSWindow.willExitFullScreenNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fullScreenChanged(_:)),
            name: NSWindow.didExitFullScreenNotification,
            object: window
        )
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.model.onPointer?()
            return event
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func fullScreenChanged(_ notification: Notification) {
        model.isFullScreen = notification.name == NSWindow.willEnterFullScreenNotification
    }

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About \(AppInfo.name)", action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(AppInfo.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "Open…", action: #selector(openFiles), keyEquivalent: "o")
        let folder = fileMenu.addItem(withTitle: "Open Folder…", action: #selector(openFolder), keyEquivalent: "o")
        folder.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        let info = fileMenu.addItem(withTitle: "Get Info", action: #selector(showInfo), keyEquivalent: "i")
        info.target = self
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let playbackItem = NSMenuItem()
        main.addItem(playbackItem)
        let playback = NSMenu(title: "Playback")
        playbackItem.submenu = playback
        playback.addItem(withTitle: "Play / Pause", action: #selector(togglePlay), keyEquivalent: "")
        playback.addItem(withTitle: "Next", action: #selector(nextItem), keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!))
            .keyEquivalentModifierMask = .command
        playback.addItem(withTitle: "Previous", action: #selector(previousItem), keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!))
            .keyEquivalentModifierMask = .command
        playback.addItem(.separator())
        let audio = NSMenuItem(title: "Audio", action: nil, keyEquivalent: "")
        audio.submenu = AudioMenu(model: model)
        playback.addItem(audio)
        let equalizer = NSMenuItem(title: "Equalizer", action: nil, keyEquivalent: "")
        equalizer.submenu = EqualizerMenu(model: model)
        playback.addItem(equalizer)
        let subtitles = NSMenuItem(title: "Subtitles", action: nil, keyEquivalent: "")
        subtitles.submenu = SubtitleMenu(model: model)
        playback.addItem(subtitles)

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let view = NSMenu(title: "View")
        viewItem.submenu = view
        view.addItem(withTitle: "Playlist", action: #selector(togglePlaylist), keyEquivalent: "l")
            .keyEquivalentModifierMask = .command
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        let helpItem = NSMenuItem()
        main.addItem(helpItem)
        let help = NSMenu(title: "Help")
        helpItem.submenu = help
        help.addItem(withTitle: "\(AppInfo.name) Help", action: #selector(showHelp), keyEquivalent: "?")

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(showInfo) {
            return model.fileInfo != nil
        }
        return true
    }

    @objc private func showInfo() {
        guard model.fileInfo != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let infoWindow {
            infoWindow.orderFront(nil)
            return
        }
        let host = NSHostingView(rootView: FileInfoView(model: model))
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 420),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Get Info"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)
        panel.minSize = NSSize(width: 320, height: 220)
        panel.contentView = host
        if !panel.setFrameUsingName("ThePlayerGetInfo"), let window {
            var frame = panel.frame
            frame.origin.x = window.frame.maxX + 12
            frame.origin.y = window.frame.maxY - frame.height
            panel.setFrame(frame, display: false)
        }
        panel.setFrameAutosaveName("ThePlayerGetInfo")
        panel.orderFront(nil)
        infoWindow = panel
    }

    @objc private func openFiles() { model.openPanel(directories: false) }
    @objc private func openFolder() { model.openPanel(directories: true) }
    @objc private func togglePlay() { model.togglePlay() }
    @objc private func nextItem() { model.next() }
    @objc private func previousItem() { model.previous() }
    @objc private func togglePlaylist() { model.togglePlaylist() }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let style = centered()
        let credits = NSMutableAttributedString(
            string: "Decodes audio and video with FFmpeg \(ffmpegVersion()).\nNothing is re-encoded.\nLicensed under the GNU GPL, version 3 or later.\n",
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: style,
            ]
        )
        if let page = URL(string: AppInfo.github) {
            credits.append(NSAttributedString(
                string: AppInfo.author,
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .link: page,
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .paragraphStyle: style,
                ]
            ))
        }
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: AppInfo.name,
            .applicationVersion: AppInfo.version,
            .version: AppInfo.build,
            .credits: credits,
        ])
    }

    @objc private func showHelp() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = AppInfo.name
        alert.informativeText = """
        Open a file, or drop one on the window. Folders become a playlist. A subtitle file beside the video, such as Name.en.vtt, is picked up on its own. Drop a subtitle file, or use Playback → Subtitles → Open Subtitle File…, to choose one.

        Space plays and pauses. Left and right seek five seconds, or thirty with Shift. Up and down change the volume. M mutes. S shows or hides subtitles. F fills the screen. Command-I shows the codec, file size, frame rate, and the other details of the current file. In full screen the controls hide after the pointer rests, and come back when the pointer moves or clicks. Click the picture to play or pause. Double-click it for full screen.

        Playback → Audio chooses another audio track when the file has more than one. Playback → Equalizer, and the EQ button, set ten bands from 32 Hz to 16 kHz. The presets are Flat, Bass Boost, Treble Boost, Vocal, Spoken Word, Rock, Pop, Jazz, Classical, Electronic, Acoustic, Hip-Hop, R&B, Loudness, and Custom. H.264, HEVC, and the other codecs VideoToolbox accepts are decoded there, and the software decoder is used when it does not.

        FFmpeg decodes the file. The picture is shown at its own size, and the samples are played at the file's sample rate. Subtitles are drawn on top. The Player does not write a new file.
        """
        alert.runModal()
    }

    private final class AudioMenu: NSMenu, NSMenuDelegate {
        private weak var model: PlayerModel?

        init(model: PlayerModel) {
            self.model = model
            super.init(title: "Audio")
            delegate = self
        }

        required init(coder: NSCoder) {
            fatalError()
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            removeAllItems()
            guard let model, !model.audioTracks.isEmpty else {
                let none = addItem(withTitle: "No audio", action: nil, keyEquivalent: "")
                none.isEnabled = false
                return
            }
            for track in model.audioTracks {
                let item = addItem(withTitle: track.label, action: #selector(AppDelegate.chooseAudio(_:)), keyEquivalent: "")
                item.target = AppDelegate.shared
                item.tag = track.streamIndex
                item.state = model.activeAudioStream == track.streamIndex ? .on : .off
            }
        }
    }

    @objc private func chooseAudio(_ sender: NSMenuItem) {
        model.selectAudio(stream: sender.tag)
    }

    private final class EqualizerMenu: NSMenu, NSMenuDelegate {
        private weak var model: PlayerModel?

        init(model: PlayerModel) {
            self.model = model
            super.init(title: "Equalizer")
            delegate = self
        }

        required init(coder: NSCoder) {
            fatalError()
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            removeAllItems()
            guard let model else { return }
            for preset in EqualizerPreset.builtIn {
                let item = addItem(withTitle: preset.name, action: #selector(AppDelegate.chooseEqualizer(_:)), keyEquivalent: "")
                item.target = AppDelegate.shared
                item.representedObject = preset.id
                item.state = model.equalizerPresetID == preset.id ? .on : .off
            }
            let custom = addItem(withTitle: "Custom", action: #selector(AppDelegate.chooseEqualizer(_:)), keyEquivalent: "")
            custom.target = AppDelegate.shared
            custom.representedObject = EqualizerPreset.customID
            custom.state = model.equalizerPresetID == EqualizerPreset.customID ? .on : .off
        }
    }

    @objc private func chooseEqualizer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        model.selectEqualizerPreset(id)
    }

    private final class SubtitleMenu: NSMenu, NSMenuDelegate {
        private weak var model: PlayerModel?

        init(model: PlayerModel) {
            self.model = model
            super.init(title: "Subtitles")
            delegate = self
        }

        required init(coder: NSCoder) {
            fatalError()
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            removeAllItems()
            guard let model else { return }
            let off = addItem(withTitle: "Off", action: #selector(AppDelegate.turnSubtitlesOff), keyEquivalent: "")
            off.target = AppDelegate.shared
            off.state = !model.subtitlesEnabled || model.activeSubtitleID == nil ? .on : .off
            if !model.subtitleTracks.isEmpty {
                addItem(.separator())
            }
            for (index, track) in model.subtitleTracks.enumerated() {
                let item = addItem(withTitle: track.label, action: #selector(AppDelegate.chooseSubtitle(_:)), keyEquivalent: "")
                item.target = AppDelegate.shared
                item.tag = index
                item.state = model.subtitlesEnabled && model.activeSubtitleID == track.id ? .on : .off
            }
            addItem(.separator())
            let open = addItem(withTitle: "Open Subtitle File…", action: #selector(AppDelegate.openSubtitleFile), keyEquivalent: "")
            open.target = AppDelegate.shared
        }
    }

    @objc private func turnSubtitlesOff() { model.selectSubtitle(nil) }

    @objc private func chooseSubtitle(_ sender: NSMenuItem) {
        guard model.subtitleTracks.indices.contains(sender.tag) else { return }
        model.selectSubtitle(model.subtitleTracks[sender.tag].id)
    }

    @objc private func openSubtitleFile() { model.openSubtitlePanel() }

    private func centered() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return style
    }
}
