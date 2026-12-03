import SwiftUI
import Combine

/// Phase 3 (0.2.0): the player backdrop — moved verbatim out of
/// `NowPlayingView.swift` (`FluidColorField`, renamed to match the file,
/// + `StaticKaraokeBackdrop`). No behavior change.
/// `DetailArtworkBackground` was checked and NOT reused: it is a
/// detail-page background (average-color tint + scheme flip), not the
/// player's blown-up blurred cover under a black scrim.
/// The player backdrop, round 3: the cover itself, blown up 1.24x and
/// blurred hard (radius 80) at near-flat saturation (0.92), under a
/// black gradient that is light at the top (0.34), lightest mid-page
/// (0.20) and deep at the bottom (0.79), so the white title,
/// transport and time rows keep their contrast on any cover. The page
/// is forced dark (`.preferredColorScheme(.dark)` on the body), so
/// this reads the same in both system appearances. The old field —
/// palette orbs at saturation 1.35 — is gone: the backdrop is the
/// cover now, not its palette. (The landscape karaoke page keeps its
/// own StaticKaraokeBackdrop — the P2-5 deferred item — untouched.)
/// R2: the blur runs on a quarter-size render (radius 20, scaled back
/// up 4x — 80 effective) instead of the full screen: the blur cost
/// follows the layer size, so this is ~16x less work for the same look.
/// The image crossfades on `imageID`, which bumps on the first artwork
/// arrival per track (R2) — not on the track id, because the preview
/// and the full image arrive under the same track and the preview→full
/// swap would otherwise cut hard on a full-screen blurred image
/// (chen 2026-12-02).
struct NowPlayingBackdropView: View {
    let image: PlatformImage?
    let colors: ArtworkColors
    let imageID: Int

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                        // R2: blur a quarter-size render, then scale it
                        // back up — radius 20 at quarter size reads as
                        // 80 at full size, for ~1/16th the blur cost.
                        .frame(width: geo.size.width / 4, height: geo.size.height / 4)
                        .blur(radius: 20)
                        .saturation(0.92)
                        .scaleEffect(4 * 1.24)
                        .frame(width: geo.size.width, height: geo.size.height)
                        // A new image is a new identity: the old cover
                        // dissolves out and the new one in instead of
                        // cutting (driven by the animation on `imageID`
                        // at the call site).
                        .id(imageID)
                        .transition(.opacity)
                } else {
                    // No cover yet: the palette gradient holds the
                    // tint until the artwork loads.
                    LinearGradient(
                        colors: [colors.primary, colors.secondary],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .transition(.opacity)
                }
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.34), location: 0),
                        .init(color: .black.opacity(0.20), location: 0.5),
                        .init(color: .black.opacity(0.79), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }
}

#if os(iOS)
/// A still backdrop for the karaoke page: the blurred cover over the
/// palette gradient, with a luminance-scaled scrim. The looping
/// 24 fps TimelineView drift (full-screen blur redraw + plusLighter
/// glows) is gone — a static backdrop.
struct StaticKaraokeBackdrop: View {
    let image: PlatformImage?
    let colors: ArtworkColors

    var body: some View {
        GeometryReader { geo in
            ZStack {
                LinearGradient(
                    colors: [colors.primary, colors.secondary],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )

                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(
                            width: geo.size.width * 1.5,
                            height: geo.size.height * 1.5
                        )
                        .blur(radius: 70)
                        .opacity(0.72)
                }

                LinearGradient(
                    colors: [
                        .black.opacity(0.1 + colors.brightness * 0.2),
                        .black.opacity(0.2 + colors.brightness * 0.5),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}
#endif
