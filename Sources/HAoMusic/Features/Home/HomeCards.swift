import SwiftUI

// MARK: - Feature card

struct FeatureCard: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let icon: String
    var coverURL: URL?
    var showsDate = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let coverURL {
                CachedAsyncImage(url: coverURL)
                    .frame(width: 280, height: 160)
                LinearGradient(colors: [.black.opacity(0.1), .black.opacity(0.68)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                // No cover: the shared red accent gradient, no hue faces,
                // no white halo (the halo was the only light on the card).
                Theme.accentGradient
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                ZStack {
                    Image(systemName: icon)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white)
                    if showsDate {
                        Text("\(Calendar.current.component(.day, from: .now))")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(y: 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                // Subtitles were marketing copy ("根据你的口味生成" and
                // friends) — cut. Only factual text stays, so the card
                // carries icon + title; white on the red gradient under
                // the 0.68 black scrim is ~7:1.
                if let subtitle {
                    Text(subtitle)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
            }
            .padding(Theme.Spacing.component)
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        }
        .frame(width: 280, height: 160)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var titleLineLimit = 2
    /// Home shelves pass `Theme.Typography.homeCardTitle` (17pt); every
    /// other caller keeps the 17pt default.
    var titleFont: Font = Theme.Typography.cardTitle
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(Theme.Spacing.small)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(Theme.Spacing.small)
                    }
                }

            Text(title)
                .font(titleFont)
                .lineLimit(titleLineLimit)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Typography.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            }
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            CachedAsyncImage(url: coverURL)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL)
                .frame(width: size, height: size)
        }
    }
}

/// Skeleton for a song-row shelf (地区热门 / 喜欢的歌手推荐 / discovery
/// song slots): three rows of artwork + two text lines, the same shape as
/// the TrackListView rows that will replace it. Shared with
/// HomeDiscoverySections so every song shelf loads the same way.
struct SongRowsSkeleton: View {
    var rows = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: Theme.Spacing.control) {
                    SkeletonView(cornerRadius: Theme.Radius.small)
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 160, height: 12)
                        SkeletonView(cornerRadius: Theme.Radius.badge)
                            .frame(width: 110, height: 10)
                    }
                    Spacer()
                }
                .padding(.horizontal, Theme.Spacing.small)
                #if os(iOS)
                .frame(height: 68)
                #else
                .frame(height: 56)
                #endif
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset - Theme.Spacing.small)
    }
}

// MARK: - Featured row

/// Apple Music-style featured row: the Hero card plus the next featured
/// cards from the same platform's featured list, side by side in one
/// horizontal scroll — never a lone full-width card at the top of home.
///
/// The cards are the unchanged `FeaturedCard` (340pt, glass play button);
/// only the row is new. The caller passes the platform's own featured
/// lists — NetEase `recommendPlaylists`, QQ / Kugou the discovery
/// `.playlists` slot, Bodian the `.personalPlaylists` slot, Qishui the
/// `.radios` slot — so a platform with a single featured item still fills
/// the row from its own next items, and a platform with no featured list
/// renders nothing at all. An empty list renders nothing: never a
/// placeholder, never another platform's content.
struct FeaturedCardsRow: View {
    /// How many featured cards the row shows at most: the Hero plus the
    /// next five from the same platform's featured list.
    static let maxCards = 6
    /// Widest a featured card gets: the 0.50 width below would stretch
    /// the 340pt card past a useful shape on iPad / macOS columns.
    static let maxCardWidth: CGFloat = 480

    let playlists: [PlaylistSummary]
    let onPlay: (Int) -> Void
    let onOpen: (Int) -> Void

    /// Card width for a column of `availableWidth`: 50% of the content
    /// column (contentInset on each side), so the cards read as separate
    /// cards with a clear gap and the next card peeks in substantially —
    /// chen 2026-12-01: the old 86% hero left the next card a sliver and
    /// the row read as one continuous image; 62% (build 8) still read as
    /// jammed together on his phone, uglier than 86% — so the cards go
    /// smaller still, per his "把图标变小，这样不就行了". The floor
    /// drops to 160 with it: at 0.50 the old 200 floor would have kept
    /// every iPhone at 200pt and the change would barely show.
    static func cardWidth(availableWidth: CGFloat) -> CGFloat {
        let contentWidth = max(0, availableWidth - 2 * Theme.Layout.contentInset)
        return min(maxCardWidth, max(160, contentWidth * 0.50))
    }

    /// Row height: the 340pt card plus the shelf's 6pt breathing above
    /// and below, the same breathing every other shelf carries.
    static var rowHeight: CGFloat { FeaturedCard.cardHeight + 2 * Theme.Layout.shelfVerticalBreathing }

    /// Resting inset as a real item inside the stack, the `Shelf`
    /// slide-under trick: `SectionShelfScroll`'s `.padding(.horizontal)`
    /// on the stack produced no leading inset and no inter-card gap in
    /// build 3 (Appetize iOS 17.2, verified: cards overlapped by ~27pt,
    /// first title clipped, at every scroll position — while the same
    /// build's `Shelf` rows rendered their insets and gaps fine).
    /// Width plus the stack spacing equals the resting inset.
    static var edgeInset: some View {
        Color.clear.frame(width: max(0, Theme.Layout.contentInset - Theme.Spacing.section), height: 1)
    }

    var body: some View {
        if !playlists.isEmpty {
            // No GeometryReader: builds 3–7 proved the row's horizontal
            // layout does not respond to its stack/spacing code while a
            // GeometryReader wraps the ScrollView (SectionShelfScroll,
            // spacer items, height pin and plain HStack all rendered
            // pixel-identically broken: 0 inset, 0 gap, ~27pt overlap) —
            // yet the working `Shelf` rows have no GeometryReader. The
            // width comes from `Platform.screenWidth` instead; on iPhone
            // that equals the container width.
            let cardWidth = Self.cardWidth(availableWidth: Platform.screenWidth)
            ScrollView(.horizontal, showsIndicators: false) {
                // Plain HStack, not LazyHStack: builds 3–5 proved the lazy
                // stack drops this row's spacing and spacer items, while
                // build 6 proved the card width does respond — so the lazy
                // stack's layout is the broken part. `Shelf`'s no-rowHeight
                // path uses HStack the same way; six hero cards eager is cheap.
                HStack(alignment: .top, spacing: Theme.Spacing.section) {
                    Self.edgeInset
                    ForEach(Array(playlists.prefix(Self.maxCards)), id: \.id) { playlist in
                        FeaturedCard(
                            coverURL: playlist.coverURL?.resizedImageURL(768),
                            title: playlist.name,
                            subtitle: playlist.copywriter,
                            onPlay: { onPlay(playlist.id) },
                            onOpen: { onOpen(playlist.id) }
                        )
                        .frame(width: cardWidth)
                    }
                    Self.edgeInset
                }
                // Pin the stack's height so the row holds its 352pt
                // footprint (340pt card + 6pt breathing each side).
                .frame(height: FeaturedCard.cardHeight)
                .padding(.vertical, Theme.Layout.shelfVerticalBreathing)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
            .frame(height: Self.rowHeight)
        }
    }
}

/// Loading placeholder for `FeaturedCardsRow`: the same card width and
/// row height, three skeleton cards in the same scroll container, so the
/// page does not jump when the featured lists land.
struct FeaturedCardsRowSkeleton: View {
    var body: some View {
        let cardWidth = FeaturedCardsRow.cardWidth(availableWidth: Platform.screenWidth)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Theme.Spacing.section) {
                FeaturedCardsRow.edgeInset
                ForEach(0..<3, id: \.self) { _ in
                    FeaturedCardSkeleton()
                        .frame(width: cardWidth)
                }
                FeaturedCardsRow.edgeInset
            }
            // Same HStack as the live row (see above).
            .frame(height: FeaturedCard.cardHeight)
            .padding(.vertical, Theme.Layout.shelfVerticalBreathing)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
        .frame(height: FeaturedCardsRow.rowHeight)
    }
}

// MARK: - Recently played shelf

/// 最近播放 as Apple Music "Recently Played": a horizontal row of
/// square cards — cover on top, song title + artist below — the same
/// 160pt `CoverCardBody` every other home cover shelf uses, not the
/// song-row columns it used to be.
///
/// Tap plays that song out of the recents list (the same call the full
/// 最近播放 page uses: `source: .none`, `context: .recents`). The
/// header's see-all still opens the full list, where the per-row
/// download / menu actions live — the cards carry only the primary
/// action, the same trade-off every cover shelf makes.
struct RecentPlaysShelf: View {
    let tracks: [Track]
    var seeAll: (() -> Void)?
    let onPlay: (Track) -> Void

    var body: some View {
        Shelf(title: "最近播放", seeAll: seeAll, largeTitle: true,
              rowHeight: Theme.Layout.coverShelfHeight) {
            ForEach(Array(tracks.prefix(12).enumerated()), id: \.element.id) { index, track in
                Button { onPlay(track) } label: {
                    CoverCardBody(
                        coverURL: track.album.picUrl?.resizedImageURL(384),
                        title: track.name,
                        subtitle: track.artistNames.isEmpty ? nil : track.artistNames,
                        titleLineLimit: Theme.Layout.shelfTitleLineLimit,
                        titleFont: Theme.Typography.homeCardTitle
                    )
                }
                .buttonStyle(.plain)
                .staggeredAppearance(index: index, id: "home-recents-\(track.id)")
            }
        }
    }
}
