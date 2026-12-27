import XCTest
@testable import WordRecitingCore

final class LlamaTokenBudgetTests: XCTestCase {
    func testTokenizerGrowsBeyond4096() throws {
        var observed: [Int] = []
        let result = try LlamaEngine.tokenizePrompt(initialCapacity: 4096, maximumCapacity: 8192) { buffer in
            observed.append(buffer.count)
            if buffer.count < 5000 { return -5000 }
            buffer[4999] = 42
            return 5000
        }
        XCTAssertEqual(observed, [4096, 5000])
        XCTAssertEqual(result.count, 5000)
        XCTAssertEqual(result.last, 42)
    }

    func testTokenizerCannotOccupyEntireContext() throws {
        XCTAssertThrowsError(try LlamaEngine.tokenizePrompt(initialCapacity: 4096, maximumCapacity: 8192) { _ in -8192 })
        XCTAssertThrowsError(try LlamaEngine.boundedOutputBudget(requested: 100, promptCount: 8192, capacity: 8192))
    }

    func testBudgetUsesActualPromptWithTemplate() throws {
        XCTAssertEqual(try LlamaEngine.boundedOutputBudget(requested: 700, promptCount: 7800, capacity: 8192), 392)
        XCTAssertEqual(try LlamaEngine.boundedOutputBudget(requested: 50, promptCount: 5000, capacity: 8192), 50)
        XCTAssertThrowsError(try LlamaEngine.boundedOutputBudget(requested: 0, promptCount: 30, capacity: 2048))
    }
}
