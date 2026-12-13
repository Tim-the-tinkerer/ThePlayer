import Foundation

enum AppInfo {
    static let name = "The Player"
    static let fallbackVersion = "1.0.11"
    static let fallbackBuild = "12"
    static let author = "Tim-the-tinkerer"
    static let github = "https://github.com/Tim-the-tinkerer"

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? fallbackVersion
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? fallbackBuild
    }
}
