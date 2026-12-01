import XCTest

#if canImport(HAoMusic)
@testable import HAoMusic
#endif

/// Tests for the Phase 4 (0.2.0) Audio Visualizer's pure logic:
/// `VisualizerMode` persistence, the per-frame drive math in
/// `VisualizerStyle`, and the waveform bucketing. All of these are pure
/// functions of their inputs — no audio plays, no singleton is touched.
///
/// The device-driven parts (real-time movement, CPU when off, memory over
/// a long session) cannot run here and stay in the phase report as
/// device checks; see `docs/0.2.0/phase-4-report.md`.
final class AudioSpectrumUITests: XCTestCase {

    // MARK: - VisualizerMode

    func testModeRawValuesAreUniqueAndRoundTrip() {
        let rawValues = VisualizerMode.allCases.map(\.rawValue)
        XCTAssertEqual(Set(rawValues).count, rawValues.count, "modes must persist distinctly")
        for mode in VisualizerMode.allCases {
            XCTAssertEqual(VisualizerMode(rawValue: mode.rawValue), mode)
        }
        // A corrupt stored value falls back to the default in SettingsManager
        // (`?? .spectrum`) instead of crashing the settings read.
        XCTAssertNil(VisualizerMode(rawValue: "not-a-mode"))
    }

    func testModeDisplayNamesAreNonEmpty() {
        for mode in VisualizerMode.allCases {
            XCTAssertFalse(mode.displayName.isEmpty, "\(mode) needs a display name")
        }
    }

    func testModeHeightsArePositive() {
        for mode in VisualizerMode.allCases {
            XCTAssertGreaterThan(mode.height, 0, "\(mode) needs a strip height")
        }
    }

    // MARK: - Drive math

    func testFlatDriveHoldsStill() {
        let levels = VisualizerStyle.bands(
            drive: .flat, date: Date(), startedAt: Date.distantPast)
        XCTAssertEqual(levels, [0, 0, 0, 0])
        XCTAssertEqual(
            VisualizerStyle.overallLevel(drive: .flat, date: Date(), startedAt: Date.distantPast),
            0)
    }

    func testLiveDriveClampsLevels() {
        let levels = VisualizerStyle.bands(
            drive: .live(levels: [2.0, -0.5, 0.5, 1.0]),
            date: Date(), startedAt: Date.distantPast)
        XCTAssertEqual(levels, [1, 0, 0.5, 1])
    }

    func testOverallLevelIsLoudestBand() {
        let level = VisualizerStyle.overallLevel(
            drive: .live(levels: [0.2, 0.8, 0.5, 0.1]),
            date: Date(), startedAt: Date.distantPast)
        XCTAssertEqual(level, 0.8, accuracy: 0.001)
    }

    func testDecorativeLevelsStayInRangeVaryAndRepeat() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var seen = Set<CGFloat>()
        for elapsed in [0.0, 0.5, 1.0, 2.0, 5.0, 13.0] {
            let date = start.addingTimeInterval(elapsed)
            let levels = VisualizerStyle.bands(
                drive: .decorative, date: date, startedAt: start)
            XCTAssertEqual(levels.count, AudioSpectrum.bandCount)
            for level in levels {
                XCTAssertGreaterThanOrEqual(level, 0)
                XCTAssertLessThanOrEqual(level, 1)
                seen.insert(level)
            }
            // Same inputs, same outputs: the decorative state must not
            // flicker between two frames for the same instant.
            XCTAssertEqual(
                levels,
                VisualizerStyle.bands(drive: .decorative, date: date, startedAt: start))
        }
        // The sine must actually move over time, not sit at one value.
        XCTAssertGreaterThan(seen.count, 4)
    }

    // MARK: - Waveform buckets

    func testWaveformBucketsKeepEnvelope() {
        let buckets = VisualizerStyle.waveformBuckets(
            samples: [1, -1, 0.5, -0.5], bucketCount: 2)
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets[0].min, -1, accuracy: 0.001)
        XCTAssertEqual(buckets[0].max, 1, accuracy: 0.001)
        XCTAssertEqual(buckets[1].min, -0.5, accuracy: 0.001)
        XCTAssertEqual(buckets[1].max, 0.5, accuracy: 0.001)
    }

    func testWaveformBucketsClampAndHandleEmpty() {
        let clamped = VisualizerStyle.waveformBuckets(samples: [2.0, -2.0], bucketCount: 1)
        XCTAssertEqual(clamped.count, 1)
        XCTAssertEqual(clamped[0].min, -1, accuracy: 0.001)
        XCTAssertEqual(clamped[0].max, 1, accuracy: 0.001)
        XCTAssertTrue(VisualizerStyle.waveformBuckets(samples: [], bucketCount: 8).isEmpty)
        XCTAssertTrue(VisualizerStyle.waveformBuckets(samples: [0.5], bucketCount: 0).isEmpty)
    }

    func testDecorativeBucketsAreSymmetricAndBounded() {
        let buckets = VisualizerStyle.decorativeBuckets(count: 40, elapsed: 1.0)
        XCTAssertEqual(buckets.count, 40)
        for bucket in buckets {
            XCTAssertGreaterThanOrEqual(bucket.min, -1)
            XCTAssertLessThanOrEqual(bucket.max, 1)
            XCTAssertEqual(bucket.min, -bucket.max, accuracy: 0.001)
        }
    }
}
