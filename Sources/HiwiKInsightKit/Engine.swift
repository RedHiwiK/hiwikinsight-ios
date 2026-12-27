import Foundation
import os

/// Session state is persisted to UserDefaults so that if the app is killed in the background,
/// the next launch can still emit `session.ended` for the previous session.
struct SessionState: Codable, Equatable {
    var id: String
    var startedAt: Date
    /// Accumulated foreground seconds (excluding the current foreground stretch).
    var foregroundSeconds: TimeInterval
    /// Start of the current foreground stretch; nil while in the background.
    var activeSince: Date?
    var lastBackground: Date?
    /// Time of the most recently recorded event. Used to approximate the session end when the
    /// process is killed in the foreground (crash / force quit).
    var lastActivity: Date?
    /// A delayed session.ended belongs to the installation channel that started it.
    var origin: [String: String]?
}

/// All state and I/O are serialized on this actor.
actor Engine {
    private let config: HiwiKInsightConfiguration
    private let queue: EventQueue
    private let transport: Transport
    private nonisolated(unsafe) let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let logger = Logger(subsystem: "HiwiKInsight", category: "engine")

    nonisolated let installID: String
    private(set) var session: SessionState?
    private var context: [String: String]
    private var enabled = true

    /// `session.started` is deferred so the app can report the launch source (widget / notification).
    private var pendingSessionStart: (id: String, at: Date)?
    private var pendingSource: String?
    private var pendingResume: (previous: SessionState, at: Date)?
    /// After the install id is first generated, `app.installed` waits for the AppTransaction result.
    private var pendingInstall = false
    /// Even a build that was already tested can subsequently ship to the App Store.
    private var awaitingEnvironment = false
    private let environmentScope: String
    private var retryEnvironment = false
    private static let originKeys: Set<String> = ["app_version", "build", "env", "env_source"]
    private var origin: [String: String]? {
        awaitingEnvironment ? nil : context.filter { Self.originKeys.contains($0.key) }
    }
    /// A backfill of the original download date is in flight; prevents concurrent requests on repeated foregrounding.
    private var acquisitionInFlight = false

    private var flushing = false
    private var retryAt: Date?
    private var backoffStep = 0
    private static let backoff: [TimeInterval] = [30, 120, 600, 3600]

    // Persisted UserDefaults keys. They intentionally keep the original "hiwik_insight." prefix
    // (pre-0.2.0 spelling) so existing installs keep their install_id and session state after
    // upgrading to the renamed SDK. Do not change them.
    private enum Key {
        static let installID = "hiwik_insight.install_id"
        static let installPending = "hiwik_insight.install_pending"
        static let session = "hiwik_insight.session"
        static let lastVersion = "hiwik_insight.last_version"
        static let lastSnapshotDay = "hiwik_insight.last_snapshot_day"
        /// Only a scoped sandbox result may serve as a fallback.
        static let environment = "hiwik_insight.env"
        static let environmentScope = "hiwik_insight.env_scope"
        /// `app.installed` was sent without an original download date; `app.acquired` is sent later.
        static let acquisitionPending = "hiwik_insight.acquisition_pending"
    }

    init(
        config: HiwiKInsightConfiguration,
        storageDirectory: URL,
        defaultsSuiteName: String?,
        transport: Transport,
        context: [String: String],
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.queue = EventQueue(directory: storageDirectory, capacity: config.maxQueuedEvents)
        self.transport = transport
        let defaults = defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.defaults = defaults
        var context = context
        // Pre-upgrade queue entries and interrupted lookups have no reliable origin.
        queue.resolvePendingOrigin(["env": "unknown"])
        let scope = [config.appKey, context["app_version"] ?? "", context["build"] ?? "", context["env"] ?? ""]
        self.environmentScope = scope.joined(separator: "|")
        if let fallback = context["env"], fallback != "xcode" {
            awaitingEnvironment = true
            if defaults.string(forKey: Key.environmentScope) == environmentScope,
               defaults.string(forKey: Key.environment) == "sandbox" {
                context["env"] = "sandbox"
            }
        }
        self.context = context
        self.now = now

        if let id = defaults.string(forKey: Key.installID) {
            installID = id
            pendingInstall = defaults.bool(forKey: Key.installPending)
        } else {
            installID = UUID().uuidString.lowercased()
            defaults.set(installID, forKey: Key.installID)
            defaults.set(true, forKey: Key.installPending)
            pendingInstall = true
        }
        if let data = defaults.data(forKey: Key.session),
           var s = try? JSONDecoder().decode(SessionState.self, from: data) {
            if s.origin == nil { s.origin = ["env": "unknown"] }
            // The previous process ended in the foreground (no did-enter-background notification):
            // mark it as backgrounded at the last activity time, otherwise didBecomeActive would
            // think we are still in the foreground and never start a new session.
            if let since = s.activeSince {
                let end = max(since, s.lastActivity ?? since)
                s.foregroundSeconds += end.timeIntervalSince(since)
                s.activeSince = nil
                s.lastBackground = end
                if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Key.session) }
            }
            session = s
        }
    }

    // MARK: - Launch

    /// Called once at launch: detects version changes. `app.installed` is sent by `resolveInstall`
    /// once the download date is known.
    func bootstrap(appVersion: String?) {
        let last = defaults.string(forKey: Key.lastVersion)
        if let appVersion, last != appVersion {
            if let last, !pendingInstall {
                record("app.updated", ["from": last, "to": appVersion])
            }
            defaults.set(appVersion, forKey: Key.lastVersion)
        }
    }

    func resolveInstall(originalDownload: Date?, status: String? = nil) {
        guard pendingInstall else { return }
        pendingInstall = false
        defaults.removeObject(forKey: Key.installPending)
        var params: [String: String] = [:]
        if let originalDownload { params["original_download_ts"] = String(originalDownload.millis) }
        if let status { params["at_status"] = status }
        if config.hasPriorUsage { params["prior_usage"] = "1" }
        record("app.installed", params)
        // StoreKit is often not ready on first launch (error: unknown); retry on each new session
        // and send app.acquired once the date is available.
        if originalDownload == nil, status != "skipped" {
            defaults.set(true, forKey: Key.acquisitionPending)
        }
    }

    /// Resolve the launch lookup and any pending acquisition together so a
    /// foreground notification cannot start a competing lookup.
    func resolveTransaction(_ result: DeviceInfo.AppTransactionResult) {
        let verified = result.status == "ok" && ["production", "sandbox", "xcode"].contains(result.env ?? "")
        if !verified, result.status.contains("unverified"), context["env"] == "production" {
            context["env"] = "unknown"
        }
        if verified, result.env == "production", !pendingInstall,
           defaults.string(forKey: Key.environment) == "sandbox" {
            defaults.set(true, forKey: Key.acquisitionPending)
        }
        resolveEnvironment(verified ? result.env : nil)
        let date = verified ? result.originalDownload : nil
        resolveAcquisition(originalDownload: date, status: result.status)
        resolveInstall(originalDownload: date, status: result.status)
    }

    func resolveEnvironment(_ env: String?) {
        guard context["env"] != "xcode" else { return }
        if let env, ["production", "sandbox", "xcode"].contains(env) {
            context["env"] = env
            context["env_source"] = "app_transaction"
            defaults.set(env, forKey: Key.environment)
            defaults.set(environmentScope, forKey: Key.environmentScope)
        }
        retryEnvironment = context["env_source"] == nil && context["env"] != nil
        guard awaitingEnvironment else { return }
        awaitingEnvironment = false
        if let origin {
            let split = splitResumedSessionIfNeeded(origin)
            queue.resolvePendingOrigin(origin, split: split)
            if var s = session, s.origin == nil {
                s.origin = origin
                setSession(s)
            }
        }
        Task { await self.flush() }
    }

    /// A failed environment lookup needs a retry even on an existing install
    /// whose original download date was already reported.
    func claimAcquisitionAttempt() -> Bool {
        guard enabled, !acquisitionInFlight, context["env"] != "xcode",
              !awaitingEnvironment || retryEnvironment,
              retryEnvironment || defaults.bool(forKey: Key.acquisitionPending) else { return false }
        acquisitionInFlight = true
        if retryEnvironment { awaitingEnvironment = true }
        return true
    }

    func resolveAcquisition(originalDownload: Date?, status: String) {
        acquisitionInFlight = false
        guard let originalDownload, defaults.bool(forKey: Key.acquisitionPending) else { return }
        defaults.removeObject(forKey: Key.acquisitionPending)
        record("app.acquired", ["original_download_ts": String(originalDownload.millis), "at_status": status])
    }

    func updateContext(_ values: [String: String]) {
        context.merge(values) { _, new in new }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        if !value {
            queue.removeAll()
            pendingSessionStart = nil
        }
    }

    // MARK: - Events

    func record(_ name: String, _ params: [String: String] = [:], at date: Date? = nil) {
        guard enabled else { return }
        let event = QueuedEvent(
            id: UUID().uuidString.lowercased(),
            name: name,
            ts: (date ?? now()).millis,
            session: session?.id,
            params: Limits.sanitize(params),
            origin: name == "session.ended" ? session?.origin : origin
        )
        queue.append(event)
        if var s = session, s.activeSince != nil {
            let activity = Date(timeIntervalSince1970: TimeInterval(event.ts) / 1000)
            s.lastActivity = max(activity, s.lastActivity ?? activity)
            setSession(s)
        }
        if config.debugLogging { logger.debug("\(name, privacy: .public) \(params, privacy: .public)") }
        if queue.count >= config.flushThreshold {
            Task { await self.flush() }
        }
    }

    // MARK: - Sessions

    /// Claim the lookup in the same actor turn that opens the session, even
    /// when the launch source window is zero and the first event flushes.
    func activateAndClaimLookup() -> Bool {
        didBecomeActive() && claimAcquisitionAttempt()
    }

    /// A quick relaunch may resume a previous session before StoreKit returns.
    /// Split at the original boundary and move only this launch's pending events.
    private func splitResumedSessionIfNeeded(_ origin: [String: String]) -> (old: String, new: String)? {
        defer { pendingResume = nil }
        guard let (previous, at) = pendingResume, var current = session,
              current.id == previous.id, previous.origin?["env"] != origin["env"] else { return nil }
        session = previous
        endSession(previous, at: previous.lastBackground ?? at)
        current.id = UUID().uuidString.lowercased()
        current.startedAt = at
        current.foregroundSeconds = max(0, current.foregroundSeconds - previous.foregroundSeconds)
        current.origin = origin
        setSession(current)
        record("session.started", ["source": "icon"], at: at)
        return (previous.id, current.id)
    }

    private func endSession(_ old: SessionState, at end: Date) {
        record("session.ended", ["duration_s": String(Int(old.foregroundSeconds.rounded()))], at: end)
    }

    /// Returns true if a new session was started.
    @discardableResult
    func didBecomeActive() -> Bool {
        let t = now()
        if var s = session, s.activeSince == nil, let bg = s.lastBackground,
           awaitingEnvironment || s.origin?["env"] == context["env"],
           t.timeIntervalSince(bg) < config.sessionTimeout {
            if awaitingEnvironment, s.origin != nil, pendingResume == nil { pendingResume = (s, t) }
            s.activeSince = t
            s.lastBackground = nil
            setSession(s)
            return false
        }
        if session?.activeSince != nil { return false }  // Already in the foreground (duplicate notification).

        if let old = session {
            endSession(old, at: old.lastBackground ?? t)
        }
        if enabled, retryEnvironment { awaitingEnvironment = true }
        let s = SessionState(id: UUID().uuidString.lowercased(), startedAt: t, foregroundSeconds: 0,
                             activeSince: t, origin: origin)
        setSession(s)
        pendingSessionStart = (s.id, t)
        pendingSource = nil
        if config.launchSourceWindow <= 0 {
            emitPendingSessionStart()
        } else {
            let window = config.launchSourceWindow
            Task {
                try? await Task.sleep(for: .seconds(window))
                self.emitPendingSessionStart()
            }
        }
        return true
    }

    func didEnterBackground() {
        emitPendingSessionStart()
        guard var s = session, let since = s.activeSince else { return }
        let t = now()
        s.foregroundSeconds += max(0, t.timeIntervalSince(since))
        s.activeSince = nil
        s.lastBackground = t
        setSession(s)
    }

    /// Called when the app is opened from an external entry point such as a widget or notification.
    func setLaunchSource(_ source: String) {
        if pendingSessionStart != nil {
            pendingSource = source
        } else {
            record("app.opened", ["source": source])
        }
    }

    func emitPendingSessionStart() {
        guard let pending = pendingSessionStart, pending.id == session?.id else {
            pendingSessionStart = nil
            return
        }
        pendingSessionStart = nil
        record("session.started", ["source": pendingSource ?? "icon"], at: pending.at)
        pendingSource = nil
    }

    /// Whether no snapshot has been sent yet for the current local calendar day. When this returns
    /// true the caller must send `user.snapshot`.
    func claimDailySnapshot(calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let c = calendar.dateComponents([.year, .month, .day], from: now())
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        guard defaults.string(forKey: Key.lastSnapshotDay) != day else { return false }
        defaults.set(day, forKey: Key.lastSnapshotDay)
        return true
    }

    private func setSession(_ s: SessionState) {
        session = s
        if let data = try? JSONEncoder().encode(s) { defaults.set(data, forKey: Key.session) }
    }

    // MARK: - Sending

    func flush() async {
        guard enabled, !awaitingEnvironment, !flushing, !queue.isEmpty else { return }
        if let retryAt, now() < retryAt { return }
        flushing = true
        defer { flushing = false }

        while enabled, !awaitingEnvironment, !queue.isEmpty {
            var events = queue.peek(Limits.batchSize)
            var batchContext = context.filter { !Self.originKeys.contains($0.key) }
            batchContext.merge(events.first?.origin ?? ["env": "unknown"]) { _, new in new }
            for i in events.indices { events[i].origin = nil }
            let batch = Batch(app: config.appKey, installID: installID, sentAt: now().millis,
                              context: batchContext, events: events)
            guard let body = try? JSONEncoder().encode(batch) else {
                queue.remove(ids: Set(events.map(\.id)))
                continue
            }
            let result = await transport.send(body)
            switch result {
            case .accepted:
                queue.remove(ids: Set(events.map(\.id)))
                backoffStep = 0
                retryAt = nil
            case .rejected(let status):
                logger.error("batch rejected: \(status)")
                queue.remove(ids: Set(events.map(\.id)))
            case .retry:
                retryAt = now().addingTimeInterval(Self.backoff[min(backoffStep, Self.backoff.count - 1)])
                backoffStep += 1
                return
            }
        }
    }

    var queuedEvents: [QueuedEvent] { queue.events }
}
