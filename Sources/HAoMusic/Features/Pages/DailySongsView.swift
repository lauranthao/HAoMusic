import SwiftUI

struct DailySongsView: View {
    @State private var tracks: [Track] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// The platform the visible tracks belong to, so a switch reloads them.
    @State private var loadedProvider: MusicProvider?

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let displayed = isLoading || errorMessage != nil ? [] : tracks
        TrackListScrollView(trackIDs: displayed.map(\.id)) {
            VStack(alignment: .leading, spacing: 20) {
                header
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, 16)
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(minHeight: 300)
                } else if tracks.isEmpty {
                    EmptyStateView(icon: "calendar.badge.clock", title: "暂无每日推荐",
                                   subtitle: account.provider == .netease ? "多听几首歌培养口味，每天 6:00 更新" : "每天更新")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            TrackListView(
                tracks: displayed,
                source: .daily,
                context: .daily,
                recommendationContext: .daily,
                onRecommendationReplaced: { rejected, replacement in
                    tracks.replaceRecommendation(rejected, with: replacement)
                },
                layout: layout
            )
            .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
        }
        .navigationTitle("每日推荐")
        .detailArtworkBackground(tracks.first?.album.picUrl)
        .task(id: account.provider) {
            if tracks.isEmpty || loadedProvider != account.provider {
                loadedProvider = account.provider
                await load()
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        #if os(iOS)
        plainHeader
        #else
        // The banner is built from the first track's cover: with no tracks
        // it would be a grey placeholder block above the empty state.
        if tracks.isEmpty {
            plainHeader
        } else {
            bannerHeader
        }
        #endif
    }

    /// On a phone the banner art took a third of the screen before the first
    /// song; the page keeps its date, title and 播放全部 without it.
    private var plainHeader: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 13, weight: .semibold))
                    Text(dateString)
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.secondary)
                Text("根据你的音乐口味 · 每天 6:00 更新")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            playAllButton
        }
    }

    private var bannerHeader: some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: tracks.first?.album.picUrl?.resizedImageURL(1024))
                .frame(height: 220)
                .frame(maxWidth: .infinity)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar")
                            .font(.system(size: 26, weight: .medium))
                        Text(dateString)
                            .font(.system(size: 14, weight: .medium))
                            .opacity(0.85)
                    }
                    Text("根据你的音乐口味 · 每天 6:00 更新")
                        .font(.system(size: 12))
                        .opacity(0.7)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)

                Spacer()

                playAllButton
            }
            .padding(20)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    /// Same play capsule as the detail pages (PlaylistPrimaryActions):
    /// white/black capsule, 56pt, 15pt semibold — the red-gradient
    /// capsule was a second "play" style for the same action.
    private var playAllButton: some View {
        Button {
            player.play(tracks: tracks, source: .daily, context: .daily)
        } label: {
            Label("播放全部", systemImage: "play.fill")
                .font(.system(size: 15, weight: .semibold))
                .frame(minWidth: 116)
                .frame(height: 56)
                .foregroundStyle(colorScheme == .dark ? .black : .white)
                .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(tracks.isEmpty)
    }

    private var dateString: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt.string(from: .now)
    }

    private func load() async {
        guard account.isLoggedIn else {
            isLoading = false
            errorMessage = String(localized: "登录后才能查看每日推荐")
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            if account.provider == .netease {
                tracks = try await MusicAPI.dailyRecommendSongs()
            } else {
                tracks = try await PlatformMusicAPI.shared.dailySongs()
            }
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }
}
