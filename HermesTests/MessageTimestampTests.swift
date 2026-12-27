import Foundation
import Testing
@testable import Hermes

struct MessageTimestampTests {
    @Test func showsTimeOnlyForTodayAndAddsDateForOlderMessages() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US_POSIX")
        let now = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 15))
        )
        let today = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 9, minute: 5))
        )
        let older = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 21, minute: 30))
        )
        let previousDay = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 23, minute: 59))
        )

        let todayText = MessageTimestampText.text(
            for: today,
            now: now,
            calendar: calendar,
            locale: locale
        )
        let existingTodayStyle = today.formatted(
            Date.FormatStyle(
                date: .omitted,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
        #expect(todayText == existingTodayStyle)
        #expect(!todayText.contains("2026"))
        #expect(!todayText.contains("Dec"))

        let olderText = MessageTimestampText.text(
            for: older,
            now: now,
            calendar: calendar,
            locale: locale
        )
        #expect(olderText.contains("Dec 24, 2026"))
        #expect(olderText.contains("9:30"))
        #expect(olderText != older.formatted(
            Date.FormatStyle(
                date: .omitted,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        ))

        let previousDayText = MessageTimestampText.text(
            for: previousDay,
            now: now,
            calendar: calendar,
            locale: locale
        )
        #expect(previousDayText.contains("Dec 25, 2026"))
    }
}
