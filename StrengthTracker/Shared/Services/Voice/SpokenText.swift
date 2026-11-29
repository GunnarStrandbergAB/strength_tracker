import Foundation

/// Turns an assistant reply into text a voice can read: Markdown and symbols would be
/// spelled out or skipped oddly.
public enum SpokenText {
    /// Longer than this is cut at a sentence end; the rest stays on the screen.
    public static let defaultLimit = 600

    public static func plain(_ markdown: String, language: VoiceLanguage = .english) -> String {
        var lines: [String] = []
        var insideCode = false
        for raw in markdown.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                insideCode.toggle()
                continue
            }
            if insideCode || line.isEmpty { continue }
            // A table's divider row carries no words.
            if line.hasPrefix("|"), line.allSatisfy({ "|-: ".contains($0) }) { continue }
            line = replacing(line, #"^#{1,6}\s+"#, with: "")
            line = replacing(line, #"^>\s?"#, with: "")
            line = replacing(line, #"^([-*+•]|\d+[.)])\s+"#, with: "")
            if line.hasPrefix("|") {
                line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }.joined(separator: ", ")
            }
            line = replacing(line, #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1")
            line = replacing(line, #"\*\(stopped\)\*"#, with: "")
            line = replacing(line, #"(\*\*|__|\*|`|~~)"#, with: "")
            let times = language == .swedish ? " gånger " : " times "
            line = replacing(line, #"\s*×\s*"#, with: times)
            line = replacing(line, #"(?<=\d)\s*x\s*(?=\d)"#, with: times)
            line = replacing(line, #"\s*(→|->|=>)\s*"#, with: language == .swedish ? " till " : " to ")
            line = String(String.UnicodeScalarView(line.unicodeScalars.filter { !isPictograph($0) }))
            line = replacing(line, #"\s{2,}"#, with: " ").trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // Each line becomes its own sentence, so a list is read with pauses.
            if let last = line.last, !".!?:;,".contains(last) { line += "." }
            lines.append(line)
        }
        return lines.joined(separator: " ")
    }

    /// The text up to the last sentence that fits; nil when nothing had to be cut.
    public static func clipped(_ text: String, limit: Int = defaultLimit) -> String? {
        guard text.count > limit else { return nil }
        let head = String(text.prefix(limit))
        if let end = head.lastIndex(where: { ".!?".contains($0) }), head.distance(from: head.startIndex, to: end) > limit / 3 {
            return String(head[...end])
        }
        return head.trimmingCharacters(in: .whitespaces) + "."
    }

    private static func replacing(_ text: String, _ pattern: String, with template: String) -> String {
        text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }

    /// Emoji and other pictures, which a voice would name one by one.
    private static func isPictograph(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x200D || scalar.value == 0xFE0F { return true }
        return scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && scalar.value > 0x238C)
    }
}
