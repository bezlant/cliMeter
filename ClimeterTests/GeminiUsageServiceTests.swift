import XCTest
@testable import Climeter

final class GeminiUsageServiceTests: XCTestCase {
    // Captured from `agy usage --json` (Antigravity CLI 1.5.32).
    private let sample = """
    {"conversation_id":"","status":"SUCCESS","response":"","command":{"name":"usage","data":{"groups":[\
    {"name":"Gemini Models","buckets":[\
    {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9075230956077576,"reset_time":"2026-12-22T10:58:15Z"},\
    {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-12-17T07:56:02Z"}]},\
    {"name":"Claude and GPT models","buckets":[\
    {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.2},\
    {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.1}]}]}}}
    """

    func test_mapsGeminiBucketsAsUsedPercentage() throws {
        let usage = try GeminiUsageService.map(Data(sample.utf8))

        XCTAssertEqual(usage.fiveHour?.utilization, 0)
        XCTAssertEqual(usage.sevenDay.utilization, 9.2477, accuracy: 0.001)
        XCTAssertEqual(usage.sevenDay.resetsAt, ISO8601DateFormatter().date(from: "2026-12-22T10:58:15Z"))
        XCTAssertEqual(usage.fiveHour?.resetsAt, ISO8601DateFormatter().date(from: "2026-12-17T07:56:02Z"))
    }

    func test_missingGeminiGroupThrows() {
        let thirdPartyOnly = sample.replacingOccurrences(of: "gemini-", with: "other-")

        XCTAssertThrowsError(try GeminiUsageService.map(Data(thirdPartyOnly.utf8))) { error in
            XCTAssertEqual(error as? GeminiUsageError, .missingWindows)
        }
    }
}
