import XCTest
@testable import SayItCore

final class VersionTests: XCTestCase {
    func testVersionNonEmpty() {
        XCTAssertFalse(SayItCoreVersion.current.isEmpty)
    }
}
