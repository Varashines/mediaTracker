import XCTest
@testable import MediaTracker

final class AnniversaryMathTests: XCTestCase {

    private func calendar(_ timeZone: String = "UTC") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    /// The bug: a December 14 release viewed on December 13 read as 4 years
    /// because the age was measured from today rather than the anniversary day.
    func testYearsAreMeasuredFromTheAnniversaryNotToday() {
        let cal = calendar()
        let release = date(2021, 12, 14, calendar: cal)
        let anniversary = date(2026, 12, 14, calendar: cal)

        XCTAssertEqual(DateUtils.yearsSince(release, on: anniversary, calendar: cal), 5)
    }

    func testOneYearAndOldTitles() {
        let cal = calendar()
        XCTAssertEqual(
            DateUtils.yearsSince(date(2025, 12, 8, calendar: cal), on: date(2026, 12, 8, calendar: cal), calendar: cal),
            1
        )
        XCTAssertEqual(
            DateUtils.yearsSince(date(1997, 12, 13, calendar: cal), on: date(2026, 12, 13, calendar: cal), calendar: cal),
            29
        )
    }

    func testLeapDayAnniversaries() {
        let cal = calendar()
        XCTAssertEqual(
            DateUtils.yearsSince(date(2020, 2, 29, calendar: cal), on: date(2024, 2, 29, calendar: cal), calendar: cal),
            4
        )
        XCTAssertEqual(
            DateUtils.yearsSince(date(2020, 2, 29, calendar: cal), on: date(2028, 2, 29, calendar: cal), calendar: cal),
            8
        )
    }

    func testSameYearIsZero() {
        let cal = calendar()
        let day = date(2026, 12, 12, calendar: cal)
        XCTAssertEqual(DateUtils.yearsSince(day, on: day, calendar: cal), 0)
    }

    /// A release maps to the current year's date with the same month/day, not to
    /// the weekday it happened to fall on when it was released.
    func testMatchingDayUsesMonthAndDay() {
        let cal = calendar()
        let week = (8...14).map { date(2026, 12, $0, calendar: cal) }

        XCTAssertEqual(
            DateUtils.matchingDay(for: date(2021, 12, 14, calendar: cal), in: week, calendar: cal),
            date(2026, 12, 14, calendar: cal)
        )
        XCTAssertEqual(
            DateUtils.matchingDay(for: date(2014, 12, 12, calendar: cal), in: week, calendar: cal),
            date(2026, 12, 12, calendar: cal)
        )
    }

    func testMatchingDayReturnsNilOutsideTheWeek() {
        let cal = calendar()
        let week = (8...14).map { date(2026, 12, $0, calendar: cal) }
        XCTAssertNil(DateUtils.matchingDay(for: date(2021, 12, 20, calendar: cal), in: week, calendar: cal))
    }

    func testYearMathIsTimeZoneStable() {
        for zone in ["UTC", "America/Los_Angeles", "Asia/Kolkata"] {
            let cal = calendar(zone)
            XCTAssertEqual(
                DateUtils.yearsSince(date(2021, 12, 14, calendar: cal), on: date(2026, 12, 14, calendar: cal), calendar: cal),
                5,
                "unexpected age in \(zone)"
            )
        }
    }
}
