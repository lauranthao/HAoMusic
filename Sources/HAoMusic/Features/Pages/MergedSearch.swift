import Foundation

/// Cross-platform merged song search (the 0.3.0 follow-up leg): one
/// query fans out to all five platforms, and the songs lane shows one
/// merged list instead of five separate ones.
///
/// Scope is deliberately songs-only. Artists / albums / playlists stay
/// per-current-platform: their detail pages are platform-scoped
/// (Destination.artist / .album / .playlist carries no provider), so
/// merging those lanes would navigate to the wrong platform's detail
/// page. Songs need no such navigation — a Track carries its own
/// platform handles (platformSong / qqMid / kugouHash /
/// qishuiTrackID / bodianMusicID) and the resolution chain plays it
/// through its own platform regardless of the current one.
///
/// Merge is display-layer only: no platform's data is ever relabelled
/// or mixed into another platform's track. Dedup is by normalized
/// title + artist names; the first occurrence in provider-priority
/// order wins (NetEase, QQ, Kugou, Qishui, Bodian).
enum MergedSearch {

    /// Provider priority for the merged list: NetEase and QQ first,
    /// then Kugou, then Qishui / Bodian. This is the 0.1.x order
    /// (NetEase + QQ first, deduped) extended to all five platforms.
    static let providerPriority: [MusicProvider] = [.netease, .qq, .kugou, .qishui, .bodian]

    /// Dedup key for one track: normalized title + normalized artist
    /// names. Normalization is trim + lowercase + collapse whitespace,
    /// so "周杰伦" and " 周杰伦 " are the same artist and "Hello" and
    /// "HELLO" are the same title. Version suffixes are NOT stripped:
    /// "晴天 (Live)" and "晴天" are different recordings and both stay.
    static func dedupKey(for track: Track) -> String {
        "\(normalize(track.name))|\(normalize(track.artistNames))"
    }

    static func normalize(_ value: String) -> String {
        value
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// Merge per-platform song batches into one list: providers in
    /// priority order, API order kept inside each provider, first
    /// occurrence of each dedup key wins. Batches arrive in any order
    /// (each platform publishes on arrival); the output order depends
    /// only on the batches' contents, never on arrival order.
    static func merge(_ batches: [MusicProvider: [Track]]) -> [Track] {
        var seen: Set<String> = []
        var merged: [Track] = []
        for provider in providerPriority {
            guard let songs = batches[provider] else { continue }
            for track in songs {
                let key = dedupKey(for: track)
                guard seen.insert(key).inserted else { continue }
                merged.append(track)
            }
        }
        return merged
    }
}
