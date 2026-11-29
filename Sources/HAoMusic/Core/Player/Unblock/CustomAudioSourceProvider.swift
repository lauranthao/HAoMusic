import Foundation

/// Unlocks a track through a user-imported LX Music custom source, when the
/// track cannot play on its own platform.
///
/// For each enabled script, in list order: the track's own platform first
/// (its song ID is known), then the searchable platforms, looking the song
/// up by name and artist. The LX quality token comes from the app's quality
/// setting (the provider protocol has no quality parameter); a stream below
/// the minimum bitrate or shorter than the track is a preview or placeholder
/// and does not count. Errors move on to the next script or platform — the
/// last error is thrown only if every attempt errored, so a clean miss
/// returns `nil` and the track stays unplayable — there is no built-in
/// source left to fall back on.
struct CustomAudioSourceProvider: AudioSourceProvider {
    var id: AudioSourceID { .custom }
    var displayName: String { AudioSourceID.custom.displayName }

    private static let probeTimeout: TimeInterval = 6

    /// The LX quality token for the app's quality setting. The
    /// setting lives on the main actor; the provider runs off it,
    /// so the read hops there (same as UnblockService's login check).
    private static func wantedToken() async -> String {
        let quality = await MainActor.run { SettingsManager.shared.audioQuality }
        switch quality {
        case .standard: return "128k"
        case .higher, .exhigh: return "320k"
        case .lossless: return "flac"
        case .hires: return "flac24bit"
        }
    }

    func resolve(track: Track) async throws -> ResolvedAudioSource? {
        try await resolve(track: track) { platform in
            try await Self.musicInfo(for: track, platform: platform)
        }
    }

    /// A cached match skips the search: the song ID is already known, so
    /// only that platform is tried.
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource? {
        switch match {
        case .netease(let id):
            return try await resolve(track: track) { platform in
                platform == "wy" ? ["songmid": String(id)] : nil
            }
        case .qq(let mid, let mediaMid):
            var info: [String: Any] = ["songmid": mid]
            if let mediaMid { info["media_mid"] = mediaMid }
            return try await resolve(track: track) { platform in
                platform == "tx" ? info : nil
            }
        case .kugou(let hash, let albumID):
            return try await resolve(track: track) { platform in
                platform == "kg" ? ["hash": hash, "album_id": albumID] : nil
            }
        default:
            return try await resolve(track: track)
        }
    }

    private func resolve(track: Track, musicInfo: (String) async throws -> [String: Any]?) async throws -> ResolvedAudioSource? {
        let store = await CustomSourceStore.shared
        var lastError: Error?
        for source in await store.enabledSources {
            let (runtime, capabilities): (LXScriptRuntime, LXScriptRuntime.Capabilities)
            do {
                (runtime, capabilities) = try await store.runtime(for: source.id)
            } catch {
                lastError = error
                continue
            }
            for platform in CustomSourceLogic.platforms(own: Self.ownPlatform(of: track), declared: capabilities) {
                do {
                    guard let info = try await musicInfo(platform) else { continue }
                    let token = CustomSourceLogic.token(wanted: await Self.wantedToken(), declared: capabilities[platform] ?? [])
                    let url = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                    guard let address = URL(string: url), ["http", "https"].contains(address.scheme?.lowercased() ?? "") else { continue }
                    try await Self.validate(address, track: track)
                    return ResolvedAudioSource(id: .custom, displayName: displayName, url: address)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                }
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    /// The track's own platform: QQ when it carries a QQ mid, KuGou when
    /// it carries a KuGou hash, otherwise NetEase.
    private static func ownPlatform(of track: Track) -> String? {
        if track.qqMid != nil { return "tx" }
        if track.kugouHash != nil { return "kg" }
        return "wy"
    }

    /// The song ID the script needs, or `nil` when the track cannot be
    /// found on that platform.
    private static func musicInfo(for track: Track, platform: String) async throws -> [String: Any]? {
        switch platform {
        case "wy":
            if track.id > 0 { return ["songmid": String(track.id)] }
            return try await searchNetEase(track)
        case "tx":
            if let mid = track.qqMid {
                var info: [String: Any] = ["songmid": mid]
                if let mediaMid = track.qqMediaMid { info["media_mid"] = mediaMid }
                return info
            }
            return try await searchQQ(track)
        case "kg":
            if let hash = track.kugouHash, !hash.isEmpty {
                return ["hash": hash, "album_id": track.kugouAlbumAudioId ?? ""]
            }
            guard let match = try await Self.searchKugouMatch(track: track) else { return nil }
            await UnblockMatchCache.shared.store(.kugou(hash: match.hash, albumID: match.albumID), for: .custom, trackID: track.id)
            return ["hash": match.hash, "album_id": match.albumID]
        default:
            return nil
        }
    }

    /// Searches Kugou for the track's hash/albumID, so a script that
    /// declares the `kg` platform can resolve it. Moved here from the
    /// deleted Kugou provider: only the search is needed — the
    /// script itself turns the match into a stream URL. Uses URLSession
    /// directly (this file already probes streams with it), so no
    /// separate HTTP client type is needed. Does not touch the match cache;
    /// the caller stores the match for `.custom`.
    private static func searchKugouMatch(track: Track) async throws -> (hash: String, albumID: String)? {
        let query = AudioSourceTrackMatcher.keyword(for: track)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        guard let searchURL = URL(string: "http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(query)&page=1&pagesize=10") else { return nil }
        let (data, response) = try await URLSession.shared.data(from: searchURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AudioSourceProviderError.invalidResponse
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = object["data"] as? [String: Any],
              let info = dataObject["info"] as? [[String: Any]]
        else { throw AudioSourceProviderError.invalidResponse }

        let matches = info.prefix(5).compactMap { item -> (hash: String, albumID: String)? in
            guard let hash = item["hash"] as? String,
                  let title = item["songname"] as? String,
                  let artist = item["singername"] as? String,
                  let duration = item["duration"] as? Int,
                  AudioSourceTrackMatcher.matches(
                    track: track,
                    title: title,
                    artist: artist,
                    durationMS: duration * 1_000
                  )
            else { return nil }
            let albumID = (item["album_id"] as? String) ?? String(item["album_id"] as? Int ?? 0)
            return (hash, albumID)
        }
        return matches.first
    }

    private static func searchNetEase(_ track: Track) async throws -> [String: Any]? {
        // 只查网易：分发的 search 在非网易下会返回别家结果，不能当网易 id 用。
        let results = try await MusicAPI.searchNetease(
            AudioSourceTrackMatcher.keyword(for: track), type: .songs, limit: 10, offset: 0)
        guard let found = results.songs?.first(where: {
            AudioSourceTrackMatcher.matches(track: track, title: $0.name,
                                            artist: $0.artists.map(\.name).joined(separator: "/"),
                                            durationMS: $0.durationMS)
        }) else { return nil }
        await UnblockMatchCache.shared.store(.netease(id: found.id), for: .custom, trackID: track.id)
        return ["songmid": String(found.id)]
    }

    private static func searchQQ(_ track: Track) async throws -> [String: Any]? {
        let found = try await QQMusicAPI.shared.searchSongs(keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10)
        guard let match = found.first(where: {
            guard let mid = $0.qqMid, !mid.isEmpty else { return false }
            return AudioSourceTrackMatcher.matches(track: track, title: $0.name, artist: $0.artists,
                                                   durationMS: Int($0.duration * 1000))
        }), let mid = match.qqMid, !mid.isEmpty else { return nil }
        await UnblockMatchCache.shared.store(.qq(mid: mid, mediaMid: match.qqMediaMid), for: .custom, trackID: track.id)
        var info: [String: Any] = ["songmid": mid]
        if let mediaMid = match.qqMediaMid { info["media_mid"] = mediaMid }
        return info
    }

    /// Range-probes the head of the stream. A URL that only answers as a
    /// playlist is a stream, not a full file, and never satisfies a download
    /// or a quality tier.
    private static func validate(_ url: URL, track: Track) async throws {
        var request = URLRequest(url: url, timeoutInterval: Self.probeTimeout)
        request.setValue("bytes=0-41", forHTTPHeaderField: "Range")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode),
              let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
              !contentType.contains("mpegurl"),
              let total = Self.contentLength(http), total >= track.fileSizeFloor,
              track.durationMS > 0,
              Double(total) * 8 / (Double(track.durationMS) / 1000) >= CustomSourceLogic.minimumBitrate
        else { throw AudioSourceProviderError.invalidResponse }
    }

    private static func contentLength(_ http: HTTPURLResponse) -> Int64? {
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) { return value }
        return http.expectedContentLength > 0 ? http.expectedContentLength : nil
    }
}

extension Track {
    /// The smallest file size that could still be the whole track at the
    /// minimum bitrate — anything smaller is a preview or a fragment.
    var fileSizeFloor: Int64 {
        Int64(Double(durationMS) / 1000 * CustomSourceLogic.minimumBitrate / 8)
    }
}
