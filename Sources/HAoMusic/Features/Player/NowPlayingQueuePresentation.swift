import SwiftUI
import Combine

/// Phase 3 (0.2.0): the embedded in-player queue — moved verbatim out of
/// `NowPlayingView.swift` (`CompactQueueContent` / `CompactQueueRow`).
/// No behavior change.
/// `IOSPlaybackQueueView` was checked and NOT reused: it is the queue
/// SHEET (NavigationStack); the embedded queue is a different
/// presentation and stays as-is.
#if os(iOS)
struct CompactQueueContent: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(spacing: Theme.Spacing.small) {
                modeButton(
                    icon: "arrow.right",
                    label: "顺序播放",
                    isActive: !player.shuffleEnabled && player.repeatMode == .off,
                    action: enableSequentialPlayback
                )
                modeButton(
                    icon: "shuffle",
                    label: player.shuffleEnabled ? "关闭随机播放" : "随机播放",
                    isActive: player.shuffleEnabled,
                    action: player.toggleShuffle
                )
                modeButton(
                    icon: "repeat",
                    label: "列表循环",
                    isActive: player.repeatMode == .all
                ) {
                    player.repeatMode = player.repeatMode == .all ? .off : .all
                }
                modeButton(
                    icon: "repeat.1",
                    label: "单曲循环",
                    isActive: player.repeatMode == .one
                ) {
                    player.repeatMode = player.repeatMode == .one ? .off : .one
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text("继续播放")
                    .font(Theme.Typography.sectionTitle)
                    .foregroundStyle(.white)
                Spacer()
                Text("\(player.upcomingTracks.count) 首")
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }

            if player.upcomingTracks.isEmpty {
                VStack(spacing: Theme.Spacing.small) {
                    PlaybackHandoffList()
                    Image(systemName: "list.bullet")
                        .font(.system(size: 28, weight: .light))
                }
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: Theme.Spacing.micro) {
                        PlaybackHandoffList()
                            .padding(.bottom, Theme.Spacing.tight)
                        ForEach(
                            Array(player.upcomingTracks.prefix(100).enumerated()),
                            id: \.offset
                        ) { index, track in
                            CompactQueueRow(track: track, upcomingIndex: index)
                        }
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.85),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
        .padding(.top, Theme.Spacing.small)
    }

    private func modeButton(
        icon: String,
        label: LocalizedStringKey,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(isActive ? Color.black.opacity(0.8) : .white.opacity(0.8))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isActive ? AnyShapeStyle(.white.opacity(0.66)) : AnyShapeStyle(.white.opacity(0.1)),
                    in: Capsule()
                )
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func enableSequentialPlayback() {
        if player.shuffleEnabled {
            player.toggleShuffle()
        }
        player.repeatMode = .off
    }
}

struct CompactQueueRow: View {
    let track: Track
    let upcomingIndex: Int

    @EnvironmentObject private var player: PlayerService

    var body: some View {
        Button {
            player.jumpToUpcoming(at: upcomingIndex, matching: track.id)
        } label: {
            HStack(spacing: Theme.Spacing.control) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(120), animated: false)
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))

                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(track.name)
                        .font(Theme.Typography.trackTitle)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                    if !track.artistNames.isEmpty {
                        Text(track.artistNames)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: Theme.Spacing.tight)

                Text(Formatters.duration(track.duration))
                    .font(Theme.Typography.badge.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.vertical, Theme.Spacing.tight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(track.artistNames.isEmpty ? track.name : "\(track.name)，\(track.artistNames)")
    }
}

#endif
