// Kuwo (酷我音乐) platform client — anonymous, no login.
//
// Reference behaviour: LX Music Mobile's kw SDK
// (lx-music-mobile-ref/src/utils/musicSdk/kw/: musicSearch, songList,
// leaderboard, lyric, pic) and the public kuwo endpoints it uses. The code
// here is written for HAo Music; it does not copy the reference.
// No third-party app is known to have done Kuwo login, so this platform
// has no login flow at all: no credentials, no keychain key, no session.
//
// Endpoints, verified by curl from this VM on 2026-11-29 (see report):
// - search.kuwo.cn/r.s ft=music / ft=playlist / ft=artist (full client
//   params; minimal params return single-quoted pseudo-JSON for playlists
//   and artists). ft=album returns TOTAL 0 even for an exact album name,
//   so album search is not implemented.
// - wapi.kuwo.cn/api/pc/classify/playlist/getRcmPlayList (recommended)
// - nplserver.kuwo.cn/pl.svc?op=getlistinfo (playlist detail)
// - kbangserver.kuwo.cn/ksong.s?type=bang (charts; the wbd signed
//   leaderboard route is not used — its signing key is not copied)
// - m.kuwo.cn/newh5/singles/songinfoandlrc (lyrics)
// - antiserver.kuwo.cn/anti.s?type=convert_url (playback, mp3 only:
//   format=flac is refused with "refuse request!"). A free song returns
//   its full audio (verified: 189 s); a paid song returns an ~11 s
//   preview with no marker, so playback cannot tell them apart.
// - www.kuwo.cn/api/v1/www/music/playUrl is attempted first when a
//   kw_token can be read from the homepage Set-Cookie header; this VM
//   never receives one (homepage sets only a statistics cookie), so the
//   www route is unverified here and the mobile route carries playback.
// - mobi.kuwo.cn/mobi.s?type=convert_url_with_sign is NOT used: it
//   returns the same canned 11 s clip for any rid or bitrate, i.e. the
//   wrong song. See the handoff report.
import Foundation

/// Points at one Kuwo song. `rid` is the numeric MUSICRID without the
/// `MUSIC_` prefix.
struct KuwoTrackReference: Codable, Hashable, Sendable {
    let rid: String
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

/// Points at one Kuwo playlist. Charts are static board ids served by
/// the kbangserver endpoint; anything else is a user playlist id.
struct KuwoPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    var isChart: Bool? = nil
}

enum KuwoError: LocalizedError {
    case business(Int)
    case invalidResponse
    case notPlayable

    var errorDescription: String? {
        switch self {
        case .business(let code):
            return "酷我音乐请求被拒绝（\(code)），请稍后重试"
        case .invalidResponse:
            return "酷我音乐返回了无法识别的数据，请稍后重试"
        case .notPlayable:
            return "酷我音乐暂无此歌曲的播放地址"
        }
    }
}

@MainActor
final class KuwoMusicAPI {
    static let shared = KuwoMusicAPI()

    private static let searchOrigin = "http://search.kuwo.cn"
    private static let recommendOrigin = "http://wapi.kuwo.cn"
    private static let playlistOrigin = "http://nplserver.kuwo.cn"
    private static let chartOrigin = "http://kbangserver.kuwo.cn"
    private static let lyricOrigin = "https://m.kuwo.cn"
    private static let webOrigin = "https://www.kuwo.cn"
    private static let antiOrigin = "http://antiserver.kuwo.cn"
    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
    private static let clientVersion = "kwplayer_ar_9.2.2.1"
    private static let clientUIDKey = "kuwo.clientUID"

    private let session: URLSession
    private let clientUID: String

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: Self.clientUIDKey), !saved.isEmpty {
            clientUID = saved
        } else {
            let generated = String(Int.random(in: 100_000_000...999_999_999))
            defaults.set(generated, forKey: Self.clientUIDKey)
            clientUID = generated
        }
    }

    // MARK: - Search

    /// Songs: `search.kuwo.cn/r.s?ft=music`, pn 0-based.
    func searchSongs(keyword: String, limit: Int, offset: Int) async throws -> (songs: [ProviderSong], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let size = min(max(limit, 1), 30)
        let page = offset / size
        let json = try await getJSON(url: searchURL(ft: "music", keyword: keyword, page: page, limit: size))
        let rows = json["abslist"] as? [[String: Any]] ?? []
        let skip = offset % size
        return (rows.dropFirst(skip).compactMap(Self.song(searchItem:)), Self.int(json["TOTAL"]))
    }

    /// Playlists: same endpoint with ft=playlist. The full client params
    /// matter here — with minimal params the server answers single-quoted
    /// pseudo-JSON that JSONSerialization cannot read.
    func searchPlaylists(keyword: String, limit: Int, offset: Int) async throws -> (playlists: [ProviderPlaylist], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let size = min(max(limit, 1), 30)
        let page = offset / size
        let json = try await getJSON(url: searchURL(ft: "playlist", keyword: keyword, page: page, limit: size))
        let rows = json["abslist"] as? [[String: Any]] ?? []
        let skip = offset % size
        return (rows.dropFirst(skip).compactMap(Self.playlist(searchItem:)), Self.int(json["TOTAL"]))
    }

    /// Artists: same endpoint with ft=artist. Album search is not offered:
    /// ft=album answers TOTAL 0 even for an exact album name.
    func searchArtists(keyword: String, limit: Int, offset: Int) async throws -> (artists: [ProviderArtist], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let size = min(max(limit, 1), 30)
        let page = offset / size
        let json = try await getJSON(url: searchURL(ft: "artist", keyword: keyword, page: page, limit: size))
        let rows = json["abslist"] as? [[String: Any]] ?? []
        let base = Self.string(json["BASEPICPATH"])
        let skip = offset % size
        return (rows.dropFirst(skip).compactMap { Self.artist(searchItem: $0, basePicturePath: base) }, Self.int(json["TOTAL"]))
    }

    private func searchURL(ft: String, keyword: String, page: Int, limit: Int) -> URL? {
        var components = URLComponents(string: Self.searchOrigin + "/r.s")
        components?.queryItems = [
            ("client", "kt"), ("all", keyword),
            ("pn", String(page)), ("rn", String(limit)),
            ("uid", clientUID), ("ver", Self.clientVersion),
            ("vipver", "1"), ("show_copyright_off", "1"), ("newver", "1"),
            ("ft", ft), ("cluster", "0"), ("strategy", "2012"),
            ("encoding", "utf8"), ("rformat", "json"), ("vermerge", "1"),
            ("mobi", "1"), ("issubtitle", "1"),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        return components?.url
    }

    // MARK: - Playlists and charts

    /// Recommended playlists: `wapi …/getRcmPlayList`, hottest first.
    func recommendedPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        let size = min(max(limit, 1), 50)
        guard let url = URL(string: Self.recommendOrigin +
            "/api/pc/classify/playlist/getRcmPlayList?loginUid=0&loginSid=0&appUid=76039576&pn=1&rn=\(size)&order=hot") else {
            throw KuwoError.invalidResponse
        }
        let json = try await getJSON(url: url)
        let rows = (json["data"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return rows.compactMap(Self.playlist(recommendedItem:))
            .filter { seen.insert($0.kuwo?.playlistID ?? "").inserted }
            .prefix(limit).map { $0 }
    }

    /// Charts are a fixed board list (same eleven boards LX lists for kw);
    /// there is no signed board-list endpoint that can be used without a
    /// signing key, so the list is static and the songs come from
    /// kbangserver per board.
    static let knownCharts: [(id: String, name: String)] = [
        ("93", "飙升榜"), ("16", "热歌榜"), ("145", "会员榜"), ("158", "抖音榜"),
        ("187", "趋势榜"), ("26", "怀旧榜"), ("104", "华语榜"), ("182", "粤语榜"),
        ("22", "欧美榜"), ("184", "韩语榜"), ("183", "日语榜"),
    ]

    func charts() -> [ProviderPlaylist] {
        Self.knownCharts.map { board in
            var playlist = ProviderPlaylist(id: Int(board.id) ?? 0, name: board.name,
                                            coverURL: nil, trackCount: 0, source: .kuwo)
            playlist.kuwo = KuwoPlaylistReference(playlistID: board.id, isChart: true)
            return playlist
        }
    }

    /// One board's songs: `kbangserver …/ksong.s?type=bang`.
    func chartSongs(_ bangID: String, limit: Int = 100, offset: Int = 0) async throws -> [ProviderSong] {
        let size = min(max(limit, 1), 100)
        let page = offset / size
        guard let url = URL(string: Self.chartOrigin +
            "/ksong.s?from=pc&fmt=json&pn=\(page)&rn=\(size)&type=bang&data=content&id=\(bangID)&show_copyright_off=0&pcmp4=1&isbang=1") else {
            throw KuwoError.invalidResponse
        }
        let json = try await getJSON(url: url)
        let rows = json["musiclist"] as? [[String: Any]] ?? []
        let skip = offset % size
        return rows.dropFirst(skip).compactMap(Self.song(chartItem:))
    }

    /// Playlist detail: `nplserver …/pl.svc?op=getlistinfo`, pn 0-based,
    /// walked until the server's total is reached.
    func playlistDetail(_ reference: KuwoPlaylistReference) async throws -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        var page = 0
        var songs: [ProviderSong] = []
        var seen = Set<String>()
        var playlist: ProviderPlaylist?
        var total: Int?
        repeat {
            guard let url = URL(string: Self.playlistOrigin +
                "/pl.svc?op=getlistinfo&pid=\(reference.playlistID)&pn=\(page)&rn=100&encode=utf8&keyset=pl2012&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1") else {
                throw KuwoError.invalidResponse
            }
            let json = try await getJSON(url: url)
            if playlist == nil { playlist = Self.playlist(detailTop: json, id: reference.playlistID) }
            if total == nil { total = Self.int(json["total"]) }
            let rows = json["musiclist"] as? [[String: Any]] ?? []
            for row in rows {
                guard let song = Self.song(detailItem: row),
                      let rid = song.kuwo?.rid, seen.insert(rid).inserted else { continue }
                songs.append(song)
            }
            guard !rows.isEmpty, total.map({ songs.count < $0 }) ?? (rows.count == 100) else { break }
            page += 1
            guard page < 20 else { break }
        } while true
        return (playlist, songs)
    }

    // MARK: - Playback

    struct PlaybackResource {
        let url: String
        let format: String
        let bitrate: Int
        let quality: AudioQuality
    }

    /// Anonymous playback. Tries the www playUrl first when a kw_token
    /// could be read from the homepage; the token is never issued to this
    /// VM, so in practice the mobile route below carries playback. The
    /// www route requests the asked tier (flac for lossless); the mobile
    /// route serves mp3 only — flac is refused — and always reports
    /// standard 128k. Nothing is ever labelled lossless when it is not.
    func playback(_ reference: KuwoTrackReference, quality: AudioQuality?) async throws -> PlaybackResource {
        if let token = await fetchWebToken() {
            do {
                return try await webPlayback(reference, quality: quality, token: token)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The www route is unverified here; fall through to mobile.
            }
        }
        return try await mobilePlayback(reference, quality: quality)
    }

    private func webPlayback(_ reference: KuwoTrackReference, quality: AudioQuality?, token: String) async throws -> PlaybackResource {
        let br: String
        let served: AudioQuality
        switch quality {
        case .standard?, .higher?: (br, served) = ("128k", .standard)
        case .exhigh?: (br, served) = ("320k", .exhigh)
        default: (br, served) = ("flac", .lossless)
        }
        var components = URLComponents(string: Self.webOrigin + "/api/v1/www/music/playUrl")
        components?.queryItems = [
            ("mid", reference.rid), ("type", "music"), ("httpsStatus", "1"), ("br", br),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components?.url else { throw KuwoError.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.webOrigin + "/", forHTTPHeaderField: "Referer")
        request.setValue(token, forHTTPHeaderField: "csrf")
        request.setValue("kw_token=\(token)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KuwoError.invalidResponse
        }
        if let code = Self.int(json["code"]), code != 200 { throw KuwoError.business(code) }
        if Self.bool(json["success"]) == false { throw KuwoError.invalidResponse }
        let address = Self.string((json["data"] as? [String: Any])?["url"])
        guard let addressURL = URL(string: address),
              ["http", "https"].contains(addressURL.scheme ?? ""), addressURL.user == nil else {
            throw KuwoError.invalidResponse
        }
        let bitrate = served == .lossless ? 2_000_000 : served == .exhigh ? 320_000 : 128_000
        return PlaybackResource(url: address, format: served == .lossless ? "flac" : "mp3",
                                bitrate: bitrate, quality: served)
    }

    /// `antiserver …/anti.s?type=convert_url` answers the mp3 URL as
    /// plain text. Verified: the file is always 128k mp3 (a free song's
    /// full audio measured 128052 bps; the `br` parameter is ignored),
    /// so the served quality is always standard — never 320k, never
    /// lossless. A paid song's URL is an ~11 s preview with no marker.
    private func mobilePlayback(_ reference: KuwoTrackReference, quality: AudioQuality?) async throws -> PlaybackResource {
        _ = quality
        guard let url = URL(string: Self.antiOrigin +
            "/anti.s?type=convert_url&format=mp3&rid=MUSIC_\(reference.rid)&response=url") else {
            throw KuwoError.invalidResponse
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw KuwoError.invalidResponse
        }
        let address = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let addressURL = URL(string: address),
              ["http", "https"].contains(addressURL.scheme ?? ""), addressURL.user == nil else {
            throw KuwoError.notPlayable
        }
        return PlaybackResource(url: address, format: "mp3",
                                bitrate: 128_000, quality: .standard)
    }

    /// Best-effort kw_token read: the homepage sets it as a cookie when
    /// the network lets it through. Returns nil when no such cookie is
    /// offered — playback then uses the mobile route.
    private func fetchWebToken() async -> String? {
        guard let url = URL(string: Self.webOrigin + "/") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        for (_, value) in http.allHeaderFields {
            guard let text = value as? String,
                  let range = text.range(of: "kw_token=") else { continue }
            let token = text[range.upperBound...].prefix(while: { $0 != ";" && $0 != "," })
                .trimmingCharacters(in: .whitespaces)
            if !token.isEmpty { return token }
        }
        return nil
    }

    // MARK: - Lyrics

    /// `m.kuwo.cn/newh5/singles/songinfoandlrc`: lrclist rows carry the
    /// time in seconds and the line text. A timestamp that repeats is the
    /// previous line's translation, the same rule Bodian's parser uses.
    func lyric(rid: String) async throws -> LyricResponse {
        guard !rid.isEmpty, rid.allSatisfy(\.isNumber) else { throw MusicProviderError.missingTrack }
        guard let url = URL(string: Self.lyricOrigin + "/newh5/singles/songinfoandlrc?musicId=\(rid)") else {
            throw KuwoError.invalidResponse
        }
        let json = try await getJSON(url: url)
        guard let rows = (json["data"] as? [String: Any])?["lrclist"] as? [[String: Any]] else {
            throw KuwoError.invalidResponse
        }
        var lines: [String] = []
        var translation: [String] = []
        var seenTimes = Set<String>()
        for row in rows {
            let text = Self.htmlUnescape(Self.string(row["lineLyric"])).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            let stamp = Self.stamp(seconds: Self.number(row["time"]))
            if !seenTimes.insert(stamp).inserted {
                translation.append(stamp + text)
            } else {
                lines.append(stamp + text)
            }
        }
        let lyric = lines.joined(separator: "\n")
        let empty = LyricsParser.parseLRC(lyric).allSatisfy { $0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        return LyricResponse(lrc: .init(lyric: lyric),
                             tlyric: translation.isEmpty ? nil : .init(lyric: translation.joined(separator: "\n")),
                             romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                             lyricUser: nil, transUser: nil, nolyric: empty, uncollected: nil)
    }

    private static func stamp(seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "[00:00.00]" }
        let minutes = Int(seconds / 60)
        let remainder = seconds - Double(minutes * 60)
        return String(format: "[%02d:%05.2f]", minutes, remainder)
    }

    // MARK: - Transport

    private func getJSON(url: URL?) async throws -> [String: Any] {
        guard let url else { throw KuwoError.invalidResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw KuwoError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderRequestError.httpStatus(http.statusCode, "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KuwoError.invalidResponse
        }
        return json
    }

    // MARK: - Field mapping

    nonisolated static func string(_ value: Any?) -> String {
        switch value {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    nonisolated static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    nonisolated static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? "") ?? 0
    }

    nonisolated static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let value as Bool: return value
        case let value as NSNumber: return value.boolValue
        case let value as String:
            switch value.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// Search payloads carry a few HTML entities (`&nbsp;` in playlist
    /// intros, `&amp;` in names). Only the five common ones are decoded;
    /// anything else is left as-is rather than guessed.
    nonisolated static func htmlUnescape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    /// Single-level `*.kuwo.cn` pictures go over HTTPS; nested CDN hosts
    /// are outside the certificate's coverage and stay as-is.
    nonisolated static func coverURL(_ value: Any?) -> URL? {
        var text = string(value)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("http://"), text.firstMatch(of: #/^http://[\w-]+\.kuwo\.cn//#) != nil {
            text = "https://" + text.dropFirst("http://".count)
        }
        return URL(string: text)
    }

    nonisolated static func artists(name: String, artistID: String) -> [ProviderArtist] {
        name.components(separatedBy: "&").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.enumerated().map { index, name in
                ProviderArtist(id: index == 0 ? artistID : "", name: name, coverURL: nil, source: .kuwo)
            }
    }

    private nonisolated static func song(rid: String, name: String, artists: String, artistID: String,
                             album: String, albumID: String, coverURL: URL?,
                             durationSeconds: Double, fee: Int) -> ProviderSong? {
        guard !rid.isEmpty, rid.allSatisfy(\.isNumber), !name.isEmpty else { return nil }
        let credits = Self.artists(name: artists, artistID: artistID)
        let reference = KuwoTrackReference(rid: rid,
                                           albumID: albumID.isEmpty ? nil : albumID,
                                           artists: credits.isEmpty ? nil : credits)
        return ProviderSong(id: Int(rid) ?? 0, name: htmlUnescape(name),
                            artists: credits.isEmpty ? htmlUnescape(artists) : credits.map(\.name).joined(separator: " / "),
                            album: htmlUnescape(album), coverURL: coverURL,
                            duration: max(0, durationSeconds), source: .kuwo,
                            kuwo: reference, fee: fee)
    }

    /// Search rows use UPPER_CASE keys and `MUSIC_<rid>` ids.
    nonisolated static func song(searchItem item: [String: Any]) -> ProviderSong? {
        let rid = string(item["MUSICRID"]).replacingOccurrences(of: "MUSIC_", with: "")
        return song(rid: rid, name: string(item["SONGNAME"]), artists: string(item["ARTIST"]),
                    artistID: string(item["ARTISTID"]), album: string(item["ALBUM"]),
                    albumID: string(item["ALBUMID"]), coverURL: nil,
                    durationSeconds: number(item["DURATION"]), fee: int(item["PAY"]) ?? 0)
    }

    /// Chart rows use lower-case keys and plain numeric ids.
    nonisolated static func song(chartItem item: [String: Any]) -> ProviderSong? {
        song(rid: string(item["id"]), name: string(item["name"]), artists: string(item["artist"]),
             artistID: string(item["artistid"]), album: string(item["album"]),
             albumID: string(item["albumid"]), coverURL: coverURL(item["pic"]),
             durationSeconds: number(item["duration"]), fee: int(item["pay"]) ?? 0)
    }

    /// Playlist-detail rows use lower-case keys; the cover is the album
    /// thumbnail.
    nonisolated static func song(detailItem item: [String: Any]) -> ProviderSong? {
        song(rid: string(item["id"]), name: string(item["name"]), artists: string(item["artist"]),
             artistID: string(item["artistid"]), album: string(item["album"]),
             albumID: string(item["albumid"]), coverURL: coverURL(item["albumpic"]),
             durationSeconds: number(item["duration"]), fee: int(item["pay"]) ?? 0)
    }

    nonisolated static func artist(searchItem item: [String: Any], basePicturePath: String) -> ProviderArtist? {
        let id = string(item["ARTISTID"])
        let name = htmlUnescape(string(item["ARTIST"]))
        guard !id.isEmpty, !name.isEmpty else { return nil }
        let path = string(item["hts_PICPATH"])
        let cover = coverURL(path.isEmpty ? nil : (basePicturePath + path))
        return ProviderArtist(id: id, name: name, coverURL: cover, source: .kuwo)
    }

    nonisolated static func playlist(searchItem item: [String: Any]) -> ProviderPlaylist? {
        let id = string(item["DC_TARGETID"])
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: htmlUnescape(string(item["name"])),
                                        coverURL: coverURL(string(item["hts_pic"]).isEmpty ? item["pic"] : item["hts_pic"]),
                                        trackCount: int(item["songnum"]) ?? 0, source: .kuwo)
        playlist.kuwo = KuwoPlaylistReference(playlistID: id)
        return playlist
    }

    nonisolated static func playlist(recommendedItem item: [String: Any]) -> ProviderPlaylist? {
        let id = string(item["id"])
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: htmlUnescape(string(item["name"])),
                                        coverURL: coverURL(item["img"]),
                                        trackCount: int(item["total"]) ?? 0, source: .kuwo)
        playlist.kuwo = KuwoPlaylistReference(playlistID: id)
        return playlist
    }

    nonisolated static func playlist(detailTop json: [String: Any], id: String) -> ProviderPlaylist? {
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: htmlUnescape(string(json["title"])),
                                        coverURL: coverURL(json["pic"]),
                                        trackCount: int(json["total"]) ?? 0, source: .kuwo)
        playlist.kuwo = KuwoPlaylistReference(playlistID: id)
        return playlist
    }
}
