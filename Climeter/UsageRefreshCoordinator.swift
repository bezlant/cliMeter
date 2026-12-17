import Foundation
import SwiftUI

class UsageRefreshCoordinator: ObservableObject {
    @Published var usageData: UsageData?
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?
    @Published var lastSuccessAt: Date?
    @Published var isStale: Bool = false

    let profileID: UUID
    let readOnly: Bool
    private let credentialProvider: () -> Credential?
    private let keychainReader: (() -> Credential?)?
    private let onCredentialRefreshed: ((Credential) -> Void)?
    private let onCredentialCached: ((Credential) -> Void)?
    private let usageFetcher: (Credential) async throws -> UsageData
    private let refresher: (Credential) async throws -> Credential
    private var timer: Timer?
    private var activeTask: Task<Void, Never>?
    private var activeTaskGeneration: UInt64 = 0
    static let baseInterval: TimeInterval = 180.0
    static let staleKeychainRereadInterval: TimeInterval = 900.0
    private var currentInterval: TimeInterval = UsageRefreshCoordinator.baseInterval
    // IMPORTANT: max backoff must stay high — Anthropic's /api/oauth/usage
    // endpoint rate-limits aggressively (see anthropics/claude-code#31637)
    // and stays locked out for 30+ minutes even at 5-minute retry intervals.
    private let maxInterval: TimeInterval = 900.0
    private var rateLimitRetryNotBefore: Date?

    private var lastAutoStartResetTime: Date?
    private var lastStaleKeychainReadAt: Date?
    private let onAutoStart: ((Credential) -> Void)?

    init(profileID: UUID,
         readOnly: Bool,
         credentialProvider: @escaping () -> Credential?,
         keychainReader: (() -> Credential?)? = nil,
         onCredentialRefreshed: ((Credential) -> Void)? = nil,
         onCredentialCached: ((Credential) -> Void)? = nil,
         onAutoStart: ((Credential) -> Void)? = nil,
         usageFetcher: @escaping (Credential) async throws -> UsageData = { try await ClaudeAPIService.fetchUsage(credential: $0) },
         refresher: @escaping (Credential) async throws -> Credential = { try await ClaudeAPIService.refreshSelfOwnedToken($0) }) {
        self.profileID = profileID
        self.readOnly = readOnly
        self.credentialProvider = credentialProvider
        self.keychainReader = keychainReader
        self.onCredentialRefreshed = onCredentialRefreshed
        self.onCredentialCached = onCredentialCached
        self.onAutoStart = onAutoStart
        self.usageFetcher = usageFetcher
        self.refresher = refresher
    }

    func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            self?.refresh()
            self?.scheduleNextPoll()
        }
    }

    private func scheduleNextPoll() {
        scheduleNextPoll(after: nil, jitter: true)
    }

    private func scheduleNextPoll(after delay: TimeInterval?, jitter: Bool) {
        timer?.invalidate()
        // Add ±10% jitter to avoid two coordinators staying phase-locked
        // and colliding on every poll cycle.
        let baseInterval: TimeInterval
        let shouldJitter: Bool
        if let delay {
            baseInterval = delay
            shouldJitter = jitter
        } else if let rateLimitRetryNotBefore {
            let remaining = rateLimitRetryNotBefore.timeIntervalSince(Date.now)
            if remaining > 0 {
                baseInterval = remaining
                shouldJitter = false
            } else {
                self.rateLimitRetryNotBefore = nil
                baseInterval = currentInterval
                shouldJitter = jitter
            }
        } else {
            baseInterval = currentInterval
            shouldJitter = jitter
        }
        let boundedBaseInterval = max(0, baseInterval)
        let interval = shouldJitter ? boundedBaseInterval * Double.random(in: 0.9...1.1) : boundedBaseInterval
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.refresh()
            self?.scheduleNextPoll()
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
        activeTaskGeneration += 1
        activeTask?.cancel()
        activeTask = nil
        isLoading = false
    }

    func refresh(forceKeychainReread: Bool = false) {
        guard !isLoading else {
            Log.coordinator.debug("[\(self.profileID)] refresh skipped — already loading")
            return
        }
        guard !deferRefreshDuringRateLimit() else { return }

        if readOnly {
            isLoading = true
            activeTaskGeneration += 1
            let generation = activeTaskGeneration
            activeTask = Task { @MainActor in
                defer { self.finishActiveTask(generation: generation) }
                await self.runReadOnlyCycle(forceKeychainReread: forceKeychainReread)
            }
            return
        }

        Log.coordinator.info("[\(self.profileID)] poll cycle start (interval: \(self.currentInterval)s)")

        guard var credential = credentialProvider() else {
            Log.coordinator.warning("[\(self.profileID)] no credential available, skipping poll")
            return
        }

        let expiresIn = credential.expiresAt.timeIntervalSinceNow
        Log.coordinator.info("[\(self.profileID)] token expires in \(Int(expiresIn))s, isExpired=\(credential.isExpired)")

        isLoading = true
        activeTaskGeneration += 1
        let generation = activeTaskGeneration

        activeTask = Task { @MainActor in
            defer { self.finishActiveTask(generation: generation) }

            if credential.isExpired {
                Log.coordinator.info("[\(self.profileID)] token expired, starting recovery...")
                do {
                    credential = try await self.recoverCredential(credential)
                    guard !Task.isCancelled else { return }
                    Log.coordinator.info("[\(self.profileID)] token recovery succeeded")
                } catch {
                    guard !Task.isCancelled else { return }
                    Log.coordinator.error("[\(self.profileID)] token recovery failed: \(error)")
                    self.errorMessage = Self.describeError(error, context: "token refresh")
                    return
                }
            }

            do {
                let fetchedData = try await self.usageFetcher(credential)
                guard !Task.isCancelled else { return }
                Log.coordinator.info("[\(self.profileID)] usage fetch OK — 5h: \(fetchedData.fiveHour.map { "\($0.utilization)%" } ?? "none")")
                self.usageData = fetchedData
                self.errorMessage = nil
                self.lastSuccessAt = Date()
                self.isStale = false
                self.rateLimitRetryNotBefore = nil
                self.checkAutoStart(credential: credential, usage: fetchedData)
                self.stepDownBackoff()
            } catch {
                guard !Task.isCancelled else { return }
                guard case .httpError(401) = error as? ClaudeAPIError else {
                    Log.coordinator.error("[\(self.profileID)] usage fetch failed: \(error)")
                    self.handleFetchError(error)
                    return
                }
                Log.coordinator.warning("[\(self.profileID)] got 401, attempting recovery...")
                do {
                    credential = try await self.recoverCredential(credential)
                    guard !Task.isCancelled else { return }
                    let fetchedData = try await self.usageFetcher(credential)
                    guard !Task.isCancelled else { return }
                    Log.coordinator.info("[\(self.profileID)] retry after 401 succeeded — 5h: \(fetchedData.fiveHour.map { "\($0.utilization)%" } ?? "none")")
                    self.usageData = fetchedData
                    self.errorMessage = nil
                    self.lastSuccessAt = Date()
                    self.isStale = false
                    self.rateLimitRetryNotBefore = nil
                    self.checkAutoStart(credential: credential, usage: fetchedData)
                    self.stepDownBackoff()
                } catch {
                    guard !Task.isCancelled else { return }
                    Log.coordinator.error("[\(self.profileID)] retry after 401 failed: \(error)")
                    self.handleFetchError(error)
                }
            }
        }
    }

    @MainActor
    private func finishActiveTask(generation: UInt64) {
        guard activeTaskGeneration == generation else { return }
        isLoading = false
        activeTask = nil
    }

    func refreshForTest(forceKeychainReread: Bool = false) async {
        await runReadOnlyCycle(forceKeychainReread: forceKeychainReread)
    }

    @MainActor
    private func runReadOnlyCycle(forceKeychainReread: Bool) async {
        guard !Task.isCancelled else { return }
        guard !deferRefreshDuringRateLimit() else { return }
        let cached = credentialProvider()
        var action = CLICredentialPolicy.action(cached: cached, keychain: nil, now: Date.now)
        if action == .rereadKeychain {
            guard !Task.isCancelled else { return }
            guard forceKeychainReread || shouldRereadKeychainWhileStale(now: Date.now) else {
                isStale = true
                return
            }
            lastStaleKeychainReadAt = Date.now
            action = CLICredentialPolicy.action(cached: cached, keychain: keychainReader?(), now: Date.now)
        }
        guard !Task.isCancelled else { return }

        switch action {
        case .fetchUsage(let credential):
            await fetchReadOnly(credential, fromKeychain: false)
        case .fetchUsageAndCache(let credential):
            guard !Task.isCancelled else { return }
            onCredentialCached?(credential)
            await fetchReadOnly(credential, fromKeychain: true)
        case .rereadKeychain, .showStale:
            guard !Task.isCancelled else { return }
            isStale = true
        }
    }

    private func shouldRereadKeychainWhileStale(now: Date) -> Bool {
        guard let lastStaleKeychainReadAt else { return true }
        return now.timeIntervalSince(lastStaleKeychainReadAt) >= Self.staleKeychainRereadInterval
    }

    @MainActor
    private func fetchReadOnly(_ credential: Credential, fromKeychain: Bool) async {
        do {
            let data = try await usageFetcher(credential)
            guard !Task.isCancelled else { return }
            publishSuccess(data, credential: credential, fromKeychain: fromKeychain)
        } catch ClaudeAPIError.httpError(401) {
            guard !Task.isCancelled else { return }
            guard let keychainCredential = keychainReader?(),
                  keychainCredential.accessToken != credential.accessToken,
                  !keychainCredential.isExpired else {
                guard !Task.isCancelled else { return }
                isStale = true
                return
            }
            guard !Task.isCancelled else { return }
            onCredentialCached?(keychainCredential)
            do {
                let data = try await usageFetcher(keychainCredential)
                guard !Task.isCancelled else { return }
                publishSuccess(data, credential: keychainCredential, fromKeychain: true)
            } catch {
                guard !Task.isCancelled else { return }
                isStale = true
                handleFetchError(error)
            }
        } catch {
            guard !Task.isCancelled else { return }
            isStale = true
            handleFetchError(error)
        }
    }

    @MainActor
    private func publishSuccess(_ data: UsageData, credential: Credential, fromKeychain: Bool) {
        usageData = data
        errorMessage = nil
        lastSuccessAt = Date()
        isStale = false
        rateLimitRetryNotBefore = nil
        lastStaleKeychainReadAt = nil
        if fromKeychain {
            checkAutoStart(credential: credential, usage: data)
        }
        stepDownBackoff()
    }

    /// Attempt to refresh the credential and write it back through the owner.
    private func recoverCredential(_ credential: Credential) async throws -> Credential {
        do {
            Log.coordinator.info("[\(self.profileID)] attempting token refresh via API...")
            let refreshed = try await refresher(credential)
            try Task.checkCancellation()
            Log.coordinator.info("[\(self.profileID)] token refresh succeeded, writing back...")
            onCredentialRefreshed?(refreshed)
            return refreshed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            Log.coordinator.warning("[\(self.profileID)] token refresh failed: \(error)")
            throw error
        }
    }

    private func checkAutoStart(credential: Credential, usage: UsageData) {
        guard onAutoStart != nil,
              let session = usage.fiveHour,
              session.utilization == 0 else {
            lastAutoStartResetTime = nil
            return
        }
        guard let resetTime = session.resetsAt else { return }
        guard lastAutoStartResetTime != resetTime else { return }
        lastAutoStartResetTime = resetTime
        onAutoStart?(credential)
    }

    private func handleFetchError(_ error: Error) {
        let rateLimit = Self.rateLimitDetails(for: error)

        if rateLimit.isRateLimited {
            currentInterval = min(currentInterval * 2, maxInterval)
            let delay = max(currentInterval, rateLimit.retryAfter ?? 0)
            rateLimitRetryNotBefore = Date.now.addingTimeInterval(delay)
            Log.coordinator.info("[\(self.profileID)] backoff increased → \(self.currentInterval)s")
            errorMessage = Self.describeError(error, context: "fetch")
            scheduleNextPoll(after: delay, jitter: false)
        }

        if usageData == nil, errorMessage == nil {
            errorMessage = Self.describeError(error, context: "fetch")
        }
    }

    private func deferRefreshDuringRateLimit(now: Date = Date.now) -> Bool {
        guard let rateLimitRetryNotBefore else { return false }
        let remaining = rateLimitRetryNotBefore.timeIntervalSince(now)
        guard remaining > 0 else {
            self.rateLimitRetryNotBefore = nil
            return false
        }

        Log.coordinator.info("[\(self.profileID)] rate-limit cooldown active; deferring \(Int(ceil(remaining)))s")
        errorMessage = Self.describeError(ClaudeAPIError.rateLimited(retryAfter: remaining), context: "fetch")
        scheduleNextPoll(after: remaining, jitter: false)
        return true
    }

    /// Halve the polling interval after a successful fetch instead of jumping
    /// straight back to baseInterval. The /api/oauth/usage endpoint frequently
    /// returns 429 again immediately when we drop back to the base interval
    /// after a single success, so we step down gradually.
    private func stepDownBackoff() {
        guard currentInterval > Self.baseInterval else { return }
        currentInterval = max(currentInterval / 2, Self.baseInterval)
        Log.coordinator.info("[\(self.profileID)] backoff step-down → \(self.currentInterval)s")
        scheduleNextPoll()
    }

    private static func describeError(_ error: Error, context: String) -> String {
        guard let apiError = error as? ClaudeAPIError else {
            return "Network error"
        }
        switch apiError {
        case .httpError(401), .tokenRefreshFailed(401):
            return "Session expired — run /login"
        case .tokenRefreshFailed(400):
            return "Token invalid — run /login"
        case .httpError(429), .rateLimited:
            return "Rate limited — retrying soon"
        case .httpError(let code), .tokenRefreshFailed(let code):
            return "HTTP \(code)"
        case .invalidResponse:
            return "Bad response"
        case .decodingError:
            return "Unexpected data format"
        case .invalidCredential:
            return "Invalid credential"
        }
    }

    private static func rateLimitDetails(for error: Error) -> (isRateLimited: Bool, retryAfter: TimeInterval?) {
        guard let apiError = error as? ClaudeAPIError else {
            return (false, nil)
        }

        switch apiError {
        case .httpError(429):
            return (true, nil)
        case .rateLimited(let retryAfter):
            return (true, retryAfter)
        default:
            return (false, nil)
        }
    }

    deinit {
        stopPolling()
    }
}
