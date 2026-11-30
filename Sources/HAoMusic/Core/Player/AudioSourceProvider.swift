import Foundation

enum AudioSourceID: String, CaseIterable, Hashable {
    /// User-imported LX Music scripts. The only source kind left: the app
    /// ships no built-in source, and a script is enabled by importing it,
    /// not by a toggle.
    case custom

    var displayName: String {
        switch self {
        case .custom: return String(localized: "自定义音源")
        }
    }
}

/// A search result a provider can turn into a stream URL without searching
/// again (UnblockMatchCache, 10-minute lifetime). A direct URL is
/// cached as-is; platform matches are re-resolved by the custom provider.
enum UnblockMatch: Hashable, Sendable {
    case kugou(hash: String, albumID: String)
    case qq(mid: String, mediaMid: String?)
    /// A NetEase song id found by searching — cached for the custom
    /// provider so a repeat tap skips the search.
    case netease(id: Int)
    case direct(url: URL)
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    let displayName: String
    let url: URL
    /// The tier the probe actually measured on the served stream (`nil`
    /// when the probe could not tell). The player uses this to mark a
    /// downgrade instead of the tier that was asked for.
    /// `var`, not `let`: a `let` with a default is not a memberwise-init
    /// parameter, and both call sites pass this in (primary #99).
    var servedQuality: AudioQuality? = nil
}

protocol AudioSourceProvider {
    var id: AudioSourceID { get }
    var displayName: String { get }

    func resolve(track: Track) async throws -> ResolvedAudioSource?

    /// Turns a cached match back into a stream URL without searching again.
    /// The default falls back to a full resolve; providers that support the
    /// match cache override this.
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource?
}

extension AudioSourceProvider {
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(track: track)
    }
}

enum AudioSourceProviderError: LocalizedError {
    case invalidResponse
    case invalidURL
    case missingBitrate
    case missingStreamURL

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid audio-source response"
        case .invalidURL: return "Invalid audio-source URL"
        case .missingBitrate: return "Audio-source response has no bitrate"
        case .missingStreamURL: return "Audio-source response has no stream URL"
        }
    }
}

enum AudioSourceTrackMatcher {
    static func keyword(for track: Track) -> String {
        "\(track.name) \(track.artists.first?.name ?? "")"
            .trimmingCharacters(in: .whitespaces)
    }

    static func matches(
        track: Track,
        title: String,
        artist: String,
        durationMS: Int
    ) -> Bool {
        guard track.durationMS > 0,
              durationMS > 0,
              abs(durationMS - track.durationMS) <= 5_000,
              normalized(title) == normalized(track.name),
              !hasVersionConflict(original: track.name, candidate: title)
        else { return false }

        let expectedArtist = normalized(track.artists.first?.name ?? "")
        guard !expectedArtist.isEmpty else { return false }
        return artistNames(in: artist).contains(expectedArtist)
    }

    private static let versionMarkers = [
        "live", "remix", "伴奏", "dj", "cover", "翻唱", "instrumental", "karaoke"
    ]

    private static func hasVersionConflict(original: String, candidate: String) -> Bool {
        let originalMarkers = Set(versionMarkers.filter { normalized(original).contains($0) })
        let candidateMarkers = Set(versionMarkers.filter { normalized(candidate).contains($0) })
        return originalMarkers != candidateMarkers
    }

    private static func artistNames(in value: String) -> [String] {
        value.split(whereSeparator: { "/&、,，;；".contains($0) })
            .map { normalized(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .unicodeScalars
            .filter(CharacterSet.alphanumerics.contains)
            .map { String($0) }
            .joined()
    }
}
