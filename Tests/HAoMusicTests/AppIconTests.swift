import XCTest
@testable import HAoMusic
#if os(iOS)
import UIKit

/// App icon presets (A1–A6): option definitions, Info.plist registration,
/// and picker preview assets must all agree, or the switch fails at
/// runtime with no compile-time error to catch it.
final class AppIconTests: XCTestCase {
    // MARK: - Option definitions

    func testSixOptionsWithUniqueIdsAndNames() {
        XCTAssertEqual(AppIconOption.allCases.count, 6)
        let ids = AppIconOption.allCases.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        for option in AppIconOption.allCases {
            XCTAssertFalse(option.displayName.isEmpty)
        }
    }

    func testPrimaryOptionHasNilAlternateName() {
        XCTAssertNil(AppIconOption.a1.alternateIconName)
    }

    func testAlternateNamesAreDistinctAndMatchPlistKeys() {
        let names = AppIconOption.allCases.compactMap(\.alternateIconName)
        XCTAssertEqual(names.count, 5)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(Set(names), ["AppIcon-A2", "AppIcon-A3", "AppIcon-A4", "AppIcon-A5", "AppIcon-A6"])
    }

    func testPreviewImageNamesAreDistinct() {
        let names = AppIconOption.allCases.map(\.previewImageName)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(Set(names), Set((1...6).map { "AppIconPreview-A\($0)" }))
    }

    // MARK: - Current-icon mapping

    func testOptionForNilIsPrimary() {
        XCTAssertEqual(AppIconOption.option(forAlternateIconName: nil), .a1)
    }

    func testOptionForKnownAlternateName() {
        XCTAssertEqual(AppIconOption.option(forAlternateIconName: "AppIcon-A3"), .a3)
        XCTAssertEqual(AppIconOption.option(forAlternateIconName: "AppIcon-A6"), .a6)
    }

    func testOptionForUnknownNameFallsBackToPrimary() {
        XCTAssertEqual(AppIconOption.option(forAlternateIconName: "AppIcon-B1"), .a1)
        XCTAssertEqual(AppIconOption.option(forAlternateIconName: ""), .a1)
    }

    // MARK: - Info.plist registration (the test host is the app)

    func testAlternateIconsRegisteredInPlist() throws {
        let icons = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])
        let alternates = try XCTUnwrap(icons["CFBundleAlternateIcons"] as? [String: Any])
        XCTAssertEqual(Set(alternates.keys), ["AppIcon-A2", "AppIcon-A3", "AppIcon-A4", "AppIcon-A5", "AppIcon-A6"])
        for (key, value) in alternates {
            let entry = try XCTUnwrap(value as? [String: Any], "alternate \(key) is not a dict")
            let files = try XCTUnwrap(entry["CFBundleIconFiles"] as? [String], "alternate \(key) has no icon files")
            XCTAssertTrue(files.contains(key), "alternate \(key) does not list its own icon set")
        }
    }

    // MARK: - Preview assets in the bundle

    func testPreviewImagesExistInBundle() {
        for option in AppIconOption.allCases {
            XCTAssertNotNil(UIImage(named: option.previewImageName), "missing preview \(option.previewImageName)")
        }
    }
}
#endif
