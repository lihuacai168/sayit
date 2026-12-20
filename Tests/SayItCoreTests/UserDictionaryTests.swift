import XCTest
@testable import SayItCore

final class UserDictionaryTests: XCTestCase {
    func testHotwordsEnabledAndDisabled() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayit-dict-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let enabledJSON = """
        {
          "enabled": true,
          "hotwords": ["Gemini", "  Swift ", "", "MLX"]
        }
        """
        try enabledJSON.write(to: tmp, atomically: true, encoding: .utf8)

        let dict = UserDictionary(url: tmp)
        XCTAssertEqual(dict.count(), 3)
        XCTAssertEqual(dict.hotwordsString(), "Gemini, Swift, MLX")

        let disabledJSON = """
        {
          "enabled": false,
          "hotwords": ["Gemini", "Swift"]
        }
        """
        try disabledJSON.write(to: tmp, atomically: true, encoding: .utf8)
        XCTAssertTrue(dict.reload(force: true))
        XCTAssertEqual(dict.count(), 0)
        XCTAssertEqual(dict.hotwordsString(), "")
    }
}
