import AppKit
import Observation
import OSLog

@MainActor
@Observable
final class UsageStore {
    nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Agentch", category: "usage")

    struct Entry: Identifiable {
        let provider: any UsageProvider
        var status: ProviderStatus = .loading
        var id: String { provider.id }
    }

    private(set) var entries: [Entry]
    private(set) var lastUpdated: Date?

    /// Providers the user turned on and actually has, in the configured order.
    var visibleEntries: [Entry] {
        entries.filter { isEnabled($0.id) && !$0.status.isNotConfigured }
    }

    /// Turned off in Settings; persisted so new providers start enabled.
    private var disabledIDs: Set<String> {
        didSet { UserDefaults.standard.set(Array(disabledIDs).sorted(), forKey: Self.disabledKey) }
    }
    private static let disabledKey = "disabledProviders"

    func isEnabled(_ id: String) -> Bool {
        !disabledIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        if enabled {
            disabledIDs.remove(id)
            refresh()
        } else {
            disabledIDs.insert(id)
        }
    }

    private var isRefreshing = false
    private var timer: Timer?

    /// Opening the panel refreshes stale data right away, so the background pace can be slow.
    /// Each refresh launches several CLIs, which cost far more than the app itself.
    private let refreshInterval: TimeInterval = 300
    private let staleAfter: TimeInterval = 30

    /// Why refreshing is on hold: the Mac is asleep, the displays are off or the screen is locked.
    private var pauseReasons: Set<String> = []

    init(providers: [any UsageProvider]) {
        entries = providers.map { Entry(provider: $0) }
        disabledIDs = Set(UserDefaults.standard.stringArray(forKey: Self.disabledKey) ?? [])
    }

    func startAutoRefresh() {
        refresh()
        scheduleTimer()
        observePauses()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // Lets macOS batch the wake-up with others.
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Nobody can see the panel while the Mac sleeps or is locked, so stop launching CLIs.
    private func observePauses() {
        let workspace = NSWorkspace.shared.notificationCenter
        let pairs: [(NotificationCenter, Notification.Name, Notification.Name, String)] = [
            (workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "sleep"),
            (workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "displays"),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"),
             Notification.Name("com.apple.screenIsUnlocked"), "locked")
        ]
        for (center, pause, resume, reason) in pairs {
            center.addObserver(forName: pause, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause(reason) }
            }
            center.addObserver(forName: resume, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume(reason) }
            }
        }
    }

    private func pause(_ reason: String) {
        pauseReasons.insert(reason)
        timer?.invalidate()
        timer = nil
        Self.log.info("Paused refreshing (\(reason, privacy: .public))")
    }

    private func resume(_ reason: String) {
        guard pauseReasons.remove(reason) != nil, pauseReasons.isEmpty else { return }
        Self.log.info("Resumed refreshing")
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < refreshInterval {
            // Data is still recent; wait for the next tick.
        } else {
            refresh()
        }
        scheduleTimer()
    }

    /// Refreshes when the panel opens, unless the data is still fresh.
    func refreshIfStale() {
        guard let lastUpdated else { return refresh() }
        if Date().timeIntervalSince(lastUpdated) > staleAfter { refresh() }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        // Disabled providers are not queried, so they never touch the Keychain.
        let providers = entries.map(\.provider).filter { isEnabled($0.id) }

        Task {
            let results = await withTaskGroup(of: (String, ProviderStatus).self) { group in
                for provider in providers {
                    group.addTask {
                        do {
                            let usage = try await provider.fetch()
                            let summary = usage.windows
                                .map { "\($0.label) \(Int($0.usedPercent))% → \($0.resetsAt?.description ?? "—")" }
                                .joined(separator: " | ")
                            Self.log.info("\(provider.id, privacy: .public): \(summary, privacy: .public)")
                            return (provider.id, .loaded(usage))
                        } catch let error as UsageError where error.isNotConfigured {
                            Self.log.info("\(provider.id, privacy: .public): not configured (\(error.message, privacy: .public))")
                            return (provider.id, .notConfigured(error.message))
                        } catch {
                            Self.log.error("\(provider.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                            return (provider.id, .failed(error.localizedDescription))
                        }
                    }
                }
                var collected: [String: ProviderStatus] = [:]
                for await (id, status) in group { collected[id] = status }
                return collected
            }

            for index in entries.indices {
                guard let status = results[entries[index].id] else { continue }
                // Keep the last good data if a refresh fails.
                if case .failed = status, case .loaded = entries[index].status { continue }
                entries[index].status = status
            }
            lastUpdated = Date()
            isRefreshing = false
        }
    }
}
