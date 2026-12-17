import Foundation

struct UsageWindow: Codable {
    let utilization: Double
    let resetsAt: Date?

    private enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }
}

extension UsageWindow {
    /// Once resets_at passes, the reported value no longer describes the current window.
    /// Claude Code stops sending an expired window, so without this the last exported
    /// value and its past reset would be shown indefinitely.
    func current(at now: Date) -> UsageWindow {
        guard let resetsAt, resetsAt <= now else { return self }
        return UsageWindow(utilization: 0, resetsAt: nil)
    }
}

extension UsageData {
    /// The menu bar follows the session while one is active, otherwise the week,
    /// so plans or clients that stop reporting a session window still show usage.
    func menuBarWindow(at now: Date) -> UsageWindow {
        if let fiveHour, fiveHour.resetsAt.map({ $0 > now }) ?? true {
            return fiveHour
        }
        return sevenDay.current(at: now)
    }
}

struct UsageData: Codable {
    /// nil when the plan has no session window (e.g. Codex prolite reports weekly only).
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow

    private enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
    }
}
