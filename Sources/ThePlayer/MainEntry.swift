import AppKit
import Foundation

enum Launch {
    static var urls: [URL] = []
}

@main
struct MainEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--self-test") {
            if let error = SelfTest.run() {
                fputs("SELF-TEST FAILED: \(error)\n", stderr)
                exit(1)
            }
            print("SELF-TEST OK")
            exit(0)
        }
        if args.contains("--version") {
            print("\(AppInfo.name) \(AppInfo.version) (\(AppInfo.build)) — \(AppInfo.github)")
            print("FFmpeg \(ffmpegVersion())")
            exit(0)
        }
        if args.contains("--help") || args.contains("-h") {
            print(help)
            exit(0)
        }
        if let path = value(after: "--probe", in: args) {
            exit(ProbeCommand.run(path: path))
        }
        if let path = value(after: "--decode", in: args) {
            let seconds = Double(value(after: "--seconds", in: args) ?? "") ?? 0
            exit(DecodeCommand.run(path: path, seconds: seconds))
        }
        if let path = value(after: "--cues", in: args) {
            exit(CueCommand.run(path: path))
        }

        Launch.urls = args.filter { !$0.hasPrefix("-") }.map { URL(fileURLWithPath: $0) }

        let app = NSApplication.shared
        app.appearance = NSAppearance(named: .darkAqua)
        let delegate = AppDelegate.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    private static func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    private static let help = """
    The Player \(AppInfo.fallbackVersion)
    \(AppInfo.author) — \(AppInfo.github)

    Plays audio and video by decoding it with FFmpeg.
    Pictures go to the window. Samples go to the speakers.
    Files are not re-encoded. VideoToolbox is used when the codec
    allows it, and the software decoder is used when it does not.
    Playback → Audio chooses another audio track.

    ThePlayer
    ThePlayer FILE [FILE...]
    ThePlayer --probe FILE
    ThePlayer --decode FILE [--seconds N]
    ThePlayer --cues FILE
    ThePlayer --self-test
    ThePlayer --version

    Space          play / pause
    Left / Right   seek 5 seconds (Shift for 30)
    Up / Down      volume
    M              mute
    S              show or hide subtitles
    F              full screen
    L              playlist
    Command-I      info for the current file
    EQ             ten-band equalizer, same presets as Sonora
    """
}
