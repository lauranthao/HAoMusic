// From Coda (Wow-CaiCai/Coda, AGPL-3.0), Core/Storage/MusicProvider.swift,
// upstream 0.1.3 (22bc58e). Logic follows Coda; rewritten, not copied.
// ProviderCredentialDefaults / MusicProviderError / MusicAccountValidity /
// providerLocalized() already exist in HAo (Core/Sources/QQ/CodaSharedTypes.swift).
import Combine
import CryptoKit
import Foundation

enum MusicProvider: String, Codable, CaseIterable, Identifiable {
    case netease, qq, kugou, qishui, bodian
    var id: String { rawValue }
    var supportsFavoriteChanges: Bool { supports(.favoriteChanges) }
    var supportsDownloads: Bool { supports(.downloads) }
    /// NetEase's playlistChanges covers track edits only; renaming is wired per platform.
    var supportsPlaylistRename: Bool { self != .netease && supports(.playlistChanges) }
    var name: String {
        switch self {
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗音乐"
        case .qishui: return "汽水音乐"
        case .bodian: return "波点音乐"
        }
    }
}

/// Readable by networking code without depending on the UI's executor.
final class MusicProviderContext: @unchecked Sendable {
    static let shared = MusicProviderContext()
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var provider: MusicProvider
    init(provider: MusicProvider? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.provider = provider ?? MusicProvider(rawValue: defaults.string(forKey: "music.provider") ?? "") ?? .netease
    }
    private var revision = UUID()
    var current: MusicProvider { lock.withLock { provider } }
    var authenticationKey: String? {
        "\(current.rawValue):\(ticket):\(current == .netease ? MusicClient.shared.authenticationFingerprint ?? "guest" : "platform")"
    }
    var ticket: UUID { lock.withLock { revision } }
    func activate(_ value: MusicProvider) {
        lock.withLock { provider = value; revision = UUID() }
        defaults.set(value.rawValue, forKey: "music.provider")
    }
    func requireNetease() throws {
        guard current == .netease else { throw MusicProviderError.unsupported }
    }
    func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard self.ticket == ticket else { throw CancellationError() }
    }
}

extension Data {
    /// Lowercase hex MD5. Bodian request signing depends on the exact
    /// lowercase form (verified against Coda's test vectors).
    func md5Hex() -> String { Insecure.MD5.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
