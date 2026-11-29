// Migu (咪咕音乐) platform client — HAo Music implementation.
//
// Endpoints verified by curl from this VM on 2026-11-29 (see the build-5
// handover report for the raw samples):
//   - search  GET app.u.nf.migu.cn/pc/resource/song/item/search/v1.0
//     → HTTP 200, top-level JSON array of songs (20 rows for 周杰伦).
//   - charts  GET app.c.nf.migu.cn/pc/bmw/rank/rank-index/v1.0
//     → HTTP 200, code 000000, 咪咕特色榜 (5) + 咪咕尖叫榜 (4).
//   - chart   GET app.c.nf.migu.cn/pc/bmw/rank/rank-info/v1.0
//     → HTTP 200, songs embedded as a `songData` JSON string per row.
//   - lyric   search `ext.lrcUrl` → HTTP 200, plain LRC text.
//   - listen  GET app.c.nf.migu.cn/MIGUM3.0/strategy/pc/listen/v1.0
//     → HTTP 200 but `cannotCode: 440001` ("该内容暂无法在当前地区提供
//     服务") for every tone (PQ/HQ/SQ/ZQ) and every song tried: this VM's
//     egress IP is outside mainland China, so no successful listen payload
//     was ever observed here. The URL is therefore read from several
//     candidate keys (`playUrl`/`url`/`listenUrl`/`audioUrl`/`songUrl`,
//     plus one nested level) and the MIGUM2.0 `listen-url` endpoint
//     (mxget: `data.url`) is kept as a fallback. The served toneFlag is
//     reported as the quality actually requested/served by the ladder;
//     nothing is ever reported a tier above the tone that returned a URL.
//   - tone mapping follows LX Music's mg SDK (musicInfo.js /
//     musicSearch.js): PQ = 128k, HQ = 320k, SQ = FLAC, ZQ = FLAC 24-bit.
//     The search payload also lists `ZQ24`; the listen endpoint is only
//     ever asked for `ZQ` (LX's listen tone), never `ZQ24`.
//   - album/artist detail is NOT ported: anonymous calls return 299997
//     ("请求不支持") per the task brief, so those paths throw
//     `.unsupportedDetail` instead of faking data. Playlists need a login
//     session and their endpoint was not verified, so `userPlaylists` is
//     not implemented either.
//
// Login follows the Qishui pattern (isolated, non-persistent WKWebView
// holding the official login page; nothing is shared with the app's
// cookie jar). MiguWave (horizon0514/MiguWave) logs in against the
// official web login and keeps the `pacmtoken` cookie; HAo does the same:
// the web view loads https://music.migu.cn/, the user signs in with a
// phone number (SMS / password / SIM, whatever the official page offers),
// and the `pacmtoken` cookie is read out of the isolated jar and stored
// in the keychain under `beans.migu.auth.v1`. QR login is only wired if
// the official page offers it — it is not faked here. Token import
// (paste a `pacmtoken`) is the fallback; it is never verified against a
// profile endpoint because no Migu profile endpoint was verified, so the
// account is keyed by the placeholder id `migu-user` until one is.
//
// No private keys or signing salts are used or copied anywhere in this
// file. The code below is written for HAo Music, not copied from any
// reference implementation.
import Foundation
import SwiftUI
import WebKit

/// Points at one Migu song: the two ids the listen endpoint needs, plus
/// the lyric URLs the search payload already carries.
struct MiguTrackReference: Codable, Hashable, Sendable {
    let contentId: String
    let copyrightId: String
    var songId: String? = nil
    var albumId: String? = nil
    var artists: [ProviderArtist]? = nil
    var lrcUrl: String? = nil
    var mrcUrl: String? = nil
    var trcUrl: String? = nil
}

/// Points at one Migu chart. Charts are the only playlist-like objects
/// HAo reads for Migu; personal playlists need a login session.
struct MiguPlaylistReference: Codable, Hashable, Sendable {
    let rankID: String
    var isChart: Bool? = nil
}

enum MiguError: LocalizedError, Equatable {
    case business(String)
    case regionRestricted(String)
    case notPlayable
    case invalidResponse
    case authRequired
    case noLyric
    case unsupportedDetail

    var errorDescription: String? {
        switch self {
        case .business(let code):
            return "咪咕音乐请求被拒绝（\(code)），请稍后重试"
        case .regionRestricted(let message):
            return message.isEmpty ? "咪咕音乐提示该内容暂无法在当前地区提供服务，请检查网络环境" : message
        case .notPlayable:
            return "咪咕音乐暂无此歌曲的播放权限"
        case .invalidResponse:
            return "咪咕音乐返回了无法识别的数据，请稍后重试"
        case .authRequired:
            return "咪咕音乐登录已失效，请重新登录"
        case .noLyric:
            return "咪咕音乐没有这首歌的歌词"
        case .unsupportedDetail:
            return "咪咕音乐暂不支持查看该详情"
        }
    }
}

@MainActor
final class MiguMusicAPI: ObservableObject {
    static let shared = MiguMusicAPI(persistsSession: true)

    private static let credentialKey = "beans.migu.auth.v1"
    private static let searchHost = "https://app.u.nf.migu.cn"
    private static let contentHost = "https://app.c.nf.migu.cn"
    static let loginURL = URL(string: "https://music.migu.cn/")!

    private let session: URLSession
    private let persistsSession: Bool
    private(set) var credentials: [String: String] = [:]
    /// The isolated login web view; nil outside a login flow. Its cookie
    /// jar is non-persistent and is never shared with the app.
    private(set) var loginWebView: WKWebView?

    /// Until a Migu profile endpoint is verified, the account has no known
    /// user id; the saved account is keyed by this placeholder.
    var userID: String {
        let id = credentials["userid"] ?? ""
        return id.isEmpty ? "migu-user" : id
    }
    var nickname: String { credentials["nickname"] ?? "" }
    var isLoggedIn: Bool { Self.validToken(credentials["pacmtoken"] ?? "") }

    init(configuration: URLSessionConfiguration = .ephemeral, persistsSession: Bool = false) {
        self.persistsSession = persistsSession
        configuration.timeoutIntervalForRequest = 20
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
        if persistsSession,
           let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String] {
            credentials = saved
        }
    }

    nonisolated static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096
            && !value.contains { $0.isWhitespace || $0 == ";" || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validToken(value["pacmtoken"] ?? "") else { throw MiguError.authRequired }
        if persistsSession, !ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        credentials = value
    }

    /// Token import fallback: paste a `pacmtoken` from a logged-in Migu
    /// web session. The token is stored, never verified against a profile
    /// endpoint (none was verified); playback will prove or disprove it.
    func importToken(_ token: String) throws -> [String: String] {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentials = ["pacmtoken": value, "userid": "migu-user", "nickname": "咪咕音乐用户"]
        try restore(credentials)
        return credentials
    }

    func logout() throws {
        if persistsSession {
            ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
            if let error = ProviderCredentialDefaults.shared.lastError {
                throw MusicProviderError.storage(error)
            }
        }
        credentials = [:]
        cancelLogin()
    }

    // MARK: - Login (isolated WKWebView, Qishui pattern)

    /// Creates a fresh isolated web view on the official login page. Each
    /// call discards the previous jar, so one login can never leak cookies
    /// into another account's session.
    func beginLogin() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.processPool = WKProcessPool()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        loginWebView = webView
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    func cancelLogin() {
        loginWebView?.stopLoading()
        loginWebView = nil
    }

    /// Reads the isolated jar for `pacmtoken`. Returns the credentials once
    /// the user has signed in on the official page, nil while still waiting.
    func pollLoginCookies() async throws -> [String: String]? {
        guard let webView = loginWebView else { return nil }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        guard let token = cookies.first(where: { $0.name == "pacmtoken" })?.value,
              Self.validToken(token) else { return nil }
        let credentials = ["pacmtoken": token, "userid": "migu-user", "nickname": "咪咕音乐用户"]
        try restore(credentials)
        return credentials
    }
}

extension MiguMusicAPI {
    // MARK: - Transport

    /// The fixed H5 headers the task brief pins down. No signing, no keys.
    nonisolated static func headers() -> [String: String] {
        [
            "appid": "h5",
            "channel": "014X031",
            "subchannel": "014X031",
            "platform": "H5",
            "ua": "Android_migu",
            "version": "6.8.8",
            "referer": "https://music.migu.cn/",
        ]
    }

    private func request(host: String, path: String, query: [(String, String)]) throws -> URLRequest {
        var components = URLComponents(string: host + path)
        components?.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components?.url else { throw MiguError.invalidResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in Self.headers() { request.setValue(value, forHTTPHeaderField: key) }
        if isLoggedIn {
            request.setValue("pacmtoken=\(credentials["pacmtoken"] ?? "")", forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private func call(host: String, path: String, query: [(String, String)] = []) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: try request(host: host, path: path, query: query))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderRequestError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MiguError.invalidResponse
        }
        let code = Self.string(json["code"])
        guard code.isEmpty || code == "000000" else { throw MiguError.business(code) }
        return json
    }

    private func fetchText(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString), ["http", "https"].contains(url.scheme ?? "") else {
            throw MiguError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MiguError.invalidResponse
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Search

    /// Anonymous song search. The endpoint returns a bare JSON array (no
    /// `code`, no total), so `total` is always nil and paging is by pageNo.
    func searchSongs(keyword: String, limit: Int, offset: Int) async throws -> (songs: [ProviderSong], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let pageSize = min(max(limit, 1), 20)
        let pageNo = offset / pageSize + 1
        var components = URLComponents(string: Self.searchHost + "/pc/resource/song/item/search/v1.0")
        components?.queryItems = [
            URLQueryItem(name: "text", value: keyword),
            URLQueryItem(name: "pageNo", value: String(pageNo)),
            URLQueryItem(name: "pageSize", value: String(pageSize)),
        ]
        guard let url = components?.url else { throw MiguError.invalidResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        for (key, value) in Self.headers() { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MiguError.invalidResponse
        }
        let skip = offset % pageSize
        // The server ignores small pageSize values (pageSize=5 still
        // returned 20 rows in the 2026-11-29 probe), so truncate locally.
        return (Array(rows.dropFirst(skip).prefix(limit).compactMap(Self.song)), nil)
    }

    // MARK: - Charts (anonymous)

    /// Rank directory: 咪咕特色榜 + 咪咕尖叫榜. Groups nest one level deep
    /// (`ZJ-RANK-NORMAL` rows carry their own `contents`), so both levels
    /// are walked.
    func charts() async throws -> [ProviderPlaylist] {
        let json = try await call(host: Self.contentHost, path: "/pc/bmw/rank/rank-index/v1.0")
        guard let data = json["data"] as? [String: Any],
              let groups = data["contents"] as? [[String: Any]] else { throw MiguError.invalidResponse }
        var seen = Set<String>()
        var charts: [ProviderPlaylist] = []
        func collect(_ rows: [[String: Any]]) {
            for row in rows {
                if let nested = row["contents"] as? [[String: Any]] { collect(nested) }
                guard let rankID = Self.string(row["rankId"]).nilIfEmpty,
                      seen.insert(rankID).inserted,
                      let name = Self.string(row["rankName"]).nilIfEmpty else { continue }
                var playlist = ProviderPlaylist(id: Int(rankID) ?? 0, name: name,
                                                coverURL: Self.coverURL(row["imageUrl"]),
                                                source: .migu)
                playlist.migu = MiguPlaylistReference(rankID: rankID, isChart: true)
                charts.append(playlist)
            }
        }
        collect(groups)
        return charts
    }

    /// One chart's songs. Each row embeds the song as a `songData` JSON
    /// string; rows without one fall back to the flat `txt`/`txt2` fields.
    func chartSongs(rankID: String, limit: Int = 100, offset: Int = 0) async throws -> [ProviderSong] {
        let pageSize = min(max(limit, 1), 100)
        let json = try await call(host: Self.contentHost, path: "/pc/bmw/rank/rank-info/v1.0", query: [
            ("rankId", rankID), ("pageNo", String(offset / pageSize + 1)), ("pageSize", String(pageSize)),
        ])
        guard let data = json["data"] as? [String: Any],
              let rows = data["contents"] as? [[String: Any]] else { throw MiguError.invalidResponse }
        let songs = rows.compactMap { row -> ProviderSong? in
            if let text = row["songData"] as? String, !text.isEmpty,
               let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                return Self.song(object)
            }
            var flat: [String: Any] = [
                "contentId": row["resId"] as Any, "copyrightId": row["copyrightId"] as Any,
                "songId": row["songId"] as Any, "songName": row["txt"] as Any,
                "album": row["txt3"] as Any, "img3": row["img"] as Any, "duration": 0,
            ]
            flat["singerList"] = [["id": "", "name": row["txt2"] as Any]]
            return Self.song(flat)
        }
        return Array(songs.dropFirst(offset % pageSize))
    }

    // MARK: - Playback

    struct PlaybackResource {
        let url: String
        let format: String
        let bitrate: Int
        let quality: AudioQuality
        let durationMS: Int
        /// The toneFlag that actually returned this URL — never higher than
        /// what the server served.
        let toneFlag: String
    }

    /// LX mg mapping: PQ 128k, HQ 320k, SQ FLAC, ZQ FLAC 24-bit.
    nonisolated static func toneFlag(for quality: AudioQuality?) -> String {
        switch quality {
        case .standard?, .higher?: return "PQ"
        case .exhigh?: return "HQ"
        case .lossless?: return "SQ"
        case .hires?: return "ZQ"
        case nil: return "PQ"
        }
    }

    nonisolated static func quality(for toneFlag: String) -> AudioQuality {
        switch toneFlag {
        case "PQ": return .standard
        case "HQ": return .exhigh
        case "SQ": return .lossless
        case "ZQ", "ZQ24": return .hires
        default: return .standard
        }
    }

    nonisolated static func format(for toneFlag: String) -> String {
        toneFlag == "SQ" || toneFlag.hasPrefix("ZQ") ? "flac" : "mp3"
    }

    /// Only PQ/HQ have a nominal bitrate worth reporting; the listen
    /// response was never observed with a successful payload, so SQ/ZQ
    /// report 0 rather than an invented number.
    nonisolated static func nominalBitrate(for toneFlag: String) -> Int {
        switch toneFlag {
        case "PQ": return 128_000
        case "HQ": return 320_000
        default: return 0
        }
    }

    /// Tries the requested tone, then steps down (HQ → PQ). A 440001
    /// region refusal is terminal — no lower tone will pass it — so it is
    /// thrown at once instead of burning the ladder.
    func playback(_ reference: MiguTrackReference, quality: AudioQuality?) async throws -> PlaybackResource {
        let requested = Self.toneFlag(for: quality)
        var ladder = [requested, "HQ", "PQ"]
        ladder = ladder.reduce(into: []) { result, tone in if !result.contains(tone) { result.append(tone) } }
        var lastError: Error = MiguError.notPlayable
        for tone in ladder {
            do {
                return try await listen(reference: reference, toneFlag: tone)
            } catch MiguError.regionRestricted {
                throw MiguError.regionRestricted("抱歉，应版权方要求，该内容暂无法在当前地区提供服务")
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func listen(reference: MiguTrackReference, toneFlag: String) async throws -> PlaybackResource {
        let json = try await call(host: Self.contentHost, path: "/MIGUM3.0/strategy/pc/listen/v1.0", query: [
            ("resourceType", "2"), ("copyrightId", reference.copyrightId),
            ("contentId", reference.contentId), ("toneFlag", toneFlag),
        ])
        guard let data = json["data"] as? [String: Any] else { throw MiguError.invalidResponse }
        if let cannotCode = Self.string(data["cannotCode"]).nilIfEmpty {
            if cannotCode == "440001" {
                throw MiguError.regionRestricted(Self.dialogText(data) ?? "")
            }
            throw MiguError.notPlayable
        }
        if let url = Self.playURL(in: data), !url.isEmpty {
            return PlaybackResource(url: url, format: Self.format(for: toneFlag),
                                    bitrate: Self.nominalBitrate(for: toneFlag),
                                    quality: Self.quality(for: toneFlag),
                                    durationMS: Self.int(data["duration"]) ?? 0, toneFlag: toneFlag)
        }
        // MIGUM2.0 fallback (mxget: `data.url`); same region gate applies.
        let fallback = try await call(host: Self.contentHost, path: "/MIGUM2.0/v2.0/content/listen-url", query: [
            ("copyrightId", reference.copyrightId), ("netType", "01"), ("toneFlag", toneFlag),
        ])
        guard let fallbackData = fallback["data"] as? [String: Any],
              let url = Self.string(fallbackData["url"]).nilIfEmpty else { throw MiguError.notPlayable }
        return PlaybackResource(url: url, format: Self.format(for: toneFlag),
                                bitrate: Self.nominalBitrate(for: toneFlag),
                                quality: Self.quality(for: toneFlag), durationMS: 0, toneFlag: toneFlag)
    }

    /// The successful listen payload was never observed from this VM
    /// (440001 on every attempt), so the URL is read from every key any
    /// known client uses, one nesting level deep. Nothing here invents a
    /// field: a key that is absent simply does not match.
    nonisolated static func playURL(in data: [String: Any]) -> String? {
        let keys = ["playUrl", "url", "listenUrl", "audioUrl", "songUrl", "playURL"]
        for key in keys {
            if let url = Self.string(data[key]).nilIfEmpty { return url }
        }
        for value in data.values {
            guard let nested = value as? [String: Any] else { continue }
            for key in keys {
                if let url = Self.string(nested[key]).nilIfEmpty { return url }
            }
        }
        return nil
    }

    nonisolated static func dialogText(_ data: [String: Any]) -> String? {
        ((data["dialogInfo"] as? [String: Any])?["text"] as? String)?.nilIfEmpty
    }

    // MARK: - Lyrics

    /// Plain LRC from the search payload's `lrcUrl` (verified HTTP 200).
    /// `mrcUrl` is an encrypted word-timing lyric (LX decrypts it with its
    /// own `mrc` module); HAo has no MRC decoder, so it is not used and a
    /// song with only an `mrcUrl` reports no lyric rather than a broken one.
    /// `trcUrl` (translation) is fetched the same plain way when present.
    func lyric(_ reference: MiguTrackReference) async throws -> LyricResponse {
        if let lrcUrl = reference.lrcUrl, !lrcUrl.isEmpty {
            let text = try await fetchText(lrcUrl)
            var translation: String?
            if let trcUrl = reference.trcUrl, !trcUrl.isEmpty {
                translation = try? await fetchText(trcUrl)
            }
            return Self.lyricResponse(lrc: text, translation: translation)
        }
        // No lyric URL on the song: the listen response was never observed
        // with a usable `lrcUrl` either, so report no lyric rather than
        // burning a playback request on a guess.
        throw MiguError.noLyric
    }

    nonisolated static func lyricResponse(lrc: String, translation: String? = nil) -> LyricResponse {
        LyricResponse(lrc: .init(lyric: lrc),
                      tlyric: translation.map { .init(lyric: $0) },
                      romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                      lyricUser: nil, transUser: nil,
                      nolyric: lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      uncollected: nil)
    }

    // MARK: - Not ported (deliberately)

    /// Album / artist detail: anonymous calls return 299997 per the task
    /// brief, and no logged-in detail endpoint was verified. Callers must
    /// not route Migu albums/artists here.
    func albumDetail(_ id: String) async throws -> Never { throw MiguError.unsupportedDetail }
    func artistDetail(_ id: String) async throws -> Never { throw MiguError.unsupportedDetail }

    // MARK: - Response models

    nonisolated static func song(_ item: [String: Any]) -> ProviderSong? {
        guard let contentId = Self.string(item["contentId"]).nilIfEmpty,
              let copyrightId = Self.string(item["copyrightId"]).nilIfEmpty,
              let name = Self.string(item["songName"]).nilIfEmpty ?? Self.string(item["name"]).nilIfEmpty else { return nil }
        let singers = item["singerList"] as? [[String: Any]] ?? []
        let artists = singers.compactMap { row -> ProviderArtist? in
            let singerName = Self.string(row["name"])
            guard !singerName.isEmpty else { return nil }
            return ProviderArtist(id: Self.string(row["id"]), name: singerName,
                                  coverURL: Self.coverURL(row["img"]), source: .migu)
        }
        let names = artists.isEmpty
            ? Self.string(item["singer"]).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            : artists.map(\.name)
        let ext = item["ext"] as? [String: Any] ?? [:]
        let lrcUrl = Self.string(ext["lrcUrl"]).nilIfEmpty ?? Self.string(item["lrcUrl"]).nilIfEmpty
        let mrcUrl = Self.string(ext["mrcUrl"]).nilIfEmpty ?? Self.string(item["mrcUrl"]).nilIfEmpty
        let trcUrl = Self.string(ext["trcUrl"]).nilIfEmpty ?? Self.string(item["trcUrl"]).nilIfEmpty
        let reference = MiguTrackReference(
            contentId: contentId, copyrightId: copyrightId,
            songId: Self.string(item["songId"]).nilIfEmpty,
            albumId: Self.string(item["albumId"]).nilIfEmpty,
            artists: artists.isEmpty ? nil : artists,
            lrcUrl: lrcUrl, mrcUrl: mrcUrl, trcUrl: trcUrl)
        let formats = item["audioFormats"] as? [[String: Any]] ?? []
        let vip = formats.contains { ($0["showTags"] as? [String] ?? []).contains("vip") }
        return ProviderSong(
            id: PlatformMusicAPI.identifier(provider: .migu, kind: "song", value: contentId),
            name: name, artists: names.joined(separator: " / "),
            album: Self.string(item["album"]),
            coverURL: Self.coverURL(item["img3"] ?? item["img2"] ?? item["img1"] ?? item["img"]),
            duration: TimeInterval(Self.int(item["duration"]) ?? 0),
            source: .migu, migu: reference, fee: vip ? 1 : 0)
    }

    // MARK: - Loose value helpers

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

    nonisolated static func coverURL(_ value: Any?) -> URL? {
        var text = string(value)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("/") { text = "https://d.musicapp.migu.cn" + text }
        else if text.hasPrefix("http://") { text = "https://" + text.dropFirst("http://".count) }
        return URL(string: text)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Login view (official web page in an isolated WKWebView)

/// The login sheet for Migu: the official page in the isolated web view,
/// polling the jar for `pacmtoken` every 2 seconds. Nothing here captures
/// a password — the user types into Migu's own page.
struct MiguLoginView: View {
    let onLoggedIn: ([String: String]) -> Void
    @State private var webView: WKWebView?
    @State private var done = false
    @State private var status = "正在打开咪咕登录页…"

    var body: some View {
        VStack(spacing: 12) {
            if let webView {
                MiguLoginBrowser(webView: webView)
                    .frame(height: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                ProgressView()
                    .frame(height: 420)
            }
            Text(status)
                .font(.system(size: 12.5)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal)
            Text("请在上方网页中使用手机号登录（验证码 / 密码 / SIM，依官方页面提供的方式为准）；登录成功后会自动继续。")
                .font(.system(size: 12.5)).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center).padding(.horizontal)
        }
        .task {
            let webView = MiguMusicAPI.shared.beginLogin()
            self.webView = webView
            status = "请在网页中完成登录"
            while !Task.isCancelled, !done {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, !done else { return }
                do {
                    if let credentials = try await MiguMusicAPI.shared.pollLoginCookies() {
                        done = true
                        onLoggedIn(credentials)
                        return
                    }
                } catch {
                    status = error.localizedDescription
                    return
                }
            }
        }
        .onDisappear {
            MiguMusicAPI.shared.cancelLogin()
        }
    }
}

private struct MiguLoginBrowser: PlatformViewRepresentable {
    let webView: WKWebView
#if os(iOS)
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
#else
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
#endif
}
