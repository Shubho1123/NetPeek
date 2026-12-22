import Foundation

/// A data-plan limit: how much the user may use per billing period, and when
/// the period resets. Pure value logic; the app decides when to notify.
public struct UsageLimit: Sendable, Equatable {
    public enum Period: String, Sendable, CaseIterable {
        case daily, weekly, monthly
    }

    public var limitBytes: UInt64
    public var period: Period
    /// Monthly: day of month the plan resets (1–28). Weekly: weekday the plan
    /// resets (1 = Sunday … 7 = Saturday). Ignored for daily.
    public var resetDay: Int

    /// Fraction of the limit for the first alert; the second is always 100%.
    public var warnAt: Double

    public init(limitBytes: UInt64, period: Period, resetDay: Int = 1, warnAt: Double = 0.8) {
        self.warnAt = warnAt
        self.limitBytes = limitBytes
        self.period = period
        self.resetDay = resetDay
    }

    /// Start of the billing period containing `date`.
    public func periodStart(containing date: Date, calendar: Calendar = .current) -> Date {
        let startOfDay = calendar.startOfDay(for: date)
        switch period {
        case .daily:
            return startOfDay
        case .weekly:
            let target = min(max(resetDay, 1), 7)
            let weekday = calendar.component(.weekday, from: startOfDay)
            let back = (weekday - target + 7) % 7
            return calendar.date(byAdding: .day, value: -back, to: startOfDay)!
        case .monthly:
            let day = min(max(resetDay, 1), 28)
            var comps = calendar.dateComponents([.year, .month], from: startOfDay)
            comps.day = day
            let thisMonth = calendar.date(from: comps)!
            return thisMonth <= startOfDay
                ? thisMonth
                : calendar.date(byAdding: .month, value: -1, to: thisMonth)!
        }
    }

    /// Start of the next period (the reset moment).
    public func nextReset(after date: Date, calendar: Calendar = .current) -> Date {
        let start = periodStart(containing: date, calendar: calendar)
        let component: Calendar.Component = switch period {
        case .daily: .day
        case .weekly: .weekOfYear
        case .monthly: .month
        }
        return calendar.date(byAdding: component, value: 1, to: start)!
    }

    /// Fraction of the limit used (0 when no limit).
    public func fractionUsed(_ bytes: UInt64) -> Double {
        limitBytes == 0 ? 0 : Double(bytes) / Double(limitBytes)
    }

    /// The highest threshold reached by `bytes`, if any.
    public func reachedThreshold(_ bytes: UInt64) -> Double? {
        let f = fractionUsed(bytes)
        return [warnAt, 1.0].last { f >= $0 }
    }

    /// Straight-line forecast from usage so far this period.
    public struct Forecast: Sendable, Equatable {
        /// Expected total by the end of the period at the current pace.
        public let projectedBytes: UInt64
        /// When the limit will be reached at this pace (nil if not before reset).
        public let limitReachedAt: Date?
    }

    /// Needs at least an hour of the period to have passed, so one burst
    /// early in the period doesn't produce a wild projection.
    public func forecast(used: UInt64, now: Date, calendar: Calendar = .current) -> Forecast? {
        let start = periodStart(containing: now, calendar: calendar)
        let end = nextReset(after: now, calendar: calendar)
        let elapsed = now.timeIntervalSince(start)
        guard elapsed >= 3600, used > 0 else { return nil }
        let rate = Double(used) / elapsed                    // bytes per second
        let projected = UInt64(rate * end.timeIntervalSince(start))
        var reached: Date?
        if limitBytes > 0 {
            if used >= limitBytes {
                reached = now
            } else {
                let when = now.addingTimeInterval(Double(limitBytes - used) / rate)
                reached = when < end ? when : nil
            }
        }
        return Forecast(projectedBytes: projected, limitReachedAt: reached)
    }
}
