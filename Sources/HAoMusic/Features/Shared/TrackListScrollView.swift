import SwiftUI

/// A complete song-list page: one scroll owner, reusable desktop rows and
/// content-sized chrome. Mobile keeps the existing lazy stack and spacing.
struct TrackListScrollView<Header: View, Rows: View, Footer: View>: View {
    let trackIDs: [Int]
    var style: TrackRowStyle = .full
    var spacing: CGFloat = 20
    @ViewBuilder var header: () -> Header
    @ViewBuilder var rows: (TrackListView.Layout) -> Rows
    @ViewBuilder var footer: () -> Footer

    /// Anchored scroll position for the pop-back jump (chen's video,
    /// 2026-12-03; same stale-offset restoration as LibrarySectionView):
    /// the list lands ~118pt too far down on pop and snaps back ~0.3s
    /// later. Rows carry `.id(track.id)` in TrackListView, so the anchor
    /// is a track id; the header is the `Int.min` sentinel (the `.top`
    /// anchor — no real track id is ever Int.min). Shared by every
    /// track-list page (playlist / album / artist detail, daily songs,
    /// downloaded, search songs lane), so one fix covers them all.
    @State private var scrollID: Int?

    var body: some View {
        #if os(macOS)
        TrackTable(
            trackIDs: trackIDs,
            header: AnyView(header().padding(.bottom, spacing)),
            footer: AnyView(footer().padding(.top, spacing)),
            rowHeight: style.desktopRowHeight + 1
        ) { index in
            AnyView(rows(.singleRow(index)))
        }
        .clipped()
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) {
                // The header is the `.top` scroll anchor: its top edge is
                // the content's top edge, so anchoring it restores exactly
                // offset 0. `Int.min` is the sentinel — no real track id
                // is ever Int.min. (A static stored property is not
                // allowed in this generic type, so the value is inline.)
                header()
                    .id(Int.min)
                if !trackIDs.isEmpty { rows(.stack) }
                footer()
            }
            .scrollTargetLayoutIfAvailable()
        }
        .scrollPositionIfAvailable(id: $scrollID)
        #endif
    }
}
