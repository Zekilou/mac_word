import XCTest
@testable import WordRecitingCore
@testable import WordRecitingUI

final class NavigationModelTests: XCTestCase {
    func testTodayIsFirstZone() {
        XCTAssertEqual(AppZone.allCases.first, .home)
        XCTAssertEqual(AppZone.home.rawValue, "今天")
        XCTAssertEqual(AppZone.home.icon, "house")
    }

    func testEveryExistingPageRemainsReachableExactlyOnce() {
        let sections = AppZone.allCases.flatMap(\.sections)
        XCTAssertEqual(sections.count, AppSection.allCases.count)
        XCTAssertEqual(Set(sections), Set(AppSection.allCases))
        for zone in AppZone.allCases {
            XCTAssertTrue(zone.sections.contains(zone.defaultSection))
            for section in zone.sections {
                XCTAssertEqual(section.zone, zone)
                XCTAssertFalse(section.icon.isEmpty)
            }
        }
    }

    func testReadingAndVocabularyKeepNestedLists() {
        XCTAssertEqual(AppZone.learning.sections, [.creation, .reading, .rssSources])
        XCTAssertEqual(AppZone.data.sections, [.vocabulary, .decks, .dictionary, .synonyms])
        XCTAssertTrue(AppZone.learning.showsSectionSidebar)
        XCTAssertTrue(AppZone.data.showsSectionSidebar)
        XCTAssertTrue(AppZone.settings.showsSectionSidebar)
    }

    func testSingleEntryZonesHideRedundantSidebar() {
        for zone in [AppZone.home, AppZone.review, AppZone.progress] {
            XCTAssertEqual(zone.sections, [zone.defaultSection])
            XCTAssertFalse(zone.showsSectionSidebar)
        }
    }

    func testZoneOrderIsStable() {
        XCTAssertEqual(AppZone.allCases, [.home, .learning, .review, .data, .progress, .settings])
    }
}
