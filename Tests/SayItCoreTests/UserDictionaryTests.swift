import XCTest
@testable import SayItCore

final class UserDictionaryTests: XCTestCase {
    func testReplacementAndHotwords() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sayit-dict-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let json = """
        {
          "enabled": true,
          "hotwords": ["Gemini", "Swift"],
          "replacements": {
            "sense voice": "SenseVoice",
            "sense": "SENSE"
          }
        }
        """
        try json.write(to: tmp, atomically: true, encoding: .utf8)

        let dict = UserDictionary(url: tmp)
        XCTAssertEqual(dict.count(), 2)
        XCTAssertEqual(dict.hotwordsString(), "Gemini, Swift")
        // Longest match ("sense voice") wins over shorter ("sense"), case-insensitive
        XCTAssertEqual(dict.apply(to: "Try Sense Voice and SENSE now"), "Try SenseVoice and SENSE now")
    }
}
