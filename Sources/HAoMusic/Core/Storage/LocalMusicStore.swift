import AVFoundation
import Combine
import Foundation

/// One imported local audio file: the index record stored in `index.json`.
struct LocalMusicEntry: Codable, Hashable, Identifiable {
    var id: Int               // Sequential negative id: -1, -2, ...
    var fileName: String      // Actual file name under Documents/LocalMusic
    var fileSize: Int         // Dedup key together with fileName; 0 means unknown
    var title: String         // Tag title, file name fallback when unread
    var artist: String        // Empty when unread
    var album: String         // Empty when unread
    var durationMS: Int       // 0 means not read yet
    var dateAdded: Date

    var track: Track {
        Track(localID: id, name: title, artist: artist, album: album, durationMS: durationMS)
    }

    var displayArtist: String { artist.isEmpty ? "未知歌手" : artist }
    var displayAlbum: String { album.isEmpty ? "未知专辑" : album }
}

/// Result of one `importFiles` call. Failures always name the file and the
/// real reason (extension, or the underlying error text).
struct ImportResult {
    var imported: Int = 0
    var duplicates: Int = 0
    var unsupported: [String] = []
    var unreadable: [String] = []
}

/// One recent-play record for a local track, kept in `recent.json`.
private struct RecentPlayRecord: Codable {
    var trackID: Int
    var lastPlayedAt: Date
}

/// Duration and tags read from one audio file.
private struct FileMetadata {
    var title: String?
    var artist: String?
    var album: String?
    var durationMS: Int
}

private enum LocalMusicImportOutcome {
    case imported
    case duplicate
    case unsupported(String)
    case unreadable(String)
}

/// Local music library: audio files in Documents/LocalMusic, indexed by
/// `index.json` next to them. Import only copies files in; duration and
/// tags are filled in afterwards in the background, never blocking import.
@MainActor
final class LocalMusicStore: ObservableObject {
    static let shared = LocalMusicStore()

    static let supportedExtensions: Set<String> = [
        "mp3", "m4a", "aac", "m4b", "mp4", "flac",
        "wav", "aiff", "aif", "aifc", "caf", "amr",
    ]

    private static let copyTimeoutSeconds: UInt64 = 180
    private static let downloadWaitSeconds = 90
    private static let metadataTimeoutSeconds: UInt64 = 10
    private static let recentLimit = 100

    nonisolated static var localMusicDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("LocalMusic", isDirectory: true)
    }

    @Published private(set) var entries: [LocalMusicEntry] = []
    @Published private(set) var importProgress: (done: Int, total: Int)?

    private var recentRecords: [RecentPlayRecord] = []

    private var directory: URL { Self.localMusicDirectory }
    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var recentURL: URL { directory.appendingPathComponent("recent.json") }

    init() {
        try? FileManager.default.createDirectory(
            at: Self.localMusicDirectory, withIntermediateDirectories: true)
        loadIndex()
        loadRecent()
        Task { await self.fillMissingMetadata() }
    }

    // MARK: - Derived library

    /// All local tracks, newest added first.
    var tracks: [Track] { entries.map(\.track) }

    /// Grouped by album; empty album goes under "未知专辑". Within a group
    /// newest first; groups ordered by their newest track, newest first.
    var albums: [(name: String, tracks: [Track])] {
        grouped(by: { $0.displayAlbum })
    }

    /// Grouped by artist; empty artist goes under "未知歌手". Same ordering
    /// as `albums`.
    var artists: [(name: String, tracks: [Track])] {
        grouped(by: { $0.displayArtist })
    }

    /// Local tracks by last played time, newest first.
    var recentlyPlayed: [Track] {
        recentRecords
            .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
            .compactMap { record in entries.first(where: { $0.id == record.trackID })?.track }
    }

    func isLocal(_ id: Int) -> Bool {
        entries.contains(where: { $0.id == id })
    }

    func fileURL(for id: Int) -> URL? {
        guard let entry = entries.first(where: { $0.id == id }) else { return nil }
        let url = directory.appendingPathComponent(entry.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Import

    /// Copies each file into the library. Files appear in the list
    /// immediately under their file name; duration and tags are filled in
    /// afterwards by `fillMetadata`.
    func importFiles(_ urls: [URL]) async -> ImportResult {
        var result = ImportResult()
        importProgress = (done: 0, total: urls.count)
        defer { importProgress = nil }
        for url in urls {
            switch await importOne(url) {
            case .imported: result.imported += 1
            case .duplicate: result.duplicates += 1
            case .unsupported(let reason): result.unsupported.append(reason)
            case .unreadable(let reason): result.unreadable.append(reason)
            }
            importProgress = (
                done: result.imported + result.duplicates
                    + result.unsupported.count + result.unreadable.count,
                total: urls.count
            )
        }
        return result
    }

    private func importOne(_ url: URL) async -> LocalMusicImportOutcome {
        let rawName = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let ext = url.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            let shown = ext.isEmpty ? "无扩展名" : ".\(ext)"
            return .unsupported("\(rawName)：不支持的扩展名 \(shown)")
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if scoped {
            await Self.waitForUbiquitousDownloadIfNeeded(url)
        }

        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size != 0, entries.contains(where: { $0.fileName == rawName && $0.fileSize == size }) {
            return .duplicate
        }

        let destName = uniqueFileName(rawName)
        let dest = directory.appendingPathComponent(destName)
        do {
            try await Self.copyWithTimeout(from: url, to: dest)
        } catch {
            return .unreadable("\(rawName)：\(error.localizedDescription)")
        }

        let destSize = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? size
        let entry = LocalMusicEntry(
            id: nextID(from: entries),
            fileName: destName,
            fileSize: destSize,
            title: dest.deletingPathExtension().lastPathComponent,
            artist: "",
            album: "",
            durationMS: 0,
            dateAdded: Date()
        )
        entries.append(entry)
        entries.sort { $0.dateAdded > $1.dateAdded }
        saveIndex()
        Task { await self.fillMetadata(for: entry.id) }
        return .imported
    }

    // MARK: - Delete / recent plays

    /// Deletes files, index entries, and any recent-play records for the
    /// ids. A track already playing keeps playing on its open handle; the
    /// next track resolves past the deleted id.
    func delete(ids: Set<Int>) {
        for id in ids {
            if let entry = entries.first(where: { $0.id == id }) {
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(entry.fileName))
            }
        }
        entries.removeAll { ids.contains($0.id) }
        recentRecords.removeAll { ids.contains($0.trackID) }
        saveIndex()
        saveRecent()
    }

    /// Records a local track as just played. Kept to 100 entries, newest
    /// first, in `recent.json` next to `index.json`.
    func recordPlayed(_ id: Int) {
        guard entries.contains(where: { $0.id == id }) else { return }
        recentRecords.removeAll { $0.trackID == id }
        recentRecords.insert(RecentPlayRecord(trackID: id, lastPlayedAt: Date()), at: 0)
        if recentRecords.count > Self.recentLimit {
            recentRecords = Array(recentRecords.prefix(Self.recentLimit))
        }
        saveRecent()
    }

    // MARK: - Index + reconcile

    private func loadIndex() {
        var loaded: [LocalMusicEntry] = []
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([LocalMusicEntry].self, from: data) {
            loaded = decoded
        }
        // Drop entries whose file is gone.
        loaded = loaded.filter {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.fileName).path)
        }
        // Adopt supported files that have no index entry (e.g. dropped in
        // via the Files app); dateAdded falls back to the file creation date.
        let known = Set(loaded.map(\.fileName))
        if let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in files
            where Self.supportedExtensions.contains(url.pathExtension.lowercased())
                && !known.contains(url.lastPathComponent) {
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
                loaded.append(LocalMusicEntry(
                    id: nextID(from: loaded),
                    fileName: url.lastPathComponent,
                    fileSize: values?.fileSize ?? 0,
                    title: url.deletingPathExtension().lastPathComponent,
                    artist: "",
                    album: "",
                    durationMS: 0,
                    dateAdded: values?.creationDate ?? Date()
                ))
            }
        }
        entries = loaded.sorted { $0.dateAdded > $1.dateAdded }
        saveIndex()
    }

    private func saveIndex() {
        try? JSONEncoder().encode(entries).write(to: indexURL, options: .atomic)
    }

    private func loadRecent() {
        guard let data = try? Data(contentsOf: recentURL),
              let decoded = try? JSONDecoder().decode([RecentPlayRecord].self, from: data) else {
            return
        }
        recentRecords = Array(
            decoded.sorted { $0.lastPlayedAt > $1.lastPlayedAt }.prefix(Self.recentLimit))
    }

    private func saveRecent() {
        try? JSONEncoder().encode(recentRecords).write(to: recentURL, options: .atomic)
    }

    // MARK: - Helpers

    private func nextID(from list: [LocalMusicEntry]) -> Int {
        (list.map(\.id).min() ?? 0) - 1
    }

    private func uniqueFileName(_ name: String) -> String {
        var candidate = name
        var n = 2
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    /// Groups entries by key. `entries` is already newest-first, so the
    /// first sighting of a group is its newest track and the group order
    /// below is already newest-track-first.
    private func grouped(by key: (LocalMusicEntry) -> String) -> [(name: String, tracks: [Track])] {
        var order: [String] = []
        var map: [String: [LocalMusicEntry]] = [:]
        for entry in entries {
            let name = key(entry)
            if map[name] == nil { order.append(name) }
            map[name, default: []].append(entry)
        }
        return order.map { name in (name: name, tracks: (map[name] ?? []).map(\.track)) }
    }

    // MARK: - Metadata (background fill)

    private func fillMissingMetadata() async {
        let ids = entries.filter { $0.durationMS == 0 }.map(\.id)
        for id in ids {
            await fillMetadata(for: id)
        }
    }

    /// Reads duration and tags for one entry in the background. Each file
    /// gets 10 seconds; a failure is left as-is, never retried, and never
    /// blocks import.
    private func fillMetadata(for id: Int) async {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        let url = directory.appendingPathComponent(entry.fileName)
        guard let meta = await Self.readMetadata(url: url) else { return }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        var updated = entries[index]
        var changed = false
        if let title = meta.title, !title.isEmpty, title != updated.title {
            updated.title = title
            changed = true
        }
        if let artist = meta.artist, artist != updated.artist {
            updated.artist = artist
            changed = true
        }
        if let album = meta.album, album != updated.album {
            updated.album = album
            changed = true
        }
        if meta.durationMS > 0, meta.durationMS != updated.durationMS {
            updated.durationMS = meta.durationMS
            changed = true
        }
        if changed {
            entries[index] = updated
            saveIndex()
        }
    }

    private nonisolated static func readMetadata(url: URL) async -> FileMetadata? {
        await withTaskGroup(of: FileMetadata?.self) { group in
            group.addTask { await Self.loadMetadata(url: url) }
            group.addTask {
                try? await Task.sleep(nanoseconds: metadataTimeoutSeconds * 1_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private nonisolated static func loadMetadata(url: URL) async -> FileMetadata? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              let items = try? await asset.load(.commonMetadata) else { return nil }
        func value(_ identifier: AVMetadataIdentifier) -> String? {
            let found = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier)
            guard let string = found.first?.stringValue, !string.isEmpty else { return nil }
            return string
        }
        let seconds = duration.seconds
        return FileMetadata(
            title: value(.commonIdentifierTitle),
            artist: value(.commonIdentifierArtist),
            album: value(.commonIdentifierAlbumName),
            durationMS: seconds.isFinite && seconds > 0 ? Int(seconds * 1000) : 0
        )
    }

    // MARK: - Copy

    /// Waits up to 90 seconds for an iCloud file to download, polling every
    /// 0.5 seconds. Only called for security-scoped source URLs.
    private nonisolated static func waitForUbiquitousDownloadIfNeeded(_ url: URL) async {
        let status = (try? url.resourceValues(
            forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus)
        guard let status, status != .current else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        for _ in 0 ..< (downloadWaitSeconds * 2) {
            let current = (try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus)
            if current == .current { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// Copies with a 180-second cap; on timeout the partial destination is
    /// removed.
    private nonisolated static func copyWithTimeout(from src: URL, to dest: URL) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try Self.copyFile(from: src, to: dest) }
            group.addTask {
                try await Task.sleep(nanoseconds: copyTimeoutSeconds * 1_000_000_000)
                throw LocalMusicCopyTimeout()
            }
            do {
                _ = try await group.next()
            } catch {
                group.cancelAll()
                try? FileManager.default.removeItem(at: dest)
                throw error
            }
            group.cancelAll()
        }
    }

    /// Direct copy first; on failure falls back to a coordinated streaming
    /// copy (256 KB buffer) so files from other providers still import.
    private nonisolated static func copyFile(from src: URL, to dest: URL) throws {
        do {
            try FileManager.default.copyItem(at: src, to: dest)
        } catch {
            try coordinatedCopy(from: src, to: dest)
        }
    }

    private nonisolated static func coordinatedCopy(from src: URL, to dest: URL) throws {
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: src, options: [], error: &coordinatorError
        ) { readURL in
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                guard let input = InputStream(url: readURL),
                      let output = OutputStream(url: dest, append: false) else {
                    throw LocalMusicCopyError.unableToOpenStream
                }
                input.open()
                defer { input.close() }
                output.open()
                defer { output.close() }
                var buffer = [UInt8](repeating: 0, count: 256 * 1024)
                while input.hasBytesAvailable {
                    let read = input.read(&buffer, maxLength: buffer.count)
                    if read < 0 {
                        throw input.streamError ?? LocalMusicCopyError.streamFailed
                    }
                    if read == 0 { break }
                    var written = 0
                    while written < read {
                        let count = buffer.withUnsafeBytes { raw in
                            output.write(
                                raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + written,
                                maxLength: read - written)
                        }
                        if count < 0 {
                            throw output.streamError ?? LocalMusicCopyError.streamFailed
                        }
                        written += count
                    }
                }
            } catch {
                copyError = error
            }
        }
        if let error = copyError { throw error }
        if let error = coordinatorError { throw error }
    }
}

private struct LocalMusicCopyTimeout: LocalizedError {
    var errorDescription: String? { "拷贝超时（180 秒）" }
}

private enum LocalMusicCopyError: LocalizedError {
    case unableToOpenStream
    case streamFailed

    var errorDescription: String? {
        switch self {
        case .unableToOpenStream: return "无法打开文件流"
        case .streamFailed: return "文件流读写失败"
        }
    }
}
