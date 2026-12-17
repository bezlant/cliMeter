import Foundation
import SwiftUI

final class GeminiUsageRefreshCoordinator: ObservableObject {
    @Published var usageData: UsageData?
    @Published var errorMessage: String?
    @Published var lastSuccessAt: Date?

    // Each poll launches the ~290 MB agy binary for ~3.5 s, so poll less often than Codex's HTTP call.
    static let interval: TimeInterval = 300

    private var timer: Timer?
    private var isLoading = false

    func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                self?.scheduleRepeatingPoll()
            }
        }
    }

    private func scheduleRepeatingPoll() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        guard !isLoading else { return }
        isLoading = true
        Task { @MainActor in
            defer { self.isLoading = false }
            do {
                let usage = try await GeminiUsageService.fetchUsage()
                Log.api.info("geminiUsage: agy usage OK")
                self.usageData = usage
                self.errorMessage = nil
                self.lastSuccessAt = Date()
            } catch {
                Log.coordinator.error("Gemini usage refresh failed: \(Self.describeError(error))")
                if self.usageData == nil {
                    self.errorMessage = Self.describeError(error)
                }
            }
        }
    }

    static func describeError(_ error: Error) -> String {
        switch error as? GeminiUsageError {
        case .cliNotFound:
            return "Install the Antigravity CLI (agy)"
        case .commandFailed:
            return "agy usage failed. Run `agy login`"
        case .timedOut:
            return "agy usage timed out"
        case .invalidJSON, .missingWindows:
            return "Gemini usage format changed"
        case nil:
            return "Gemini usage unavailable"
        }
    }

    deinit {
        timer?.invalidate()
    }
}
