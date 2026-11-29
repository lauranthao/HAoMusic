import SwiftUI

/// Search history: the user's own submitted queries, most-recent-first,
/// kept on device (UserDefaults, cap 10). Nothing leaves the device.
@MainActor
final class SearchHistory: ObservableObject {
    static let shared = SearchHistory()
    private static let storageKey = "search.history"
    private static let limit = 10

    @Published private(set) var records: [String] = []

    private init() {
        records = UserDefaults.standard.stringArray(forKey: Self.storageKey) ?? []
    }

    func record(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        records.removeAll { $0 == trimmed }
        records.insert(trimmed, at: 0)
        if records.count > Self.limit { records = Array(records.prefix(Self.limit)) }
        UserDefaults.standard.set(records, forKey: Self.storageKey)
    }

    func clear() {
        records = []
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }
}

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    var query: String
    @Published var tab: Tab = .all
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    @Published var loadedTabs: Set<Tab> = []
    @Published private var loadingTabs: Set<Tab> = []
    /// Bumped on every query change so responses to an older query are dropped.
    private var generation = 0

    var isLoading: Bool { !loadingTabs.isEmpty }

    init(query: String) {
        self.query = query
        // A query this page was opened with (macOS toolbar submit) is a
        // submitted search too.
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            SearchHistory.shared.record(query)
        }
    }

    /// A submitted search: record it, then run it like setQuery + load.
    func submit(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        SearchHistory.shared.record(trimmed)
        setQuery(trimmed)
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        generation &+= 1
        loadedTabs.removeAll()
        loadingTabs.removeAll()
        songs = []
        artists = []
        albums = []
        playlists = []
    }

    /// 当前平台支不支持这个 tab（SearchViewModel.supports）。
    static func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    /// 当前平台不支持的搜索类型直接返回空结果，绝不回落到别的平台。
    /// MusicAPI.search 已按当前平台分发（网易 / QQ / 酷狗 / 汽水 / 波点）。
    private func searchSupported(_ keyword: String, _ type: MusicAPI.SearchType, _ limit: Int, _ offset: Int) async throws -> MusicAPI.SearchResult {
        let feature: MusicServiceFeature
        switch type { case .songs: feature = .searchSongs; case .artists: feature = .searchArtists; case .albums: feature = .searchAlbums; case .playlists: feature = .searchPlaylists }
        guard MusicProviderContext.shared.current.supports(feature) else {
            return .init(songs: nil, albums: nil, artists: nil, playlists: nil, songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
        }
        return try await MusicAPI.search(keyword, type: type, limit: limit, offset: offset)
    }

    /// 非网易的单平台搜索加 5 秒封顶：一个慢源不许拖住界面（原 QQ
    /// 搜索的做法）。网易保持原有行为，不加封顶。
    private func cappedSearch(_ keyword: String, _ type: MusicAPI.SearchType, _ limit: Int, _ offset: Int) async -> MusicAPI.SearchResult? {
        guard MusicProviderContext.shared.current != .netease else {
            return try? await searchSupported(keyword, type, limit, offset)
        }
        let work = Task { try? await self.searchSupported(keyword, type, limit, offset) }
        let first = await withTaskGroup(of: MusicAPI.SearchResult?.self) { group in
            group.addTask { await work.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if first == nil { work.cancel() }
        return first
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !loadedTabs.contains(tab) else { return }
        let requestGeneration = generation
        loadedTabs.insert(tab)
        loadingTabs.insert(tab)
        defer {
            if generation == requestGeneration { loadingTabs.remove(tab) }
        }

        // A failed request leaves the tab unloaded so submitting again retries
        // instead of keeping an empty result for this query.
        switch tab {
        case .all:
            async let songsTask = cappedSearch(trimmed, .songs, 12, 0)
            async let artistsTask = cappedSearch(trimmed, .artists, 10, 0)
            async let albumsTask = cappedSearch(trimmed, .albums, 10, 0)
            async let playlistsTask = cappedSearch(trimmed, .playlists, 10, 0)
            let (songResult, artistResult, albumResult, playlistResult) =
                await (songsTask, artistsTask, albumsTask, playlistsTask)
            guard generation == requestGeneration else { return }
            songs = songResult?.songs ?? []
            artists = artistResult?.artists ?? []
            albums = albumResult?.albums ?? []
            playlists = playlistResult?.playlists ?? []
            if songResult == nil || artistResult == nil || albumResult == nil || playlistResult == nil {
                loadedTabs.remove(tab)
            }
        case .songs:
            let result = await cappedSearch(trimmed, .songs, 100, 0)
            guard generation == requestGeneration else { return }
            if let result { songs = result.songs ?? [] } else { loadedTabs.remove(tab) }
        case .artists:
            let result = await cappedSearch(trimmed, .artists, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { artists = result.artists ?? [] } else { loadedTabs.remove(tab) }
        case .albums:
            let result = await cappedSearch(trimmed, .albums, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { albums = result.albums ?? [] } else { loadedTabs.remove(tab) }
        case .playlists:
            let result = await cappedSearch(trimmed, .playlists, 50, 0)
            guard generation == requestGeneration else { return }
            if let result { playlists = result.playlists ?? [] } else { loadedTabs.remove(tab) }
        }
    }
}

struct SearchView: View {
    @StateObject private var model: SearchViewModel
    @StateObject private var history = SearchHistory.shared
    @State private var searchText: String = ""

    init(query: String) {
        _model = StateObject(wrappedValue: SearchViewModel(query: query))
        _searchText = State(initialValue: query)
    }

    /// Run a search from a chip (history or hot word): show it in the field,
    /// record it, and load.
    private func runSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchText = trimmed
        model.submit(trimmed)
        Task { await model.load(tab: model.tab) }
    }

    var body: some View {
        searchContent
        #if os(iOS)
        // iPad enters SearchView from the sidebar, where the desktop window
        // toolbar search field is unavailable. On macOS, MainWindow owns the
        // only search field and navigates here with its submitted query.
        // Keep the field pinned under the title. The default drawer collapses
        // until the page scrolls, and the empty search page has nothing to
        // scroll, so the field stayed hidden on the iPhone Search tab.
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索歌曲、歌手、专辑、歌单"
        )
        .onSubmit(of: .search) {
            model.submit(searchText)
            Task { await model.load(tab: model.tab) }
        }
        .onChange(of: searchText) { newValue in
            // Debounce-then-clear: the old results stay visible while the
            // user is still typing, and are cleared only when the debounced
            // load actually starts (setQuery clears them).
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if searchText == newValue {
                    model.setQuery(newValue)
                    await model.load(tab: model.tab)
                }
            }
        }
        #endif
        .navigationTitle("搜索")
        .task(id: model.tab) {
            await model.load(tab: model.tab)
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        #if os(macOS)
        if model.tab == .songs, !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            TrackListScrollView(trackIDs: model.songs.map(\.id)) {
                VStack(spacing: Theme.Layout.sectionSpacing) {
                    tabPicker
                    if model.isLoading && currentEmpty {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                    } else if model.songs.isEmpty {
                        EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                            .frame(minHeight: 300)
                    }
                }
            } rows: { layout in
                TrackListView(tracks: model.songs, layout: layout)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            } footer: {
                PlayerClearanceSpacer()
            }
        } else {
            mixedResults.clipped()
        }
        #else
        mixedResults
        #endif
    }

    private var mixedResults: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    tabPicker

                    if model.isLoading && currentEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 300)
                    } else {
                        tabContent
                    }
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
        }
    }

    private var tabPicker: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases.filter { SearchViewModel.supports($0, provider: MusicProviderContext.shared.current) }) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Layout.pageTopPadding)
    }

    private var emptySearchPrompt: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.group) {
            if !history.records.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    HStack {
                        SectionHeader(title: "搜索记录")
                        Button("清除") { history.clear() }
                            .font(Theme.Typography.secondary)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Spacing.small) {
                            Spacer().frame(width: Theme.Layout.contentInset - 8)
                            ForEach(history.records, id: \.self) { record in
                                Button { runSearch(record) } label: { Text(record) }
                                    .buttonStyle(.chip(isSelected: false))
                            }
                            Spacer().frame(width: Theme.Layout.contentInset - 8)
                        }
                        .padding(.vertical, Theme.Spacing.micro)
                    }
                    .shelfEdgeClip()
                }
            } else {
                // Bare empty state: no slogan, no hint. The search field
                // above is the affordance; recents appear here once they exist.
                EmptyStateView(icon: "magnifyingglass", title: "搜索")
                    .frame(minHeight: 300)
                    .padding(.horizontal, Theme.Layout.emptyStateInset)
            }
        }
        .padding(.top, Theme.Layout.pageTopPadding)
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all: return model.songs.isEmpty && model.artists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
                    SectionHeader(title: "单曲") {
                        model.tab = .songs
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: Array(model.songs.prefix(6)))
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { model.tab = .artists }, rowHeight: Theme.Layout.artistShelfHeight) {
                    artistCards(model.artists.prefix(8))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { model.tab = .albums }, rowHeight: Theme.Layout.coverShelfHeight) {
                    albumCards(model.albums.prefix(8))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { model.tab = .playlists }, rowHeight: Theme.Layout.coverShelfHeight) {
                    playlistCards(model.playlists.prefix(8))
                }
            }
            if currentEmpty, !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            TrackListView(tracks: model.songs)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        case .artists:
            CardGrid {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            CardGrid {
                playlistCards(model.playlists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistCards(_ items: some Collection<ArtistSummary>) -> some View {
        ForEach(Array(items)) { artist in
            // Value-based link on the shared route: pushed pages get
            // the back row and navigation-path lifecycle handling.
            NavigationLink(value: Destination.artist(artist.id)) {
                VStack(spacing: 10) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                    Text(artist.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func albumCards(_ items: some Collection<AlbumSummary>) -> some View {
        ForEach(Array(items)) { album in
            NavigationLink(value: Destination.album(album.id)) {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func playlistCards(_ items: some Collection<PlaylistSummary>) -> some View {
        ForEach(Array(items)) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    playCount: playlist.playCount
                )
            }
            .buttonStyle(.plain)
        }
    }
}
