import SwiftUI
import Combine

/// Phase 3 (0.2.0): the title / artist / actions row — moved out of
/// `NowPlayingView.swift` (`trackMetaView` became
/// `NowPlayingTrackMetaView`). No behavior change. The hardcoded 17pt
/// semibold title / 15pt artist now read `Theme.Typography.trackTitle` /
/// `.secondary` — same values on iOS; on macOS the title goes 17pt to the
/// token's 13pt and the artist 15pt to 12pt (see phase-3-report).
/// Title + artist, left-aligned under the cover at the cover's width —
/// the approved player layout. `width` is the artwork width at the call
/// site (400 when there is no artwork on screen). On iOS the like button
/// and the "..." menu sit at the title row's trailing edge (the approved
/// screenshot), so the transport row below keeps shuffle / prev / play /
/// next / AirPlay / repeat; macOS keeps the like in the transport row
/// (no "..." menu precedent there — EQ lives in Settings).
struct NowPlayingTrackMetaView: View {
    var width: CGFloat? = nil
    var onOpenDestination: (Destination) -> Void
    var onOpenSoundEffects: () -> Void

    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    Text(player.currentTrack?.name ?? "")
                        .font(Theme.Typography.trackTitle)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                    NowPlayingQualityBadge()
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: Theme.Typography.secondary,
                        color: .white.opacity(0.8),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            // The title block fades as one unit on a track change; the
            // trailing buttons stay put, so a menu open across the change
            // is not torn down with them.
            .id(player.currentTrack?.id)
            .transition(.opacity)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
            .frame(maxWidth: .infinity, alignment: .leading)

            #if os(iOS)
            if let track = player.currentTrack {
                HStack(spacing: Theme.Spacing.tight) {
                    TrackFavoriteButton(track: track)
                    TrackMoreMenu(track: track, onOpenSoundEffects: onOpenSoundEffects)
                }
            }
            #endif
        }
        .frame(width: width ?? 400, alignment: .leading)
    }
}

/// The served-quality badge for the full player: the tier the probe actually
/// measured on the served stream, never the tier that was asked for. Same
/// mapping as the mini player's bar (`AudioQuality(rawValue:)?.badge`):
/// 标准 / 较高 / 极高 / 无损 / 高解析. An unblock stream with no measured tier
/// shows "音源"; anything else shows nothing. A low tier is never labelled
/// Master — there is no Master tier to label it with: `AudioQuality` tops
/// out at `hires`, and an unknown level string simply shows nothing (or
/// "音源" for an unblock stream).
struct NowPlayingQualityBadge: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        if let level = player.servedQuality, let quality = AudioQuality(rawValue: level) {
            QualityTag(text: quality.badge)
        } else if player.unblockSource != nil {
            QualityTag(text: String(localized: "音源"))
        }
    }
}

/// The title row's heart, shared by the immersive header and the
/// classic/regular title row so the two never drift apart: 20pt medium
/// glyph, accent when liked, 44pt target.
struct TrackFavoriteButton: View {
    let track: Track

    @EnvironmentObject private var account: AccountStore

    var body: some View {
        let liked = account.isLiked(track.id)
        return Button {
            Task { await account.toggleLike(trackID: track.id) }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(liked ? Theme.accentText : .white.opacity(0.88))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(liked ? "取消收藏" : "收藏")
        .accessibilityIdentifier("immersiveFavoriteButton")
    }
}

/// The "..." menu shared by the immersive header and the classic/regular
/// title row: downloads, blacklist, comments, play-next, add-to-playlist,
/// sleep timer, sound effects, copy link. One menu, one behaviour — the
/// entries are exactly the ones the header had.
struct TrackMoreMenu: View {
    let track: Track
    let onOpenSoundEffects: () -> Void

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?

    var body: some View {
        Menu {
            TrackDownloadActions(track: track, showsIcons: true)
            TrackBlacklistMenu(track: track, showsIcons: true)
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrack = track
            }
            Divider()
            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Divider()

            #if os(iOS)
            SleepTimerMenu(player: player)

            Divider()
            #endif

            Button {
                onOpenSoundEffects()
            } label: {
                Label("音效", systemImage: "waveform")
            }

            // Audio visualizer (Phase 4, 0.2.0): mode + on/off, in the
            // same "..." menu the EQ button moved into. No new button on
            // the player face.
            Menu {
                Picker("模式", selection: $settings.visualizerMode) {
                    ForEach(VisualizerMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Toggle("显示可视化", isOn: $settings.visualizerEnabled)
            } label: {
                Label("可视化", systemImage: "waveform.circle")
            }

            Divider()

            // The copied link is a NetEase song page: platform
            // tracks carry stable negative ids, for which that
            // URL is a dead link, so the entry only appears for
            // NetEase ids.
            if track.id > 0 {
                Button {
                    Platform.copyToPasteboard(
                        string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                    )
                    ToastCenter.shared.show(String(localized: "链接已复制"))
                } label: {
                    Label("复制链接", systemImage: "link")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .sheet(isPresented: $showAddToPlaylist) {
            AddToPlaylistSheet(track: track)
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }
}

#if os(iOS)
struct CompactTrackHeader: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let showsExpandedArtwork: Bool
    let onOpenDestination: (Destination) -> Void
    /// Tap handler for the compact cover (used to collapse lyrics back to
    /// artwork). The real image floats above this placeholder with hit-testing
    /// disabled, so taps land here.
    var onTapArtwork: (() -> Void)? = nil
    /// Opens the sound-effects sheet (equalizer). The button used to sit in
    /// the player chrome; the reference design keeps it in the "..." menu instead.
    let onOpenSoundEffects: () -> Void

    var body: some View {
        HStack(spacing: ImmersiveArtworkTransition.compactHeaderSpacing) {
            Color.clear
                .frame(
                    width: ImmersiveArtworkTransition.compactArtworkDimension,
                    height: ImmersiveArtworkTransition.compactArtworkDimension
                )
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.compact: $0] }
                .contentShape(Rectangle())
                .onTapGesture { onTapArtwork?() }

            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(Theme.Typography.trackTitle)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                    NowPlayingQualityBadge()
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: Theme.Typography.secondary,
                        color: .white.opacity(0.8),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(
                x: showsExpandedArtwork
                    ? ImmersiveArtworkTransition.expandedMetadataOffset
                    : 0
            )
            // The title block fades as one unit on a track change, like the
            // classic title row; the trailing buttons stay put.
            .id(player.currentTrack?.id)
            .transition(.opacity)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("immersiveTrackMetadata")

            if let track = player.currentTrack {
                HStack(spacing: 0) {
                    TrackFavoriteButton(track: track)

                    TrackMoreMenu(track: track, onOpenSoundEffects: onOpenSoundEffects)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct MinimalTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?
    @State private var airPlayRequest = 0
    let onOpenDestination: (Destination) -> Void
    let onOpenSoundEffects: () -> Void
    var metadataOnly = false
    var actionsOnly = false

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, Theme.Spacing.group)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        moreMenu(for: track)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        favoriteButton(for: track)
                        moreMenu(for: track)
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: Theme.Spacing.tight) {
            HStack(spacing: 6) {
                Text(player.currentTrack?.name ?? "")
                    .font(Theme.Typography.trackTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
                NowPlayingQualityBadge()
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: Theme.Typography.secondary,
                    color: .white.opacity(0.8),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        // The title block fades as one unit on a track change, like the
        // other title rows.
        .id(player.currentTrack?.id)
        .transition(.opacity)
        .animation(reduceMotion ? nil : AppAnimation.quick, value: player.currentTrack?.id)
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    private func favoriteButton(for track: Track) -> some View {
        let liked = account.isLiked(track.id)
        return Button {
            Task { await account.toggleLike(trackID: track.id) }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(liked ? Theme.accentText : .white.opacity(0.88))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(liked ? "取消收藏" : "收藏")
        .accessibilityIdentifier("immersiveFavoriteButton")
    }

    private func moreMenu(for track: Track) -> some View {
        Menu {
            TrackDownloadActions(track: track, showsIcons: true)
            TrackBlacklistMenu(track: track, showsIcons: true)
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrack = track
            }
            Divider()
            Button {
                airPlayRequest += 1
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }

            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }

            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Divider()

            #if os(iOS)
            SleepTimerMenu(player: player)

            Divider()
            #endif

            Button {
                onOpenSoundEffects()
            } label: {
                Label("音效", systemImage: "waveform")
            }

            Divider()

            // Same gate as the compact header's menu: the copied link is a
            // NetEase song page, dead for platform tracks' negative ids.
            if track.id > 0 {
                Button {
                    Platform.copyToPasteboard(
                        string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                    )
                    ToastCenter.shared.show(String(localized: "链接已复制"))
                } label: {
                    Label("复制链接", systemImage: "link")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }
}

#endif
