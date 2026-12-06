import Foundation

/// Matches the official source's 24-hex-character voucher format. Recognition
/// does not establish whether a voucher exists, is enabled, or has been redeemed.
enum OfficialSourceCardCodeParser {
    enum Recognition: Equatable {
        case found(String)
        case notFound
        case multiple
    }

    static func recognize(_ text: String) -> Recognition {
        // A token inside a link or email address is not a voucher to paste.
        let links = try? NSRegularExpression(
            pattern: #"(?:[a-z][a-z0-9+.-]*://|www\.)[^\s]+|[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}"#,
            options: [.caseInsensitive]
        )
        let input = links?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
        ) ?? text
        let expression = try? NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9])(?:[A-Fa-f0-9]{4}[\s-]+){5}[A-Fa-f0-9]{4}(?![A-Za-z0-9])|(?<![A-Za-z0-9])[A-Fa-f0-9]{24}(?![A-Za-z0-9])"#
        )
        let matches = expression?.matches(in: input, range: NSRange(input.startIndex..., in: input)) ?? []
        let candidates = Set(matches.compactMap { match -> String? in
            guard let range = Range(match.range, in: input) else { return nil }
            let raw = input[range].filter { $0 != "-" && !$0.isWhitespace }.uppercased()
            guard raw.count == 24 else { return nil }
            return stride(from: 0, to: raw.count, by: 4).map { offset in
                let start = raw.index(raw.startIndex, offsetBy: offset)
                return String(raw[start..<raw.index(start, offsetBy: 4)])
            }.joined(separator: "-")
        })
        guard candidates.count <= 1 else { return .multiple }
        return candidates.first.map(Recognition.found) ?? .notFound
    }
}
