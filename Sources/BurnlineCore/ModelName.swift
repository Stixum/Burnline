import Foundation

/// `claude-opus-5-6` as a person writes it: "Opus 5.6".
///
/// For display only. Prices match on the raw id, and the archive keeps it.
public enum ModelName {
    /// An id that is not in one of the two known shapes comes back unchanged:
    /// a raw id is ugly, and a wrong name is worse.
    public static func display(_ id: String) -> String {
        if let name = sameNameReleases[id] { return name }
        var parts = id.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts.removeFirst() == "claude" else { return id }
        // A release date at the end: claude-haiku-4-5-20251001.
        if let last = parts.last, last.count == 8, isNumber(last) { parts.removeLast() }

        let words = parts.filter { !isNumber($0) }
        let numbers = parts.filter(isNumber)
        // The family comes first (opus-5-6) or, in older ids, last (3-5-sonnet).
        guard words.count == 1, let family = words.first, family.allSatisfy(\.isLetter),
              (1...2).contains(numbers.count), numbers.allSatisfy({ $0.count <= 2 }),
              parts.first == family || parts.last == family
        else { return id }
        return "\(family.capitalized) \(numbers.joined(separator: "."))"
    }

    /// Two different models that share one name. Every other dated id is the
    /// same model as its undated one.
    private static let sameNameReleases = ["claude-3-5-sonnet-20240620": "Sonnet 3.5 (Jun)",
                                           "claude-3-5-sonnet-20241022": "Sonnet 3.5 (Oct)"]

    private static func isNumber(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }
}
