import Foundation

/// Unlocks a track through a user-imported LX Music custom source, when the
/// track cannot play on its own platform.
///
/// For each enabled script, in list order: the track's own platform first
/// (its song ID is known), then the searchable platforms, looking the song
/// up by name and artist. The LX quality token comes from the app's quality
/// setting (the provider protocol has no quality parameter); a stream the
/// probe cannot reach still plays — only a probe that succeeds and proves
/// a sub-96k bitrate is dropped (Coda's stream check). Errors move on to
/// the next script or platform — the last error is thrown only if every
/// attempt errored, so a clean miss returns `nil` and the track stays
/// unplayable — there is no built-in source left to fall back on.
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
    /// only that platform is tried. The cached ids are wrapped in the same
    /// full musicInfo Coda builds (name/singer/album/interval/source plus
    /// the platform id), so name-based scripts still see the track.
    func resolve(match: UnblockMatch, track: Track) async throws -> ResolvedAudioSource? {
        switch match {
        case .netease(let id):
            return try await resolve(track: track) { platform in
                guard platform == "wy" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                info["songmid"] = String(id)
                return info
            }
        case .qq(let mid, let mediaMid):
            return try await resolve(track: track) { platform in
                guard platform == "tx" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                info["songmid"] = mid
                info["strMediaMid"] = mediaMid ?? mid
                // The cached match does not carry the numeric QQ song id;
                // only a QQ track itself knows it (ProviderSong.id is the
                // QQ songid). Anything else reports 0, like Coda's `?? 0`.
                info["songId"] = track.qqMid == mid ? (track.platformSong?.id ?? 0) : 0
                if let mediaMid { info["media_mid"] = mediaMid }
                return info
            }
        case .kugou(let hash, let albumID):
            return try await resolve(track: track) { platform in
                guard platform == "kg" else { return nil }
                var info = Self.baseInfo(for: track, platform: platform)
                let upperHash = hash.uppercased()
                let audioID = albumID.isEmpty ? nil : albumID
                info["hash"] = upperHash
                info["songmid"] = audioID ?? upperHash
                info["albumAudioId"] = audioID ?? ""
                info["album_id"] = audioID ?? ""
                return info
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
    /// it carries a KuGou hash, NetEase when it is a NetEase track (a
    /// positive id). Qishui, Bodian and Migu tracks have no own platform —
    /// Coda's platforms(for:) returns nil for .qishui/.bodian — their id
    /// lives in another id space, so no platform gets the track id
    /// directly; every platform is searched by name instead.
    private static func ownPlatform(of track: Track) -> String? {
        if track.qqMid != nil { return "tx" }
        if track.kugouHash != nil { return "kg" }
        if track.qishuiTrackID != nil || track.bodianMusicID != nil { return nil }
        if track.platformSong?.source == .qishui || track.platformSong?.source == .bodian || track.platformSong?.source == .migu || track.platformSong?.source == .bilibili { return nil }
        if track.id > 0 { return "wy" }
        return nil
    }

    /// The fields every LX script gets, whatever the platform — Coda's
    /// `musicInfo` base. `img`/`albumId` stay empty like Coda's: the album
    /// id HAo carries belongs to the track's own platform, not the one
    /// being queried.
    private static func baseInfo(for track: Track, platform: String) -> [String: Any] {
        [
            "name": track.name,
            "singer": track.artists.map(\.name).joined(separator: "、"),
            "albumName": track.album.name,
            "interval": Self.interval(track.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
    }

    private static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    /// The LX `musicInfo` for one platform, or `nil` when HAo cannot find
    /// the song there. The full shape (base fields above plus the platform
    /// id) is what name-based scripts — parsers that search by title and
    /// artist — need; a bare song id alone left them with nothing to search.
    private static func musicInfo(for track: Track, platform: String) async throws -> [String: Any]? {
        var info = Self.baseInfo(for: track, platform: platform)
        switch platform {
        case "wy":
            let id: Int?
            if track.id > 0 {
                id = track.id
            } else {
                // Not a NetEase id (QQ/KuGou/Qishui/Bodian tracks carry a
                // stable negative id): search NetEase by name instead of
                // passing the foreign id as a songmid.
                id = try await Self.searchNetEaseID(track)
            }
            guard let id else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = track.qqMid
            var mediaMid = track.qqMediaMid
            var songID = track.platformSong?.id
            if mid == nil {
                guard let found = try await Self.searchQQMatch(track) else { return nil }
                mid = found.mid
                mediaMid = found.mediaMid
                songID = found.songID
            }
            guard let mid, !mid.isEmpty else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
            if let mediaMid { info["media_mid"] = mediaMid }
        case "kg":
            var hash = track.kugouHash
            var albumAudioID = track.kugouAlbumAudioId
            if hash == nil {
                guard let found = try await Self.searchKugouMatch(track: track) else { return nil }
                hash = found.hash
                albumAudioID = found.albumID
            }
            guard let hash, !hash.isEmpty else { return nil }
            let upperHash = hash.uppercased()
            let audioID = (albumAudioID?.isEmpty == false) ? albumAudioID : nil
            info["hash"] = upperHash
            info["songmid"] = audioID ?? upperHash
            info["albumAudioId"] = audioID ?? ""
            info["album_id"] = audioID ?? ""
        case "kw":
            // Deliberate departure from Coda (see CustomSourceLogic):
            // Coda lists `kw` but never queries it. HAo Music searches
            // Kuwo by name and hands the script the rid as songmid, the
            // shape LX's kw SDK expects.
            let rid: String?
            if let kuwo = track.platformSong?.kuwo {
                rid = kuwo.rid
            } else {
                guard let found = try await Self.searchKuwoMatch(track: track) else { return nil }
                rid = found
            }
            guard let rid, !rid.isEmpty else { return nil }
            info["songmid"] = rid
        default:
            return nil
        }
        return info
    }

    /// Searches Kugou for the track's hash/albumAudioID, so a script that
    /// declares the `kg` platform can resolve it. Uses the signed Kugou
    /// API client — the same route as the QQ search above — instead of
    /// the raw mobilecdn endpoint.
    private static func searchKugouMatch(track: Track) async throws -> (hash: String, albumID: String)? {
        let found = try await KugouMusicAPI.shared.searchSongs(
            keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10)
        guard let match = found.first(where: {
            guard let hash = $0.kugouHash, !hash.isEmpty else { return false }
            return AudioSourceTrackMatcher.matches(track: track, title: $0.name, artist: $0.artists,
                                                   durationMS: Int($0.duration * 1000))
        }), let hash = match.kugouHash, !hash.isEmpty else { return nil }
        let albumID = match.kugouAlbumAudioId ?? ""
        await UnblockMatchCache.shared.store(.kugou(hash: hash, albumID: albumID), for: .custom, trackID: track.id)
        return (hash, albumID)
    }

    /// Searches Kuwo for the track's rid, so a script that declares the
    /// `kw` platform can resolve it. The match is not cached: there is no
    /// Kuwo arm in UnblockMatch, and a name search is cheap enough to
    /// repeat (same shape as the QQ/KuGou searches above, minus the cache).
    private static func searchKuwoMatch(track: Track) async throws -> String? {
        let page = try await KuwoMusicAPI.shared.searchSongs(
            keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10, offset: 0)
        guard let match = page.songs.first(where: {
            guard let rid = $0.kuwo?.rid, !rid.isEmpty else { return false }
            return AudioSourceTrackMatcher.matches(track: track, title: $0.name, artist: $0.artists,
                                                   durationMS: Int($0.duration * 1000))
        }), let rid = match.kuwo?.rid, !rid.isEmpty else { return nil }
        return rid
    }

    private static func searchNetEaseID(_ track: Track) async throws -> Int? {
        // 只查网易：分发的 search 在非网易下会返回别家结果，不能当网易 id 用。
        let results = try await MusicAPI.searchNetease(
            AudioSourceTrackMatcher.keyword(for: track), type: .songs, limit: 10, offset: 0)
        guard let found = results.songs?.first(where: {
            AudioSourceTrackMatcher.matches(track: track, title: $0.name,
                                            artist: $0.artists.map(\.name).joined(separator: "/"),
                                            durationMS: $0.durationMS)
        }) else { return nil }
        await UnblockMatchCache.shared.store(.netease(id: found.id), for: .custom, trackID: track.id)
        return found.id
    }

    private static func searchQQMatch(_ track: Track) async throws -> (mid: String, mediaMid: String?, songID: Int)? {
        let found = try await QQMusicAPI.shared.searchSongs(keyword: AudioSourceTrackMatcher.keyword(for: track), limit: 10)
        guard let match = found.first(where: {
            guard let mid = $0.qqMid, !mid.isEmpty else { return false }
            return AudioSourceTrackMatcher.matches(track: track, title: $0.name, artist: $0.artists,
                                                   durationMS: Int($0.duration * 1000))
        }), let mid = match.qqMid, !mid.isEmpty else { return nil }
        await UnblockMatchCache.shared.store(.qq(mid: mid, mediaMid: match.qqMediaMid), for: .custom, trackID: track.id)
        return (mid, match.qqMediaMid, match.id)
    }

    /// Range-probes the head of the stream, Coda's way: a server that
    /// refuses the probe (no Range support, no length, any error) still
    /// gets to play — only a probe that succeeds and proves a sub-96k
    /// bitrate is dropped, and a playlist (mpegurl) never counts as a
    /// stream. With no usable duration there is no bitrate to judge by,
    /// so the stream plays.
    private static func validate(_ url: URL, track: Track) async throws {
        var request = URLRequest(url: url, timeoutInterval: Self.probeTimeout)
        request.setValue("bytes=0-41", forHTTPHeaderField: "Range")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode)
        else { return }
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("mpegurl") { throw AudioSourceProviderError.invalidResponse }
        // Drain the first 42 bytes like Coda's probe; a body that never
        // arrives is a failed probe, not a dead stream.
        do {
            var count = 0
            for try await _ in bytes {
                count += 1
                if count == 42 { break }
            }
        } catch { return }
        guard track.durationMS > 0, let total = Self.contentLength(http),
              total < track.fileSizeFloor
        else { return }
        throw AudioSourceProviderError.invalidResponse
    }

    private static func contentLength(_ http: HTTPURLResponse) -> Int64? {
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int64(total) { return value }
        if http.statusCode == 200 {
            return http.expectedContentLength > 0 ? http.expectedContentLength : nil
        }
        return nil
    }
}

extension Track {
    /// The smallest file size that could still be the whole track at the
    /// minimum bitrate — anything smaller is a preview or a fragment.
    var fileSizeFloor: Int64 {
        Int64(Double(durationMS) / 1000 * CustomSourceLogic.minimumBitrate / 8)
    }
}
