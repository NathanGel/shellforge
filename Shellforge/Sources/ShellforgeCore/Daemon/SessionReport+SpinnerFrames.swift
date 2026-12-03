import Foundation

/// An agent's title spinner turns several times a second, and each turn made the app send the whole
/// list to the helper, which ran a tick for it. The helper reads only whether a title spins (Codex's
/// Braille spinner, `status._has_spinner`), never which frame shows: two lists that differ only in
/// the frame are the same to it, and the second is not sent.
extension SessionReport {
    /// Whether the helper would read `a` and `b` alike: equal but for the spinner frame at the head
    /// of a title. A spinner that starts or stops is a change; only its turning is not.
    public static func sameForHelper(_ a: [SessionReport]?, _ b: [SessionReport]) -> Bool {
        guard let a else { return false }
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { $0 == $1 || $0.withSteadySpinner == $1.withSteadySpinner }
    }

    /// The report with its title's spinner frame, if any, put to one fixed frame of the same kind.
    var withSteadySpinner: SessionReport {
        var copy = self
        copy.title = Self.steadySpinner(title)
        return copy
    }

    /// Claude Code's title frames: its star glyphs, and the dot between them.
    static let claudeFrames: Set<Character> = ["·", "✢", "✳", "✶", "✻", "✽"]

    /// A Braille frame (U+2800 to U+28FF) becomes `⠿`, still Braille, so the helper still reads a
    /// spinner; a Claude frame becomes `✳`. Any other title is as it was.
    static func steadySpinner(_ title: String) -> String {
        guard let first = title.unicodeScalars.first else { return title }
        let rest = String(title.unicodeScalars.dropFirst())
        if (0x2800...0x28FF).contains(first.value) { return "⠿" + rest }
        if claudeFrames.contains(Character(first)) { return "✳" + rest }
        return title
    }
}
