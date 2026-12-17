import Foundation
import Testing
@testable import NetPeekCore

@Suite("Usage limit periods and thresholds")
struct UsageLimitTests {

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return c
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    @Test("monthly period starts on the reset day, rolling back a month when needed")
    func monthly() {
        let limit = UsageLimit(limitBytes: 1, period: .monthly, resetDay: 15)
        #expect(limit.periodStart(containing: date(2026, 12, 20), calendar: cal) == date(2026, 12, 15, 0))
        #expect(limit.periodStart(containing: date(2026, 12, 3), calendar: cal) == date(2026, 11, 15, 0))
        #expect(limit.periodStart(containing: date(2026, 1, 3), calendar: cal) == date(2025, 12, 15, 0))
        #expect(limit.nextReset(after: date(2026, 12, 20), calendar: cal) == date(2027, 1, 15, 0))
    }

    @Test("weekly period starts on the chosen weekday")
    func weekly() {
        // 2026-12-17 is a Thursday; reset on Monday (2) → Monday 14th.
        let limit = UsageLimit(limitBytes: 1, period: .weekly, resetDay: 2)
        #expect(limit.periodStart(containing: date(2026, 12, 17), calendar: cal) == date(2026, 12, 14, 0))
        #expect(limit.periodStart(containing: date(2026, 12, 14), calendar: cal) == date(2026, 12, 14, 0))
    }

    @Test("daily period starts at midnight")
    func daily() {
        let limit = UsageLimit(limitBytes: 1, period: .daily)
        #expect(limit.periodStart(containing: date(2026, 12, 17, 23), calendar: cal) == date(2026, 12, 17, 0))
    }

    @Test("thresholds at 80% and 100%")
    func thresholds() {
        let limit = UsageLimit(limitBytes: 1000, period: .monthly)
        #expect(limit.reachedThreshold(799) == nil)
        #expect(limit.reachedThreshold(800) == 0.8)
        #expect(limit.reachedThreshold(1500) == 1.0)
        #expect(UsageLimit(limitBytes: 0, period: .daily).reachedThreshold(5) == nil)
    }

    @Test("forecast projects the period total and the day the limit is hit")
    func forecast() {
        // 30-day month starting Dec 1 (reset day 1). 10 days in, 100 GB used.
        let limit = UsageLimit(limitBytes: 200_000_000_000, period: .monthly, resetDay: 1)
        let now = date(2026, 12, 11, 0)
        let f = limit.forecast(used: 100_000_000_000, now: now, calendar: cal)!
        // 31-day December → 310 GB projected; 200 GB reached on day 20.
        #expect(f.projectedBytes == 310_000_000_000)
        #expect(f.limitReachedAt == date(2026, 12, 21, 0))
        #expect(limit.forecast(used: 5, now: date(2026, 12, 1, 0), calendar: cal) == nil)
    }
}
