#if os(iOS)
import CarPlay
import Combine
import AVFoundation
import Foundation
import OSLog
import UIKit

// PlayerServiceIOS+Advancing.swift — split from PlayerServiceIOS.swift (0.3.0 Phase 10 B-leg).
// Advancing to the next track of the @MainActor PlayerService.
// Method bodies are verbatim from the original file; only access levels
// were widened from `private` to internal, so these extensions can be
// reached from the other PlayerServiceIOS+*.swift files. No behaviour changed.

@MainActor
extension PlayerService {
    // MARK: - Advancing to the next track

    func advanceToNext(userInitiated: Bool) {
        if usesOfflineQueue, !nextCandidates().isEmpty {
            pendingAutoAdvance = !userInitiated
            advanceOffline()
            return
        }
        if isFMMode {
            Task { await fmAdvance(manual: userInitiated) }
            return
        }
        if !playNextList.isEmpty {
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track, manual: userInitiated)
            return
        }
        guard !activeQueue.isEmpty else { return }
        var idx = currentIndex + 1
        if idx >= activeQueue.count {
            guard repeatMode == .all else {
                if userInitiated {
                    ToastCenter.shared.show(String(localized: "已经是最后一首了"))
                } else {
                    // Queue tail, natural end: drain the finished item so
                    // a later tap on play re-resolves instead of no-op
                    // playing a spent item (and opening a fresh reporting
                    // session for a song already heard whole), and reset
                    // the clock so it restarts from the top.
                    isPlaying = false
                    progress = 0
                    engine.replaceCurrentItem(with: nil)
                    releaseCurrentPlaybackResources()
                    NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                    persistState()
                }
                return
            }
            idx = 0
        }
        currentIndex = idx
        pendingAutoAdvance = !userInitiated
        startPlaying(activeQueue[idx], manual: userInitiated)
    }

    func handleItemEnded() {
        finishPlaybackReporting(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            return
        }

        if !isPlaying {
            // Ended while paused: the item is spent and no further end
            // event will arrive, so converge to the tail stopped state
            // instead of leaving a dead item behind (01-F10). Draining
            // it sends the next play press down the re-resolve branch,
            // which restarts from the top (see togglePlayPause).
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
            return
        }

        if repeatMode == .one, !isFMMode {
            seek(to: 0)
            engine.play()
            isPlaying = true
            beginPlaybackReporting()
            return
        }
        advanceToNext(userInitiated: false)
    }
}
#endif
