// Qishui home: listening modes + charts + radios. HAo adaptation of Coda's
// QishuiHomeView (upstream 0.1.3): no PanelResource (plain @State + Task),
// no ListeningModeGrid/Tile/Icons (simple tiles with SF Symbols), no
// pending-scene tracking in PlayerService (local selected state only).
import SwiftUI

struct QishuiHomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @StateObject private var charts = HomeViewModel.qishui
    @StateObject private var discovery = HomeDiscoveryModel.shared
    @State private var scenes: [QishuiListeningScene] = []
    @State private var scenesFailed = false
    @State private var selectedMode: String?
    @State private var showingLogin = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                listeningModes

                if !charts.toplists.isEmpty {
                    HomeToplistsSection(model: charts)
                }

                HomeDiscoverySections(model: discovery, provider: .qishui, isLoggedIn: account.isLoggedIn,
                                      onLogin: { showingLogin = true },
                                      playPlaylist: { playPlaylist($0) })
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.pageTopPadding)
            .padding(.bottom, Theme.Layout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("推荐")
        .task(id: account.sessionRevision) {
            await charts.load(loggedIn: account.isLoggedIn)
            await discovery.load(loggedIn: account.isLoggedIn)
            await loadScenes()
        }
        .sheet(isPresented: $showingLogin) {
            PlatformLoginSheet(provider: .qishui)
        }
    }

    /// Listening modes are personal feeds; the server rejects them without a session.
    private var listeningModes: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SectionHeader(title: "听歌模式")
                .padding(.horizontal, Theme.Layout.contentInset)
            if !account.isLoggedIn || scenesFailed {
                HStack(spacing: 8) {
                    Text(account.isLoggedIn ? "听歌模式暂时不可用" : "听歌模式会根据你的口味连续推荐，需登录后使用")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    if !account.isLoggedIn {
                        Button("登录") { showingLogin = true }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .buttonStyle(.borderless)
                    } else {
                        Button("重试") { Task { await loadScenes() } }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                sceneGrid
            }
        }
    }

    private var sceneGrid: some View {
        let items = scenes.isEmpty ? QishuiListeningScene.preferences : scenes
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(items) { scene in
                    Button {
                        selectedMode = scene.mode
                        player.playQishuiScene(scene)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: icon(for: scene.mode))
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(selectedMode == scene.mode ? Theme.accent : .primary)
                            Text(scene.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .frame(width: 104, height: 76, alignment: .leading)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(.quaternary.opacity(selectedMode == scene.mode ? 0.9 : 0.5)))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(selectedMode == scene.mode ? Theme.accent.opacity(0.6) : .clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }

    private func icon(for mode: String) -> String {
        switch mode {
        case "familiar": return "heart.fill"
        case "fresh": return "sparkles"
        default: return "waveform"
        }
    }

    private func loadScenes() async {
        guard account.isLoggedIn else { return }
        do {
            scenes = try await QishuiMusicAPI.shared.listeningScenes()
            scenesFailed = false
        } catch {
            scenesFailed = true
        }
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await PlatformMusicAPI.shared.playlistDetail(id: id) else { return }
            let tracks = detail.playlist.tracks
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}
