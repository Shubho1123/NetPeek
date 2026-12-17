import Foundation
import NetPeekCore
import Observation
import UserNotifications

/// Tracks usage against the user's data-plan limit and notifies once per
/// billing period at 80% and again at 100%.
@MainActor
@Observable
final class UsageLimitMonitor {

    private(set) var usedBytes: UInt64 = 0
    private(set) var periodStart: Date?
    private(set) var nextReset: Date?
    private(set) var forecast: UsageLimit.Forecast?
    /// This period's usage for apps that have a limit, keyed by executable.
    private(set) var appUsed: [String: UInt64] = [:]

    private let settings: Settings
    private let history: HistoryController
    private var task: Task<Void, Never>?
    private static let notifiedKey = "limitNotified"   // "<periodStart>:<threshold>"

    init(settings: Settings, history: HistoryController) {
        self.settings = settings
        self.history = history
    }

    var limit: UsageLimit? { settings.usageLimit }

    var fractionUsed: Double {
        limit?.fractionUsed(usedBytes) ?? 0
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))   // let history open
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Period used for per-app limits: the plan's period, monthly if unset.
    private var appPeriod: UsageLimit {
        UsageLimit(limitBytes: 0, period: settings.limitPeriod, resetDay: settings.limitResetDay)
    }

    func refresh() async {
        MonthlyReportView.notifyIfNewMonth()
        await refreshAppLimits()
        guard let limit, let store = history.store else {
            usedBytes = 0; periodStart = nil; nextReset = nil; forecast = nil
            return
        }
        let now = Date()
        let start = limit.periodStart(containing: now)
        guard let total = try? await store.totalUsage(from: start, to: now) else { return }
        usedBytes = total.rxBytes &+ total.txBytes
        periodStart = start
        nextReset = limit.nextReset(after: now)
        forecast = limit.forecast(used: usedBytes, now: now)
        if let threshold = limit.reachedThreshold(usedBytes) {
            notifyIfNeeded(threshold: threshold, periodStart: start, limit: limit)
        }
    }

    private func refreshAppLimits() async {
        let limits = settings.appLimits
        guard !limits.isEmpty, let store = history.store else { appUsed = [:]; return }
        let now = Date()
        let start = appPeriod.periodStart(containing: now)
        guard let usage = try? await store.appUsage(from: start, to: now, limit: 500) else { return }
        var used: [String: UInt64] = [:]
        for u in usage { used[u.identity.executable, default: 0] &+= u.totalBytes }
        appUsed = used
        for app in limits where (used[app.executable] ?? 0) >= app.limitBytes {
            let key = "applimit:\(app.executable):\(Int(start.timeIntervalSince1970))"
            guard !UserDefaults.standard.bool(forKey: key) else { continue }
            UserDefaults.standard.set(true, forKey: key)
            post(title: "\(app.name) reached its data limit",
                 body: "\(RateFormatting.bytes(used[app.executable] ?? 0)) used of \(RateFormatting.bytes(app.limitBytes)) this period.",
                 id: key)
        }
    }

    private func post(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    private func notifyIfNeeded(threshold: Double, periodStart: Date, limit: UsageLimit) {
        let key = "\(Int(periodStart.timeIntervalSince1970)):\(threshold)"
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.notifiedKey) != key else { return }
        // Reaching 100% first (e.g. a big download) skips the 80% alert.
        defaults.set(key, forKey: Self.notifiedKey)

        let used = RateFormatting.memory(usedBytes)
        let cap = RateFormatting.memory(limit.limitBytes)
        let content = UNMutableNotificationContent()
        if threshold >= 1 {
            content.title = "You've reached your data limit"
            content.body = "\(used) used of your \(cap) plan."
        } else {
            content.title = "You've used \(Int(threshold * 100))% of your data"
            content.body = "\(used) of \(cap) used."
        }
        if let nextReset {
            content.body += " Resets \(nextReset.formatted(.relative(presentation: .named)))."
        }
        content.sound = .default
        let center = UNUserNotificationCenter.current()
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(UNNotificationRequest(
                identifier: "netpeek-limit-\(key)", content: content, trigger: nil))
        }
    }
}
