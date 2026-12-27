import XCTest
import GRDB
@testable import WordRecitingCore
@testable import WordRecitingUI

final class QuickLookupTests: XCTestCase {
    @MainActor
    private final class FakeHotKey: QuickLookupHotKeyBinding {
        var result: QuickLookupBindingResult = .applied
        var choices: [QuickLookupShortcut] = []
        var stopped = false

        func bind(_ shortcut: QuickLookupShortcut,
                  onFire: @escaping @MainActor () -> Void) -> QuickLookupBindingResult {
            choices.append(shortcut)
            return result
        }

        func stop() { stopped = true }
    }

    @MainActor
    private func withSettings(
        _ body: (UserDefaults, QuickLookupController, FakeHotKey, World) throws -> Void
    ) throws {
        let domain = "QuickLookupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.removePersistentDomain(forName: domain)
        let hotKey = FakeHotKey()
        let world = World(database: try AppDatabase.inMemory())
        let controller = QuickLookupController(defaults: defaults, hotKey: hotKey)
        defer { controller.stop() }
        try body(defaults, controller, hotKey, world)
    }

    func testShortcutPresetsUseUniqueModifiedChords() {
        let bindings = QuickLookupShortcut.allCases.compactMap { $0.binding }
        XCTAssertEqual(bindings.count, 3)
        XCTAssertEqual(Set(bindings.map { "\($0.keyCode):\($0.modifiers)" }).count, 3)
        XCTAssertTrue(bindings.allSatisfy { $0.modifiers != 0 })
        XCTAssertNil(QuickLookupShortcut.disabled.binding)
        XCTAssertNotNil(QuickLookupShortcut.defaultValue.binding)
    }

    @MainActor
    func testDefaultRegistrationAndSuccessfulChangePersist() throws {
        try withSettings { defaults, controller, hotKey, world in
            XCTAssertNil(controller.start(world: world))
            XCTAssertEqual(hotKey.choices, [.controlShiftD])
            XCTAssertTrue(controller.isListening)
            XCTAssertEqual(controller.activeShortcut, .controlShiftD)

            controller.setShortcut(.controlShiftL)
            XCTAssertEqual(controller.preference, .controlShiftL)
            XCTAssertEqual(controller.activeShortcut, .controlShiftL)
            XCTAssertEqual(defaults.string(forKey: QuickLookupController.preferenceKey),
                           QuickLookupShortcut.controlShiftL.rawValue)
            XCTAssertNil(controller.warningMessage)

            let reopened = QuickLookupController(defaults: defaults, hotKey: FakeHotKey())
            XCTAssertEqual(reopened.preference, .controlShiftL)
        }
    }

    @MainActor
    func testConflictPreservesPriorBindingAndPreference() throws {
        try withSettings { defaults, controller, hotKey, world in
            _ = controller.start(world: world)
            hotKey.result = .failed(stage: "注册", status: -9878)
            controller.setShortcut(.controlShiftL)
            XCTAssertTrue(controller.isListening)
            XCTAssertEqual(controller.preference, .controlShiftD)
            XCTAssertEqual(controller.activeShortcut, .controlShiftD)
            XCTAssertEqual(defaults.string(forKey: QuickLookupController.preferenceKey),
                           QuickLookupShortcut.controlShiftD.rawValue)
            XCTAssertTrue(controller.warningMessage?.contains("-9878") == true)
            XCTAssertTrue(controller.warningMessage?.contains("仍生效") == true)
        }
    }

    @MainActor
    func testFailedStartupShowsWarningAndDoesNotClaimListening() throws {
        try withSettings { _, controller, hotKey, world in
            hotKey.result = .failed(stage: "注册", status: -9878)
            XCTAssertNotNil(controller.start(world: world))
            XCTAssertFalse(controller.isListening)
            XCTAssertNil(controller.activeShortcut)
            XCTAssertNotNil(controller.warningMessage)
        }
    }

    @MainActor
    func testDisableAndTerminateReleaseRegistration() throws {
        try withSettings { defaults, controller, hotKey, world in
            _ = controller.start(world: world)
            controller.setShortcut(.disabled)
            XCTAssertEqual(hotKey.choices.last, .disabled)
            XCTAssertEqual(defaults.string(forKey: QuickLookupController.preferenceKey),
                           QuickLookupShortcut.disabled.rawValue)
            XCTAssertFalse(controller.isListening)
            controller.stop()
            XCTAssertTrue(hotKey.stopped)
        }
    }

    @MainActor
    func testOverlappingQueriesNeverShowStaleResultAndCloseClearsIt() async throws {
        let world = World(database: try AppDatabase.inMemory())
        let session = QuickLookupSession(world: world) { word in
            // Even if the provider continues after cancellation, an old VM cannot replace
            // the current VM. A simulated slow result checks that boundary.
            if word == "old" { try? await Task.sleep(for: .milliseconds(25)) }
            return DictionaryEntry(word: word, phonetic: nil, partOfSpeech: nil, definition: word)
        }
        let old = try XCTUnwrap(session.lookup("old"))
        let new = try XCTUnwrap(session.lookup("new"))
        await new.value
        await old.value
        guard case .found(let entry)? = session.active?.phase else {
            return XCTFail("Expected latest successful lookup")
        }
        XCTAssertEqual(entry.word, "new")
        session.close()
        XCTAssertNil(session.active)
        XCTAssertNil(session.isPinned)
    }

    @MainActor
    func testLookupDoesNotPinOrCreateEvidenceUntilExplicitPin() async throws {
        let database = try AppDatabase.inMemory()
        let world = World(database: database)
        let session = QuickLookupSession(world: world) { word in
            DictionaryEntry(word: word, phonetic: nil, partOfSpeech: "verb", definition: "explore")
        }
        let task = try XCTUnwrap(session.lookup("investigate"))
        await task.value
        XCTAssertEqual(session.isPinned, false)
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "investigate"))
        XCTAssertFalse(try world.graph.isWordPinned("investigate"))

        session.togglePin()
        XCTAssertEqual(session.isPinned, true)
        XCTAssertTrue(try world.graph.isWordPinned("investigate"))
        XCTAssertEqual(try database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM comp_word_event")
        }, 0)
        XCTAssertEqual(try database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM comp_user_known")
        }, 0)
        XCTAssertEqual(try database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM nodes WHERE kind = 'card'")
        }, 0)
        session.togglePin()
        XCTAssertFalse(try world.graph.isWordPinned("investigate"))
    }

    @MainActor
    func testEmptyQueryNeverInvokesLookup() async throws {
        let world = World(database: try AppDatabase.inMemory())
        let session = QuickLookupSession(world: world) { _ in
            XCTFail("Empty input must not reach provider")
            return nil
        }
        XCTAssertNil(session.lookup("  \n"))
        XCTAssertNil(session.active)
    }

    @MainActor
    func testNoDefinitionCanExplicitlyPinCurrentQueryWithoutInventingMeaning() async throws {
        let world = World(database: try AppDatabase.inMemory())
        let session = QuickLookupSession(world: world) { word in
            if word == "first" {
                return DictionaryEntry(word: word, phonetic: nil, partOfSpeech: nil, definition: "previous meaning")
            }
            return nil
        }
        let first = try XCTUnwrap(session.lookup("first"))
        await first.value
        let missing = try XCTUnwrap(session.lookup("unfamiliar phrase"))
        await missing.value
        guard case .notFound(let query)? = session.active?.phase else {
            return XCTFail("Expected current missing query")
        }
        XCTAssertEqual(query, "unfamiliar phrase")
        XCTAssertEqual(session.isPinned, false)
        session.togglePin()
        XCTAssertTrue(try world.graph.isWordPinned("unfamiliar phrase"))
        XCTAssertFalse(try world.graph.isWordPinned("first"))
        let pinned = try XCTUnwrap(world.graph.pinnedWords().first)
        XCTAssertNil(pinned.definition)
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "first"))
        session.togglePin()
        XCTAssertFalse(try world.graph.isWordPinned("unfamiliar phrase"))
    }

}
