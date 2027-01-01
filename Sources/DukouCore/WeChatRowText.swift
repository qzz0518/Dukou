import Foundation

/// Whether two readings of a row can be of one message.
///
/// WeChat translates a chat as it is looked at, and a translation that
/// arrives is added to the message's own text: 「original」 becomes 「original
/// translation」, on a taller row. Seen on 4.2.2: a batch's first message was
/// clicked at 57 points and read back at 136. Compared letter for letter it
/// was another message, and the run ended with "could not be selected".
///
/// A grown text is weaker evidence than an equal one — 「ok」 also starts 「ok
/// then」 — so callers ask for more with it: a taller row, a neighbour that
/// has not changed, or the same place in the list.
public enum WeChatRowText {
    public enum Match: Sendable { case same, grown }

    /// `named`: `before` was read in multi-select, where the sender's name is
    /// in front of the text, and `now` was not. Where the name ends is not
    /// marked, so every space is tried.
    public static func compare(_ before: String, now: String, named: Bool = false) -> Match? {
        guard !before.isEmpty, !now.isEmpty else { return nil }
        if before == now || (named && before.hasSuffix(" " + now)) { return .same }
        if hasGrown(before[...], to: now[...]) { return .grown }
        guard named else { return nil }
        return before.indices.contains { before[$0] == " " && hasGrown(before[before.index(after: $0)...], to: now[...]) } ? .grown : nil
    }

    /// The other way round: read plain, then in multi-select with the sender's
    /// name in front and a translation added.
    public static func isTranslated(_ plain: String, selecting: String) -> Bool {
        hasGrown(plain[...], to: selecting[...]) ||
            selecting.indices.contains { selecting[$0] == " " && hasGrown(plain[...], to: selecting[selecting.index(after: $0)...]) }
    }

    /// Whether `now` is `before` with one piece put in, after a space, at the
    /// end of a line. Mostly the last line; but a reply has the message it
    /// quotes on a line of its own, and there the translation comes before it.
    private static func hasGrown(_ before: Substring, to now: Substring) -> Bool {
        guard !before.isEmpty, now.utf8.count > before.utf8.count + 1, now.first == before.first else { return false }
        return (before.indices.filter { before[$0].isNewline } + [before.endIndex]).contains { cut in
            cut > before.startIndex && now.hasPrefix(before[..<cut] + " ") && now.hasSuffix(before[cut...])
        }
    }
}
