// Bilibili (哔哩哔哩音频) — HAo Music 实现。
//
// 接口照 SocialSisterYi/bilibili-API-collect（BAC Document）的音频一节
// 与登录一节重写，不直接复制任何参考代码：
//   登录：passport.bilibili.com/x/passport-login/web/qrcode/generate（取
//     qrcode_key + 二维码 url）/ x/passport-login/web/qrcode/poll（轮询，
//     86101 未扫、86090 已扫未确认、86038 失效、0 成功后从 data.url 与
//     Set-Cookie 取 SESSDATA / bili_jct / DedeUserID）；资料走
//     api.bilibili.com/x/web-interface/nav。
//   音频（auid，B 站音频区；没有专辑——go-music-api 的能力表里 Bilibili
//     专辑也是空的，这里不编专辑详情）：
//     www.bilibili.com/audio/music-service-c/web/song/info（基本信息，
//       含 lyric 的 .lrc 地址）、web/url（192K 音频流，匿名可用；
//       type -1 是 30 秒试听）、api.bilibili.com/audio/music-service-c/url
//       （登录后按 quality 取 128K/192K/320K/FLAC，privilege 必须为 2）、
//     web/menu/hit（热门歌单）、web/menu/rank（热门榜单，audios 只带
//       前 3 首预览）、web/menu/info（歌单元数据）、
//     web/collections/list（登录后自己的音频收藏夹，sids 直接给出 auid）。
//   搜索：主站搜索 search_type=music，走 WBI 签名（签名密钥每次从 nav
//     的 wbi_img 现取，mixin 表是 BAC 公开的 WBI 文档算法，不是私钥）。
//     本机实测：VM 出口 IP 被降级过滤（code -1200 / HTTP 412），搜索未
//     验成，见本文件 searchSongs 与移交报告。
//   歌单曲目：web/menu/song（sid/menuId、www 与 api 两个 host、ps 20）
//     实测一律返回 data null——公开歌单没有可用的完整曲目接口，只接
//     menu/rank 的 3 首预览（再用 song/info 补封面与作者），不假装有全量。
//   音质按实测映射：匿名 web 端只给 192K；320K / FLAC 只有登录后经
//     app 端接口才可能拿到，拿不到就报实际给的档位，不谎报。
//   未登录时匿名能播的播（192K），不能播的（type -1 试听、付费）不假装能播。
// 会话 cookie（SESSDATA 等）只存钥匙串 beans.bilibili.auth.v1，不写
// UserDefaults、不写日志。buvid3 是匿名设备标识（随机生成存 UserDefaults），
// 不是账号凭证。
import CryptoKit
import Foundation

/// 指向一首 B 站音频（auid）。音频来自音频区投稿，没有专辑；关联稿件
/// bvid 只作展示用，不当专辑。
struct BilibiliTrackReference: Codable, Hashable, Sendable {
    let audioID: String
    var lyricURL: String? = nil
    var artists: [ProviderArtist]? = nil
    var bvid: String? = nil
}

/// 指向一个 B 站歌单。menu 是公开歌单（menu/hit），chart 是热门榜单
/// （menu/rank），collection 是登录账号自己的音频收藏夹。
struct BilibiliPlaylistReference: Codable, Hashable, Sendable {
    enum Kind: String, Codable {
        case menu, collection, chart
    }

    let playlistID: String
    let kind: Kind
    /// 默认收藏夹（collections/list 里 type == 1）就是“我喜欢”。
    var isDefaultCollection: Bool? = nil
    /// 收藏夹内含的 auid（collections/list 直接给出）；公开歌单没有。
    var sids: [String]? = nil
}

enum BilibiliError: LocalizedError, Equatable {
    case authRequired, notPlayable, previewOnly, noLyric, business(Int), invalidResponse, qrExpired, searchUnavailable

    var errorDescription: String? {
        switch self {
        case .authRequired: return "哔哩哔哩登录已失效，请使用哔哩哔哩 App 重新扫码"
        case .notPlayable: return "哔哩哔哩暂无此音频的播放权限"
        case .previewOnly: return "当前账号仅可试听此音频"
        case .noLyric: return "哔哩哔哩音频没有这首歌的歌词"
        case .business(let code): return "哔哩哔哩请求被拒绝（\(code)），请稍后重试"
        case .invalidResponse: return "哔哩哔哩返回了无法识别的数据，请稍后重试"
        case .qrExpired: return "二维码已过期，请刷新"
        case .searchUnavailable: return "哔哩哔哩搜索暂不可用，请稍后重试"
        }
    }
}

@MainActor
final class BilibiliMusicAPI {
    static let shared = BilibiliMusicAPI(persistsSession: true)

    private static let credentialKey = "beans.bilibili.auth.v1"
    private static let buvidKey = "bilibili.buvid3.v1"
    private static let qrLifetime: TimeInterval = 180
    /// 二维码 32 字符 key；登录成功后的 SESSDATA 有效期由服务端定。
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"

    private let session: URLSession
    private let persistsSession: Bool
    private let now: () -> Date
    private(set) var credentials: [String: String] = [:]
    private(set) var revision = UUID()
    private var pendingQRCodes: [String: Date] = [:]
    private var wbiKeys: (img: String, sub: String, fetchedAt: Date)?

    var userID: String { credentials["userid"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    init(configuration: URLSessionConfiguration = .ephemeral, persistsSession: Bool = false,
         now: @escaping () -> Date = Date.init) {
        configuration.timeoutIntervalForRequest = 15
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
        self.persistsSession = persistsSession
        self.now = now
        if persistsSession,
           let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            credentials = saved
        }
    }

    // MARK: 会话

    nonisolated static func validSessionID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096
            && !value.contains { $0.isWhitespace || $0 == ";" || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true }
    }

    nonisolated static func validSession(_ value: [String: String]) -> Bool {
        guard let userID = value["userid"], !userID.isEmpty, userID.allSatisfy(\.isNumber),
              let sessdata = value["sessdata"], validSessionID(sessdata) else { return false }
        return true
    }

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else { throw BilibiliError.authRequired }
        if persistsSession, !ProviderCredentialDefaults.shared.set(value, forKey: Self.credentialKey) {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        if credentials["userid"] != value["userid"] || credentials["sessdata"] != value["sessdata"] {
            revision = UUID()
        }
        credentials = value
    }

    func logout() throws {
        if persistsSession {
            ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
            if let error = ProviderCredentialDefaults.shared.lastError {
                throw MusicProviderError.storage(error)
            }
        }
        credentials = [:]
        pendingQRCodes = [:]
        revision = UUID()
    }

    private func expire(_ rejected: [String: String]?) {
        guard persistsSession, let rejected, rejected == credentials else { return }
        try? logout()
    }

    /// 匿名设备标识：随机生成、只放 Cookie 头，不是账号凭证。
    private var buvid3: String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: Self.buvidKey), !saved.isEmpty { return saved }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased() + "infoc"
        defaults.set(generated, forKey: Self.buvidKey)
        return generated
    }

    private func cookieHeader(_ account: [String: String]? = nil) -> String {
        var parts = ["buvid3=\(buvid3)"]
        let account = account ?? (isLoggedIn ? credentials : nil)
        if let account {
            if let sessdata = account["sessdata"], !sessdata.isEmpty { parts.append("SESSDATA=\(sessdata)") }
            if let jct = account["bili_jct"], !jct.isEmpty { parts.append("bili_jct=\(jct)") }
            if let mid = account["userid"], !mid.isEmpty { parts.append("DedeUserID=\(mid)") }
            if let ckmd5 = account["DedeUserID__ckMd5"], !ckmd5.isEmpty { parts.append("DedeUserID__ckMd5=\(ckmd5)") }
        }
        return parts.joined(separator: "; ")
    }

    // MARK: 请求

    private func getJSON(host: String, path: String, query: [(String, String)] = [],
                         account: [String: String]? = nil) async throws -> (json: [String: Any], headers: [AnyHashable: Any]) {
        var components = URLComponents(string: host + path)
        components?.queryItems = query.map { .init(name: $0.0, value: $0.1) }
        guard let url = components?.url else { throw BilibiliError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader(account), forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BilibiliError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderRequestError.httpStatus(http.statusCode, "")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BilibiliError.invalidResponse
        }
        return (json, http.allHeaderFields)
    }

    private func getData(host: String, path: String, query: [(String, String)] = [],
                         account: [String: String]? = nil) async throws -> [String: Any] {
        return try await getJSON(host: host, path: path, query: query, account: account).json
    }

    /// 音频区接口用 code 0 表示成功；-101/-400 之外，未登录时常见
    /// 72010002；7201006 是音频不存在或已下架。
    private func check(_ json: [String: Any], account: [String: String]? = nil) throws {
        let code = Self.int(json["code"]) ?? -1
        guard code == 0 else {
            switch code {
            case -101, 72010002:
                // 显式传了哪个账号就只清那个账号；没传就是当前会话的请求。
                expire(account ?? (credentials.isEmpty ? nil : credentials))
                throw BilibiliError.authRequired
            case 7201006:
                throw BilibiliError.notPlayable
            default:
                throw BilibiliError.business(code)
            }
        }
    }

    nonisolated static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    nonisolated static func string(_ value: Any?) -> String {
        switch value {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    nonisolated static func coverURL(_ value: Any?) -> URL? {
        var text = string(value)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("//") { text = "https:" + text }
        // 音频区封面常是 http://i0.hdslb.com，走 https 同样可达。
        if text.hasPrefix("http://"), text.contains(".hdslb.com/") {
            text = "https://" + text.dropFirst("http://".count)
        }
        return URL(string: text)
    }

    // MARK: 扫码登录

    struct QRCode {
        let key: String
        let scanURL: URL
    }

    enum QRStatus: Equatable {
        case waiting, scanned, expired, confirmed([String: String])
    }

    func qrCode() async throws -> QRCode {
        pendingQRCodes = pendingQRCodes.filter { $0.value > now() }
        let json = try await getData(host: "https://passport.bilibili.com",
                                     path: "/x/passport-login/web/qrcode/generate")
        try check(json)
        guard let data = json["data"] as? [String: Any],
              let urlString = data["url"] as? String, let url = URL(string: urlString),
              let key = data["qrcode_key"] as? String, !key.isEmpty else {
            throw BilibiliError.invalidResponse
        }
        pendingQRCodes[key] = now().addingTimeInterval(Self.qrLifetime)
        return QRCode(key: key, scanURL: url)
    }

    func isQRCodeExpired(_ key: String) -> Bool {
        guard let expiresAt = pendingQRCodes[key] else { return true }
        return expiresAt <= now()
    }

    func cancelLogin(_ key: String? = nil) {
        if let key { pendingQRCodes[key] = nil } else { pendingQRCodes = [:] }
    }

    /// 轮询成功后凭证来自两处：响应头 Set-Cookie 与 data.url 的 query
    /// 参数（BBDown 的教训：只存 poll 返回的临时票据、不换 SESSDATA，
    /// 扫码会显示成功但实际没登录）。两处都没有 SESSDATA 就不认这次确认。
    func pollQRCode(_ key: String) async throws -> QRStatus {
        guard let expiresAt = pendingQRCodes[key], expiresAt > now() else {
            pendingQRCodes[key] = nil
            return .expired
        }
        let (json, headers) = try await getJSON(host: "https://passport.bilibili.com",
                                                path: "/x/passport-login/web/qrcode/poll",
                                                query: [("qrcode_key", key)])
        let data = json["data"] as? [String: Any] ?? [:]
        switch Self.int(data["code"]) ?? Self.int(json["code"]) {
        case 86101:
            return .waiting
        case 86090:
            return .scanned
        case 86038:
            pendingQRCodes[key] = nil
            return .expired
        case 0:
            break
        default:
            throw BilibiliError.invalidResponse
        }
        var cookies = Self.cookiesFromHeaders(headers)
        if let urlString = data["url"] as? String,
           let queryItems = URLComponents(string: urlString)?.queryItems {
            for item in queryItems where cookies[item.name] == nil {
                cookies[item.name] = item.value ?? ""
            }
        }
        guard let sessdata = cookies["SESSDATA"], Self.validSessionID(sessdata),
              let mid = cookies["DedeUserID"], !mid.isEmpty, mid.allSatisfy(\.isNumber) else {
            // 确认到达但凭证还没落袋：继续轮询同一 key，不存半截账号。
            return .scanned
        }
        var credentials: [String: String] = ["userid": mid, "sessdata": sessdata]
        if let jct = cookies["bili_jct"] { credentials["bili_jct"] = jct }
        if let ckmd5 = cookies["DedeUserID__ckMd5"] { credentials["DedeUserID__ckMd5"] = ckmd5 }
        let profile = try await nav(credentials: credentials)
        guard Self.string((profile["data"] as? [String: Any])?["mid"]) == mid else {
            throw BilibiliError.authRequired
        }
        let info = (profile["data"] as? [String: Any]) ?? [:]
        let nickname = Self.string(info["uname"])
        if !nickname.isEmpty { credentials["nickname"] = nickname }
        if let avatar = Self.coverURL(info["face"])?.absoluteString, !avatar.isEmpty {
            credentials["avatar"] = avatar
        }
        pendingQRCodes = [:]
        return .confirmed(credentials)
    }

    /// Set-Cookie 在 allHeaderFields 里可能被逗号合并；按 key 逐个取首个匹配。
    nonisolated static func cookiesFromHeaders(_ headers: [AnyHashable: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            guard Self.string(key).lowercased() == "set-cookie" else { continue }
            for pair in Self.string(value).components(separatedBy: ",") {
                let trimmed = pair.trimmingCharacters(in: .whitespaces)
                guard let equals = trimmed.firstIndex(of: "=") else { continue }
                let name = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: equals)...])
                    .components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                if ["SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5"].contains(name),
                   result[name] == nil, !value.isEmpty {
                    result[name] = value
                }
            }
        }
        return result
    }

    // MARK: 资料与会员

    /// nav：isLogin / mid / uname / face / vipStatus。匿名调用也返回
    /// code 0（isLogin false），所以调用方要自己看 isLogin。
    func nav(credentials: [String: String]? = nil) async throws -> [String: Any] {
        let json = try await getData(host: "https://api.bilibili.com",
                                     path: "/x/web-interface/nav", account: credentials)
        try check(json, account: credentials)
        return json
    }

    func profile(credentials: [String: String]) async throws -> [String: Any] {
        let json = try await nav(credentials: credentials)
        let data = json["data"] as? [String: Any] ?? [:]
        guard Self.int(data["isLogin"]) == 1,
              Self.string(data["mid"]) == credentials["userid"] else {
            throw BilibiliError.authRequired
        }
        return data
    }

    func validity(credentials: [String: String]) async throws -> MusicAccountValidity {
        guard Self.validSession(credentials) else { return .invalid }
        do {
            _ = try await profile(credentials: credentials)
            return .valid
        } catch BilibiliError.authRequired {
            return .invalid
        }
    }

    /// vipStatus 语义未在 BAC 文档里单独核实（nav 只给数值）：1 当大会员，
    /// 其余当非会员；失败返回 .unknown，不谎报。
    func membership(credentials: [String: String]) async throws -> MusicMembership {
        guard Self.validSession(credentials) else { return .unknown }
        do {
            let data = try await profile(credentials: credentials)
            return Self.int(data["vipStatus"]) == 1 ? .bilibiliVIP : .none
        } catch BilibiliError.authRequired {
            return .unknown
        }
    }

    /// 用缓存凭证刷新昵称与头像；失败不抛错，资料保持旧值。
    @discardableResult
    func refreshProfile() async -> Bool {
        let current = credentials
        guard isLoggedIn, let info = try? await profile(credentials: current),
              Self.string(info["mid"]) == current["userid"], credentials == current else { return false }
        var next = current
        let nickname = Self.string(info["uname"])
        if !nickname.isEmpty { next["nickname"] = nickname }
        if let avatar = Self.coverURL(info["face"])?.absoluteString, !avatar.isEmpty {
            next["avatar"] = avatar
        }
        guard next != current else { return false }
        do {
            try restore(next)
            return true
        } catch {
            return false
        }
    }

    // MARK: 歌曲

    /// song/info：id / uid / uname / author / title / cover / intro /
    /// lyric（.lrc 地址）/ duration（秒）/ aid / bvid / cid。
    func songInfo(_ audioID: String) async throws -> [String: Any] {
        let json = try await getData(host: "https://www.bilibili.com",
                                     path: "/audio/music-service-c/web/song/info",
                                     query: [("sid", audioID)])
        try check(json)
        guard let data = json["data"] as? [String: Any], !data.isEmpty else {
            throw BilibiliError.notPlayable
        }
        return data
    }

    nonisolated static func song(_ object: [String: Any]?) -> ProviderSong? {
        guard let object, let id = Self.int(object["id"]), id > 0 else { return nil }
        let audioID = String(id)
        let author = string(object["author"])
        let uname = string(object["uname"])
        let artists = author.isEmpty ? uname : author
        var credits: [ProviderArtist] = []
        if let uid = Self.int(object["uid"]), uid > 0, !artists.isEmpty {
            credits.append(ProviderArtist(id: String(uid), name: artists, coverURL: nil, source: .bilibili))
        }
        let reference = BilibiliTrackReference(audioID: audioID,
                                               lyricURL: string(object["lyric"]).isEmpty ? nil : string(object["lyric"]),
                                               artists: credits.isEmpty ? nil : credits,
                                               bvid: string(object["bvid"]).isEmpty ? nil : string(object["bvid"]))
        return ProviderSong(id: id, name: string(object["title"]), artists: artists,
                            album: "", coverURL: coverURL(object["cover"]),
                            duration: TimeInterval(max(0, Self.int(object["duration"]) ?? 0)),
                            source: .bilibili, bilibili: reference)
    }

    /// menu/rank 的 audios 预览只有 id / title / duration，用 song/info
    /// 逐个补封面与作者；补不到的就用预览本身。
    func enrichPreview(_ audio: [String: Any]) async -> ProviderSong? {
        guard let id = Self.int(audio["id"]), id > 0 else { return nil }
        if let full = try? await songInfo(String(id)), let song = Self.song(full) {
            return song
        }
        let reference = BilibiliTrackReference(audioID: String(id))
        return ProviderSong(id: id, name: Self.string(audio["title"]), artists: "",
                            album: "", coverURL: nil,
                            duration: TimeInterval(max(0, Self.int(audio["duration"]) ?? 0)),
                            source: .bilibili, bilibili: reference)
    }

    // MARK: 播放

    struct PlaybackResource {
        let url: String
        let format: String
        let bitrate: Int
        /// 服务端实际给的档位（type 映射），不是请求的档位。
        let quality: AudioQuality
        let durationMS: Int
    }

    /// BAC 音质 qn：0 流畅 128K、1 标准 192K、2 高品质 320K、3 无损 FLAC
    /// （大会员）。请求档位只决定去问哪一档，实际以返回的 type 为准。
    nonisolated static func qualityNumber(for quality: AudioQuality?) -> Int {
        switch quality {
        case .standard?, .higher?: return 1
        case .exhigh?: return 2
        case .lossless?, .hires?, nil: return 3
        }
    }

    nonisolated static func servedQuality(type: Int) -> AudioQuality {
        switch type {
        case 3: return .lossless
        case 2: return .exhigh
        case 1: return .higher
        case 0: return .standard
        default: return .standard
        }
    }

    /// 先走登录的 app 端接口（能拿 320K / FLAC，也能播付费完整版）；
    /// 失败或未登录就回落 web 端接口（只给 192K，付费歌只给 30 秒试听，
    /// type -1）。type -1 一律当试听处理，不交给播放器假装完整。
    func playback(_ reference: BilibiliTrackReference, quality: AudioQuality?) async throws -> PlaybackResource {
        let audioID = reference.audioID
        if isLoggedIn {
            do {
                let json = try await getData(host: "https://api.bilibili.com",
                                             path: "/audio/music-service-c/url",
                                             query: [("songid", audioID),
                                                     ("quality", String(Self.qualityNumber(for: quality))),
                                                     ("privilege", "2"),
                                                     ("mid", userID)])
                if Self.int(json["code"]) == 0,
                   let data = json["data"] as? [String: Any],
                   let resource = try Self.playbackResource(data) {
                    return resource
                }
            } catch BilibiliError.previewOnly {
                throw BilibiliError.previewOnly
            } catch {
                // 登录态的 app 端接口失败就回落 web 端，不直接判死刑。
            }
        }
        let json = try await getData(host: "https://www.bilibili.com",
                                     path: "/audio/music-service-c/web/url",
                                     query: [("sid", audioID), ("quality", "2"), ("privilege", "2")])
        try check(json)
        guard let data = json["data"] as? [String: Any],
              let resource = try Self.playbackResource(data) else {
            throw BilibiliError.notPlayable
        }
        return resource
    }

    nonisolated static func playbackResource(_ data: [String: Any]) throws -> PlaybackResource? {
        let type = Self.int(data["type"]) ?? -1
        if type == -1 { throw BilibiliError.previewOnly }
        let cdns = data["cdns"] as? [String] ?? []
        guard let address = cdns.first(where: { !$0.isEmpty }),
              let url = URL(string: address), ["http", "https"].contains(url.scheme ?? "") else {
            return nil
        }
        let lowercased = address.lowercased()
        let format = lowercased.contains(".flac") ? "flac" : (lowercased.contains(".mp3") ? "mp3" : "m4a")
        let bitrate: Int
        switch type {
        case 3: bitrate = 1000
        case 2: bitrate = 320
        case 1: bitrate = 192
        default: bitrate = 128
        }
        return PlaybackResource(url: address, format: format, bitrate: bitrate * 1000,
                                quality: servedQuality(type: type), durationMS: 0)
    }

    // MARK: 歌词

    /// song/info 的 lyric 字段就是 .lrc 文件地址，直接取文本。
    func lyric(audioID: String) async throws -> LyricResponse {
        let info = try await songInfo(audioID)
        guard let address = Self.coverURL(info["lyric"])?.absoluteString,
              let url = URL(string: address) else {
            throw BilibiliError.noLyric
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BilibiliError.noLyric
        }
        return LyricResponse(lrc: .init(lyric: text), tlyric: nil, romalrc: nil, yrc: nil,
                             ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil,
                             nolyric: false, uncollected: nil)
    }

    // MARK: 榜单与热门歌单

    struct Chart {
        let playlist: ProviderPlaylist
        let preview: [ProviderSong]
    }

    /// menu/rank：12 个榜单（新曲推荐 / 热歌榜 / 原创榜……），每单 audios
    /// 只带前 3 首预览。snum 实测恒为 0，用预览数兜底 trackCount。
    func charts() async throws -> [Chart] {
        let json = try await getData(host: "https://www.bilibili.com",
                                     path: "/audio/music-service-c/web/menu/rank",
                                     query: [("pn", "1"), ("ps", "20")])
        try check(json)
        let rows = (json["data"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        var charts: [Chart] = []
        for row in rows {
            guard let menuID = Self.int(row["menuId"]), menuID > 0,
                  seen.insert(String(menuID)).inserted else { continue }
            let title = Self.string(row["title"])
            guard !title.isEmpty else { continue }
            var playlist = ProviderPlaylist(id: menuID, name: title, coverURL: Self.coverURL(row["cover"]),
                                            trackCount: max(Self.int(row["snum"]) ?? 0,
                                                            (row["audios"] as? [[String: Any]] ?? []).count),
                                            source: .bilibili)
            playlist.bilibili = BilibiliPlaylistReference(playlistID: String(menuID), kind: .chart)
            let audios = row["audios"] as? [[String: Any]] ?? []
            // 3 首预览各要一次 song/info 补封面与作者，并行取。
            let preview = await withTaskGroup(of: (Int, ProviderSong?).self) { group in
                for (index, audio) in audios.enumerated() {
                    group.addTask { (index, await self.enrichPreview(audio)) }
                }
                var ordered: [Int: ProviderSong] = [:]
                for await (index, song) in group { if let song { ordered[index] = song } }
                return audios.indices.compactMap { ordered[$0] }
            }
            charts.append(Chart(playlist: playlist, preview: preview))
        }
        return charts
    }

    /// 一个榜单的曲目：只有 rank 预览的 3 首，接口不给更多。
    func chartSongs(_ menuID: String) async throws -> [ProviderSong] {
        let json = try await getData(host: "https://www.bilibili.com",
                                     path: "/audio/music-service-c/web/menu/rank",
                                     query: [("pn", "1"), ("ps", "20")])
        try check(json)
        let rows = (json["data"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        guard let row = rows.first(where: { Self.string($0["menuId"]) == menuID }) else {
            throw BilibiliError.invalidResponse
        }
        let audios = row["audios"] as? [[String: Any]] ?? []
        return await withTaskGroup(of: (Int, ProviderSong?).self) { group in
            for (index, audio) in audios.enumerated() {
                group.addTask { (index, await self.enrichPreview(audio)) }
            }
            var ordered: [Int: ProviderSong] = [:]
            for await (index, song) in group { if let song { ordered[index] = song } }
            return audios.indices.compactMap { ordered[$0] }
        }
    }

    /// menu/hit：热门歌单（11 个）。只有元数据，没有曲目接口。
    func recommendedPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        let json = try await getData(host: "https://www.bilibili.com",
                                     path: "/audio/music-service-c/web/menu/hit",
                                     query: [("pn", "1"), ("ps", String(min(max(limit, 1), 30)))])
        try check(json)
        let rows = (json["data"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return rows.compactMap { row -> ProviderPlaylist? in
            guard let menuID = Self.int(row["menuId"]), menuID > 0,
                  seen.insert(String(menuID)).inserted else { return nil }
            let title = Self.string(row["title"])
            guard !title.isEmpty else { return nil }
            var playlist = ProviderPlaylist(id: menuID, name: title, coverURL: Self.coverURL(row["cover"]),
                                            trackCount: Self.int(row["snum"]) ?? 0, source: .bilibili)
            playlist.bilibili = BilibiliPlaylistReference(playlistID: String(menuID), kind: .menu)
            return playlist
        }
    }

    /// 首页近期热播：各榜单的前 3 首预览拼起来。
    func trendingSongs(limit: Int) async throws -> [ProviderSong] {
        let charts = try await charts()
        var seen = Set<String>()
        var songs: [ProviderSong] = []
        for chart in charts {
            for song in chart.preview {
                guard let audioID = song.bilibili?.audioID, seen.insert(audioID).inserted else { continue }
                songs.append(song)
                if songs.count >= limit { return songs }
            }
        }
        return songs
    }

    // MARK: 歌单详情

    /// menu：menu/info 元数据 + rank 预览曲目（有才有，没有就是空歌单，
    /// 不编曲目）；chart：同 menu；collection：sids 逐个 song/info。
    func playlistDetail(_ reference: BilibiliPlaylistReference) async throws
        -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        switch reference.kind {
        case .collection:
            return try await collectionDetail(reference)
        case .menu, .chart:
            let json = try await getData(host: "https://www.bilibili.com",
                                         path: "/audio/music-service-c/web/menu/info",
                                         query: [("sid", reference.playlistID)])
            try check(json)
            guard let data = json["data"] as? [String: Any],
                  let menuID = Self.int(data["menuId"]), menuID > 0 else {
                throw BilibiliError.invalidResponse
            }
            var playlist = ProviderPlaylist(id: menuID, name: Self.string(data["title"]),
                                            coverURL: Self.coverURL(data["cover"]),
                                            trackCount: Self.int(data["snum"]) ?? 0, source: .bilibili)
            playlist.bilibili = reference
            let songs = (try? await chartSongs(reference.playlistID)) ?? []
            return (playlist, songs)
        }
    }

    private func collectionDetail(_ reference: BilibiliPlaylistReference) async throws
        -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        let sids = reference.sids ?? []
        let lists = try await userPlaylists()
        guard let item = lists.first(where: { $0.bilibili?.playlistID == reference.playlistID }) else {
            throw BilibiliError.invalidResponse
        }
        let ids = Array(sids.prefix(100))
        return (item, await withTaskGroup(of: (Int, ProviderSong?).self) { group in
            for (index, audioID) in ids.enumerated() {
                group.addTask {
                    let song = try? await self.songInfo(audioID)
                    return (index, song.flatMap(Self.song))
                }
            }
            var ordered: [Int: ProviderSong] = [:]
            for await (index, song) in group { if let song { ordered[index] = song } }
            return ids.indices.compactMap { ordered[$0] }
        })
    }

    // MARK: 我的收藏夹

    /// collections/list：登录后自己的音频收藏夹；每行直接带 sids（auid）。
    /// type 1 是默认收藏夹（“我喜欢”）。
    func userPlaylists() async throws -> [ProviderPlaylist] {
        guard isLoggedIn else { throw BilibiliError.authRequired }
        let account = credentials
        var playlists: [ProviderPlaylist] = []
        var page = 1
        while page <= 5 {
            let json = try await getData(host: "https://www.bilibili.com",
                                         path: "/audio/music-service-c/web/collections/list",
                                         query: [("pn", String(page)), ("ps", "50")],
                                         account: account)
            guard credentials == account else { throw CancellationError() }
            try check(json, account: account)
            let data = json["data"] as? [String: Any] ?? [:]
            let rows = data["data"] as? [[String: Any]] ?? []
            for row in rows {
                guard let mlid = Self.int(row["id"]), mlid > 0 else { continue }
                let menuID = Self.int(row["menuId"]) ?? 0
                let title = Self.string(row["title"])
                guard !title.isEmpty else { continue }
                let id = menuID > 0 ? menuID : mlid
                var playlist = ProviderPlaylist(id: id, name: title, coverURL: Self.coverURL(row["cover"]),
                                                trackCount: Self.int(row["song"]) ?? 0, source: .bilibili)
                playlist.ownerID = Self.string(row["uid"])
                playlist.isOwned = true
                let sids = (row["sids"] as? [Any] ?? []).compactMap { Self.int($0) }.map(String.init)
                playlist.bilibili = BilibiliPlaylistReference(playlistID: String(id), kind: .collection,
                                                              isDefaultCollection: Self.int(row["type"]) == 1,
                                                              sids: sids)
                playlists.append(playlist)
            }
            let pageCount = Self.int(data["pageCount"]) ?? 1
            if page >= pageCount || rows.isEmpty { break }
            page += 1
        }
        return playlists
    }

    func favoritesPlaylist() async throws -> ProviderPlaylist? {
        return try await userPlaylists().first { $0.bilibili?.isDefaultCollection == true }
    }

    // MARK: 搜索（WBI，未验成）

    /// 主站搜索 search_type=music。WBI 签名：先取 nav 的 wbi_img 两把
    /// key，按 BAC 公开的 mixin 表拼 32 位 key，对排好序的 query 做 md5。
    /// 本机实测：VM 出口 IP 下每次都回 code -1200（被降级过滤的请求）
    /// / HTTP 412，搜索未验成——国内网络的手机上可能通，要 chen 手机验证。
    func searchSongs(keyword: String, limit: Int, offset: Int) async throws -> (songs: [ProviderSong], total: Int?) {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 500 else { return ([], 0) }
        let page = offset / max(limit, 1) + 1
        let url = try await wbiSearchURL(keyword: keyword, page: page, pageSize: min(max(limit, 1), 50))
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue(cookieHeader(), forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BilibiliError.searchUnavailable
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BilibiliError.invalidResponse
        }
        let code = Self.int(json["code"]) ?? -1
        guard code == 0 else {
            if code == -1200 { throw BilibiliError.searchUnavailable }
            throw BilibiliError.business(code)
        }
        let body = json["data"] as? [String: Any] ?? [:]
        let rows = body["result"] as? [[String: Any]] ?? []
        let songs = rows.compactMap(Self.searchSong)
        let total = Self.int(body["numResults"])
        return (songs, total)
    }

    /// 搜索结果行：id 是 auid；title 带 <em class="keyword"> 高亮要去掉。
    nonisolated static func searchSong(_ row: [String: Any]) -> ProviderSong? {
        guard let id = Self.int(row["id"] ?? row["auid"]), id > 0 else { return nil }
        let title = Self.stripSearchHighlight(Self.string(row["title"]))
        guard !title.isEmpty else { return nil }
        let author = Self.string(row["author"])
        let reference = BilibiliTrackReference(audioID: String(id))
        return ProviderSong(id: id, name: title, artists: author, album: "",
                            coverURL: coverURL(row["pic"] ?? row["cover"]),
                            duration: TimeInterval(max(0, Self.int(row["duration"]) ?? 0)),
                            source: .bilibili, bilibili: reference)
    }

    nonisolated static func stripSearchHighlight(_ text: String) -> String {
        text.replacingOccurrences(of: "<em class=\"keyword\">", with: "")
            .replacingOccurrences(of: "</em>", with: "")
            .replacingOccurrences(of: "<em>", with: "")
    }

    private func wbiSearchURL(keyword: String, page: Int, pageSize: Int) async throws -> URL {
        let key = try await wbiKey()
        var params: [(String, String)] = [
            ("search_type", "music"), ("keyword", keyword),
            ("page", String(page)), ("page_size", String(pageSize)),
            ("wts", String(Int64(now().timeIntervalSince1970))),
        ]
        let encoded = params.sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\(Self.wbiEncode($0.1))" }.joined(separator: "&")
        let digest = Insecure.MD5.hash(data: Data((encoded + key).utf8))
            .map { String(format: "%02x", $0) }.joined()
        params.append(("w_rid", digest))
        var components = URLComponents(string: "https://api.bilibili.com/x/web-interface/search/type")
        components?.queryItems = params.map { .init(name: $0.0, value: $0.1) }
        guard let url = components?.url else { throw BilibiliError.invalidResponse }
        return url
    }

    /// WBI mixin 表（BAC 的 WBI 签名文档公开的 64 位顺序表）。
    nonisolated static let wbiMixinTable: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49,
        33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40, 61,
        26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
    ]

    nonisolated static func wbiEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private func wbiKey() async throws -> String {
        if let cached = wbiKeys, now().timeIntervalSince(cached.fetchedAt) < 3600 {
            return Self.wbiMixinKey(img: cached.img, sub: cached.sub)
        }
        let json = try await getData(host: "https://api.bilibili.com", path: "/x/web-interface/nav")
        guard let wbi = (json["data"] as? [String: Any])?["wbi_img"] as? [String: Any],
              let imgURL = wbi["img_url"] as? String, let subURL = wbi["sub_url"] as? String,
              let img = imgURL.split(separator: "/").last?.split(separator: ".").first.map(String.init),
              let sub = subURL.split(separator: "/").last?.split(separator: ".").first.map(String.init) else {
            throw BilibiliError.searchUnavailable
        }
        wbiKeys = (img, sub, now())
        return Self.wbiMixinKey(img: img, sub: sub)
    }

    nonisolated static func wbiMixinKey(img: String, sub: String) -> String {
        let mixed = img + sub
        return String(Self.wbiMixinTable.compactMap { $0 < mixed.count ? mixed[mixed.index(mixed.startIndex, offsetBy: $0)] : nil }.prefix(32))
    }
}
