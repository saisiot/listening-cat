import XCTest
import RecorderCore
@testable import RecorderApp

final class RecordLibraryIndexTests: XCTestCase {
    func testSearchCombinesTitleCompanyAndProjectWithoutMatchingUnclassifiedPlaceholder() {
        let record = Session(title: "11월 컨설팅 회의", companyID: "ACME", projectID: "Support")
        XCTAssertTrue(RecordLibraryIndex.matches(record, query: "  acme   회의 "))
        XCTAssertTrue(RecordLibraryIndex.matches(record, query: "SUPPORT"))
        XCTAssertFalse(RecordLibraryIndex.matches(record, query: "다른 업체"))
        XCTAssertTrue(RecordLibraryIndex.matches(record, query: " \n\t"))
        XCTAssertFalse(RecordLibraryIndex.matches(Session(title: "분류 없는 기록"), query: "unclassified"))
    }

    func testDateGroupsAndNewestFirstOrderSurviveFilteredSearch() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        let firstDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 10)))
        let secondDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: firstDay))
        let older = try record(title: "회의 A", at: firstDay.addingTimeInterval(60))
        let early = try record(title: "회의 B", at: secondDay.addingTimeInterval(60))
        let latest = try record(title: "강의 C", at: secondDay.addingTimeInterval(120))
        let all = RecordLibraryIndex.sections([early, older, latest], query: "", calendar: calendar)
        XCTAssertEqual(all.map(\.day), [secondDay, firstDay])
        XCTAssertEqual(all[0].sessions.map(\.id), [latest.id, early.id])
        let filtered = RecordLibraryIndex.sections([early, older, latest], query: "회의", calendar: calendar)
        XCTAssertEqual(filtered.flatMap(\.sessions).map(\.id), [early.id, older.id])
        XCTAssertTrue(RecordLibraryIndex.sections([latest], query: "없는 이름", calendar: calendar).isEmpty)
    }

    private func record(title: String, at date: Date) throws -> Session {
        let original = Session(title: title)
        let encoded = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["startedAt"] = date.timeIntervalSinceReferenceDate
        return try JSONDecoder().decode(Session.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
