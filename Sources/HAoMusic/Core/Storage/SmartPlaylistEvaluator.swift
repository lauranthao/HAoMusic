import Foundation

/// Pure smart-playlist matching (Phase 5, 0.2.0). No singletons, no I/O,
/// no dates taken from anywhere but the candidate — every function is a
/// pure function of its inputs, so the whole file is unit-testable
/// without audio, accounts or network.
enum SmartPlaylistEvaluator {
    /// One rule against one candidate. An invalid rule never matches
    /// (an empty text must not fall through to `contains("")`, which
    /// would match every song). A date rule on a candidate without that
    /// date never matches — "unknown" is not "recent".
    static func matches(_ candidate: SmartPlaylistCandidate, rule: SmartPlaylistRule) -> Bool {
        guard rule.isValid else { return false }
        let track = candidate.track
        switch rule.op {
        case .contains:
            guard let text = rule.text else { return false }
            let value: String
            switch rule.field {
            case .title: value = track.name
            case .artist: value = track.artistNames
            case .album: value = track.album.name
            case .duration, .addedDate, .lastPlayed: return false
            }
            return value.localizedCaseInsensitiveContains(text)
        case .equals:
            guard let text = rule.text else { return false }
            let value: String
            switch rule.field {
            case .title: value = track.name
            case .artist: value = track.artistNames
            case .album: value = track.album.name
            case .duration, .addedDate, .lastPlayed: return false
            }
            return value.localizedCaseInsensitiveCompare(text) == .orderedSame
        case .longerThan:
            guard let minutes = rule.number else { return false }
            return track.duration > TimeInterval(minutes * 60)
        case .shorterThan:
            guard let minutes = rule.number else { return false }
            return track.duration < TimeInterval(minutes * 60)
        case .withinLastDays:
            guard let days = rule.number else { return false }
            let date: Date?
            switch rule.field {
            case .addedDate: date = candidate.addedDate
            case .lastPlayed: date = candidate.lastPlayedAt
            case .title, .artist, .album, .duration: return false
            }
            guard let date else { return false }
            // Boundary is inclusive: played exactly N days ago counts.
            return date >= Date().addingTimeInterval(-TimeInterval(days * 86_400))
        }
    }

    /// All of a playlist's rules against one candidate.
    static func matches(_ candidate: SmartPlaylistCandidate, playlist: SmartPlaylist) -> Bool {
        let validRules = playlist.rules.filter(\.isValid)
        // An empty (or all-invalid) rule set matches nothing: a playlist
        // the user has not configured must not silently swallow the
        // whole library.
        guard !validRules.isEmpty else { return false }
        switch playlist.matchMode {
        case .all: return validRules.allSatisfy { matches(candidate, rule: $0) }
        case .any: return validRules.contains { matches(candidate, rule: $0) }
        }
    }

    /// The playlist's matching tracks, in candidate order. Deduplicated
    /// by track id (the store merges sources, but the evaluator does not
    /// trust that — a candidate list built anywhere must not double-list).
    static func evaluate(_ candidates: [SmartPlaylistCandidate], playlist: SmartPlaylist) -> [Track] {
        var seen: Set<Int> = []
        var result: [Track] = []
        for candidate in candidates where matches(candidate, playlist: playlist) {
            guard seen.insert(candidate.track.id).inserted else { continue }
            result.append(candidate.track)
        }
        return result
    }
}
