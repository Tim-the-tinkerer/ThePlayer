import Foundation
import CPlayer

struct SubtitleCue {
    var start: Double
    var end: Double
    var text: String
}

struct SubtitleTrack: Identifiable {
    let id: UUID
    var label: String
    var language: String
    let cues: [SubtitleCue]
    let span: Double

    init(label: String, language: String, cues: [SubtitleCue], id: UUID = UUID()) {
        self.id = id
        self.label = label
        self.language = language.lowercased()
        let ordered = cues.sorted { lhs, rhs in
            if lhs.start == rhs.start { return lhs.end < rhs.end }
            return lhs.start < rhs.start
        }
        self.cues = ordered
        let longest = ordered.reduce(0.0) { max($0, $1.end - $1.start) }
        self.span = max(longest, 1)
    }

    var prefersEnglish: Bool {
        let code = language
        return code == "en" || code == "eng" || code.hasPrefix("en-")
    }

    func text(at time: Double) -> String {
        guard !cues.isEmpty else { return "" }
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else { return "" }
        let earliest = time - span - 0.05
        var index = low - 1
        var lines: [String] = []
        while index >= 0 && cues[index].start >= earliest {
            let cue = cues[index]
            if cue.start <= time && cue.end > time {
                lines.append(cue.text)
            }
            index -= 1
        }
        return lines.reversed().joined(separator: "\n")
    }
}

struct SubtitleError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

enum SubtitleDocument {
    static let extensions: Set<String> = ["vtt", "srt", "ass", "ssa"]

    static let languageNames: [String: String] = [
        "en": "English", "eng": "English",
        "es": "Spanish", "spa": "Spanish",
        "fr": "French", "fre": "French", "fra": "French",
        "de": "German", "ger": "German", "deu": "German",
        "it": "Italian", "ita": "Italian",
        "pt": "Portuguese", "por": "Portuguese",
        "ja": "Japanese", "jpn": "Japanese",
        "ko": "Korean", "kor": "Korean",
        "zh": "Chinese", "chi": "Chinese", "zho": "Chinese",
        "ru": "Russian", "rus": "Russian",
        "ar": "Arabic", "ara": "Arabic",
        "hi": "Hindi", "hin": "Hindi",
        "nl": "Dutch", "dut": "Dutch", "nld": "Dutch",
        "sv": "Swedish", "swe": "Swedish",
        "pl": "Polish", "pol": "Polish",
        "tr": "Turkish", "tur": "Turkish",
        "vi": "Vietnamese", "vie": "Vietnamese",
        "th": "Thai", "tha": "Thai",
        "id": "Indonesian", "ind": "Indonesian",
        "uk": "Ukrainian", "ukr": "Ukrainian",
        "el": "Greek", "ell": "Greek", "gre": "Greek",
        "he": "Hebrew", "heb": "Hebrew",
        "cs": "Czech", "ces": "Czech", "cze": "Czech",
        "da": "Danish", "dan": "Danish",
        "fi": "Finnish", "fin": "Finnish",
        "no": "Norwegian", "nor": "Norwegian",
        "hu": "Hungarian", "hun": "Hungarian",
        "ro": "Romanian", "ron": "Romanian", "rum": "Romanian",
    ]

    static func isSubtitleFile(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    static func sidecars(for media: URL) -> [URL] {
        let directory = media.deletingLastPathComponent()
        let stem = media.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return [] }
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return children.filter { url in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  isSubtitleFile(url) else { return false }
            let name = url.deletingPathExtension().lastPathComponent
            return name == stem || name.hasPrefix(stem + ".")
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    static func load(_ url: URL, mediaStem: String? = nil) throws -> SubtitleTrack {
        let data = try Data(contentsOf: url)
        guard let text = decodedText(data) else {
            throw SubtitleError(message: "Could not read \(url.lastPathComponent)")
        }
        let cues = cues(in: text, fileExtension: url.pathExtension)
        if cues.isEmpty {
            throw SubtitleError(message: "No cues in \(url.lastPathComponent)")
        }
        let named = label(for: url, mediaStem: mediaStem)
        return SubtitleTrack(label: named.label, language: named.language, cues: cues)
    }

    static func displayName(language: String, title: String, fallback: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty { return trimmedTitle }
        let code = language.lowercased()
        if let name = languageNames[code] { return name }
        if let base = code.split(separator: "-").first, let name = languageNames[String(base)] {
            return name
        }
        if !code.isEmpty { return code }
        return fallback
    }

    static func disambiguate(_ tracks: [SubtitleTrack]) -> [SubtitleTrack] {
        var seen: [String: Int] = [:]
        return tracks.map { track in
            var copy = track
            let count = seen[track.label, default: 0] + 1
            seen[track.label] = count
            if count > 1 {
                copy.label = "\(track.label) (\(count))"
            }
            return copy
        }
    }

    private static func label(for url: URL, mediaStem: String?) -> (label: String, language: String) {
        let stem = url.deletingPathExtension().lastPathComponent
        let language = languageCode(fileStem: stem)
        let matchesMedia = mediaStem.map { stem == $0 || stem.hasPrefix($0 + ".") } ?? false
        let fallback = matchesMedia ? "Subtitles" : stem
        return (displayName(language: language, title: "", fallback: fallback), language)
    }

    private static func languageCode(fileStem: String) -> String {
        guard let dot = fileStem.lastIndex(of: ".") else { return "" }
        let code = String(fileStem[fileStem.index(after: dot)...]).lowercased()
        if languageNames[code] != nil { return code }
        if (code.count == 2 || code.count == 3) && code.allSatisfy(\.isLetter) { return code }
        if let base = code.split(separator: "-").first, languageNames[String(base)] != nil { return code }
        return ""
    }

    private static func decodedText(_ data: Data) -> String? {
        if data.isEmpty { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .utf16) { return text }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func cues(in text: String, fileExtension: String) -> [SubtitleCue] {
        let cleaned = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        let kind = fileExtension.lowercased()
        // A caption can contain the word "dialogue:" without being an ASS script.
        // An .ass or .ssa file is still read as ASS even when it has no cues.
        if kind == "ass" || kind == "ssa" || looksLikeASS(cleaned) {
            let parsed = parseASS(cleaned)
            if !parsed.isEmpty || kind == "ass" || kind == "ssa" {
                return parsed
            }
        }
        return parseTimedText(cleaned)
    }

    private static func looksLikeASS(_ text: String) -> Bool {
        let head = text.prefix(4000).lowercased()
        return head.contains("[script info]") || head.contains("\ndialogue:") || head.hasPrefix("dialogue:")
    }

    private static func parseTimedText(_ text: String) -> [SubtitleCue] {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .init(charactersIn: "\r")) }
        var index = 0
        if lines.first?.hasPrefix("WEBVTT") == true {
            index = 1
            while index < lines.count && !lines[index].isEmpty && !lines[index].contains("-->") {
                index += 1
            }
        }
        var cues: [SubtitleCue] = []
        while index < lines.count {
            if lines[index].isEmpty {
                index += 1
                continue
            }
            let word = lines[index]
            if word == "NOTE" || word.hasPrefix("NOTE ") || word == "STYLE" || word.hasPrefix("STYLE ") || word == "REGION" || word.hasPrefix("REGION ") {
                index += 1
                while index < lines.count && !lines[index].isEmpty { index += 1 }
                continue
            }
            var timingIndex = index
            if timing(lines[index]) == nil, index + 1 < lines.count, timing(lines[index + 1]) != nil {
                timingIndex = index + 1
            }
            guard let times = timing(lines[timingIndex]) else {
                index += 1
                continue
            }
            index = timingIndex + 1
            var rows: [String] = []
            while index < lines.count && !lines[index].isEmpty {
                rows.append(plain(lines[index]))
                index += 1
            }
            let body = rows.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                cues.append(SubtitleCue(start: times.0, end: times.1, text: body))
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .init(charactersIn: "\r")) }
        var format = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        var inEvents = false
        var cues: [SubtitleCue] = []
        for line in lines {
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("format:") {
                format = line.dropFirst(7).split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }
                continue
            }
            guard lower.hasPrefix("dialogue:") else { continue }
            let payload = line.dropFirst("Dialogue:".count).trimmingCharacters(in: .whitespaces)
            let fields = splitFields(String(payload), count: format.count)
            guard let startField = format.firstIndex(of: "start"),
                  let endField = format.firstIndex(of: "end"),
                  let textField = format.firstIndex(of: "text"),
                  startField < fields.count, endField < fields.count, textField < fields.count,
                  let start = clock(fields[startField]),
                  let end = clock(fields[endField]),
                  end > start else { continue }
            let body = plain(fields[textField])
            if !body.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return cues
    }

    private static func splitFields(_ payload: String, count: Int) -> [String] {
        guard count > 1 else { return [payload] }
        var fields: [String] = []
        var current = ""
        for character in payload {
            if character == "," && fields.count < count - 1 {
                fields.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields
    }

    private static func timing(_ line: String) -> (Double, Double)? {
        let pieces = line.components(separatedBy: "-->")
        guard pieces.count >= 2 else { return nil }
        let startToken = pieces[0].trimmingCharacters(in: .whitespaces)
        let endToken = pieces[1]
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .first
            .map(String.init) ?? ""
        guard let start = clock(startToken), let end = clock(endToken), end > start else { return nil }
        return (start, end)
    }

    private static func clock(_ token: String) -> Double? {
        let normalized = token.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let bits = normalized.split(separator: ":").map(String.init)
        guard bits.count == 2 || bits.count == 3 else { return nil }
        if bits.count == 3 {
            guard let hours = Double(bits[0]), let minutes = Double(bits[1]), let seconds = Double(bits[2]) else { return nil }
            return hours * 3600 + minutes * 60 + seconds
        }
        guard let minutes = Double(bits[0]), let seconds = Double(bits[1]) else { return nil }
        return minutes * 60 + seconds
    }

    private static func plain(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "{" {
                if let end = text[index...].firstIndex(of: "}") {
                    index = text.index(after: end)
                    continue
                }
            }
            if character == "<" {
                if let end = text[index...].firstIndex(of: ">") {
                    index = text.index(after: end)
                    continue
                }
            }
            if character == "\\" {
                let next = text.index(after: index)
                if next < text.endIndex {
                    let mark = text[next]
                    if mark == "N" || mark == "n" {
                        result.append("\n")
                        index = text.index(after: next)
                        continue
                    }
                    if mark == "h" {
                        result.append(" ")
                        index = text.index(after: next)
                        continue
                    }
                }
            }
            if character != "\r" {
                result.append(character)
            }
            index = text.index(after: index)
        }
        return decodeEntities(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ text: String) -> String {
        var value = text.replacingOccurrences(of: "&amp;", with: "&")
        let named = ["&lt;": "<", "&gt;": ">", "&quot;": "\"", "&nbsp;": " ", "&apos;": "'", "&#39;": "'"]
        for (entity, replacement) in named {
            value = value.replacingOccurrences(of: entity, with: replacement)
        }
        return value
    }
}

enum EmbeddedSubtitles {
    static func load(path: String) -> [SubtitleTrack] {
        var tracks: UnsafeMutablePointer<PlayerCueTrack>?
        var count: Int32 = 0
        var err = [CChar](repeating: 0, count: 512)
        let result = path.withCString { pointer in
            err.withUnsafeMutableBufferPointer { buffer in
                player_load_subtitles(pointer, &tracks, &count, buffer.baseAddress, buffer.count)
            }
        }
        defer { player_free_subtitles(tracks, count) }
        guard result == 0, let tracks, count > 0 else { return [] }
        var loaded: [SubtitleTrack] = []
        for index in 0..<Int(count) {
            let raw = tracks[index]
            var cues: [SubtitleCue] = []
            if let pointer = raw.cues {
                for cueIndex in 0..<Int(raw.count) {
                    let cue = pointer[cueIndex]
                    guard let textPointer = cue.text else { continue }
                    let text = String(cString: textPointer).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && cue.end > cue.start {
                        cues.append(SubtitleCue(start: cue.start, end: cue.end, text: text))
                    }
                }
            }
            if cues.isEmpty { continue }
            let language = cField(raw.language)
            let title = cField(raw.title)
            let codec = cField(raw.codec)
            let fallback = codec.isEmpty ? "Embedded" : codec.uppercased()
            let label = SubtitleDocument.displayName(language: language, title: title, fallback: fallback)
            loaded.append(SubtitleTrack(label: label, language: language, cues: cues))
        }
        return loaded
    }
}

private func cField<T>(_ value: T) -> String {
    var copy = value
    return withUnsafePointer(to: &copy) {
        $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
            String(cString: $0)
        }
    }
}
