import Foundation

/// Pure logic for user-imported LX Music custom sources: header parsing,
/// quality-token selection and platform order. No UI, no JavaScriptCore,
/// no store — the Linux harness exercises exactly this file, so it must
/// stay Foundation-only and free of `AudioQuality` (callers pass the
/// wanted LX token as a plain string).
enum CustomSourceLogic {
    /// Platforms HAo Music can supply a song ID for, in fallback order
    /// after the track's own platform. Kuwo is included on purpose: Coda
    /// lists the `kw` name but never queries it, so a script that declares
    /// only `kw` finds nothing there; HAo Music has a real Kuwo client
    /// (KuwoMusicAPI.searchSongs), so `kw` is searched by name like the
    /// other platforms and a `kw` script can unlock songs from any
    /// platform. The mobile playback route behind it is 128k-only, so a
    /// script asking for higher tiers still gets the 128k stream.
    static let searchablePlatforms = ["wy", "tx", "kg", "kw"]

    /// LX quality tokens, lowest to highest.
    static let tokenOrder = ["128k", "320k", "flac", "flac24bit"]

    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = 96_000

    /// Reads `@name`, `@version` and similar tags from the leading comment
    /// block. Only the first occurrence of each key is kept; anything
    /// before the block that is not blank disqualifies the script.
    static func header(of script: String) -> [String: String] {
        guard let start = script.range(of: "/*"),
              let end = script.range(of: "*/", range: start.upperBound..<script.endIndex),
              script[script.startIndex..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [:] }
        var fields: [String: String] = [:]
        for line in script[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t!"))
            guard trimmed.hasPrefix("@") else { continue }
            let parts = trimmed.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first, fields[String(key)] == nil else { continue }
            fields[String(key)] = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        return fields
    }

    /// The highest declared token not above the wanted tier; the lowest
    /// when all are above it; the wanted token when the script lists none.
    static func token(wanted: String, declared: [String]) -> String {
        let known = tokenOrder.filter(declared.contains)
        guard !known.isEmpty, let limit = tokenOrder.firstIndex(of: wanted) else { return wanted }
        return known.last { tokenOrder.firstIndex(of: $0)! <= limit } ?? known[0]
    }

    /// Platforms to try for a track whose own platform is `own`
    /// (`"wy"` for a NetEase track, `"tx"` for a QQ track, nil when
    /// unknown): the own platform first, then the searchable ones,
    /// keeping only platforms the script declares.
    static func platforms(own: String?, declared: [String: [String]]) -> [String] {
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }
}
