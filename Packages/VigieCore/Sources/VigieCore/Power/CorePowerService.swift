import AppKit
import Foundation
import IOKit.pwr_mgt
import ModuleKit
import Synchronization

/// Begins and ends the system activity that keeps the Mac from idle-sleeping. The test seam of
/// ``CorePowerService``; production uses ``ProcessInfoIdleSleepActivities``.
public protocol IdleSleepActivities: Sendable {
    func begin(reason: String) -> IdleSleepActivity
    func end(_ activity: IdleSleepActivity)
}

/// An activity returned by `ProcessInfo.beginActivity`, carried across isolation domains. The object is only
/// handed back to `endActivity(_:)`.
public struct IdleSleepActivity: @unchecked Sendable {
    public let object: any NSObjectProtocol

    public init(_ object: any NSObjectProtocol) {
        self.object = object
    }
}

/// `ProcessInfo.beginActivity(options: [.idleSystemSleepDisabled], reason:)`. Prevents idle sleep only: closing
/// the lid or choosing Sleep still sleeps the Mac (PRD FR-19).
public struct ProcessInfoIdleSleepActivities: IdleSleepActivities {
    public init() {}

    public func begin(reason: String) -> IdleSleepActivity {
        IdleSleepActivity(ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: reason))
    }

    public func end(_ activity: IdleSleepActivity) {
        ProcessInfo.processInfo.endActivity(activity.object)
    }
}

/// A message of the IOKit root power domain (`IORegisterForSystemPower`), reduced to the ones Vigie reads.
public enum RootDomainMessage: Sendable, Equatable {
    /// `kIOMessageCanSystemSleep`: idle sleep is pondered; answer allow or cancel.
    case canSystemSleep
    /// `kIOMessageSystemWillSleep`: a sleep that cannot be refused has started; answer allow.
    case systemWillSleep
    /// `kIOMessageSystemWillNotSleep`: a veto held. No answer.
    case systemWillNotSleep
    /// `kIOMessageSystemWillPowerOn` / `kIOMessageSystemHasPoweredOn`. No answer.
    case wake
    /// Any other message. No answer.
    case other
}

/// The root power domain registration, the test seam of ``CorePowerService`` (Story 4.15, AD-19). Production uses
/// ``IOKitRootDomainPort``; tests use a fake that delivers messages by hand.
public protocol RootDomainPort: Sendable {
    /// Starts delivering messages. `token` is what `allowPowerChange` / `cancelPowerChange` take back. Returns
    /// false when the registration failed.
    func register(_ handler: @escaping @Sendable (RootDomainMessage, _ token: Int) -> Void) -> Bool
    /// `IOAllowPowerChange`.
    func allowPowerChange(token: Int)
    /// `IOCancelPowerChange`. Only meaningful for `canSystemSleep`.
    func cancelPowerChange(token: Int)
    /// Ends the registration.
    func deregister()
}

/// `IORegisterForSystemPower` on a private dispatch queue. The only IOKit root-domain registration in the
/// process (AD-19); no entitlement, no permission (`docs/decisions/pre-sleep-warning.md`).
public final class IOKitRootDomainPort: RootDomainPort, @unchecked Sendable {
    private struct Registration: @unchecked Sendable {
        var connection: io_connect_t = 0
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        var handler: (@Sendable (RootDomainMessage, Int) -> Void)?
    }

    // `iokit_common_msg(x)` is `0xE0000000 | x`; the C macros do not import into Swift.
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let systemWillNotSleep: UInt32 = 0xE000_0290
    private static let systemHasPoweredOn: UInt32 = 0xE000_0300
    private static let systemWillPowerOn: UInt32 = 0xE000_0320

    private let state = Mutex(Registration())
    private let queue = DispatchQueue(label: "app.vigie.root-domain-power", qos: .userInitiated)

    public init() {}

    deinit { deregister() }

    public func register(_ handler: @escaping @Sendable (RootDomainMessage, Int) -> Void) -> Bool {
        let refcon = Unmanaged.passRetained(self).toOpaque()
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let connection = IORegisterForSystemPower(
            refcon, &port,
            { refcon, _, messageType, argument in
                guard let refcon else { return }
                let owner = Unmanaged<IOKitRootDomainPort>.fromOpaque(refcon).takeUnretainedValue()
                owner.deliver(messageType, token: Int(bitPattern: argument))
            }, &notifier)
        guard connection != 0, let port else {
            Unmanaged<IOKitRootDomainPort>.fromOpaque(refcon).release()
            return false
        }
        state.withLock {
            $0.connection = connection
            $0.port = port
            $0.notifier = notifier
            $0.handler = handler
        }
        IONotificationPortSetDispatchQueue(port, queue)
        return true
    }

    public func allowPowerChange(token: Int) {
        let connection = state.withLock { $0.connection }
        if connection != 0 { IOAllowPowerChange(connection, token) }
    }

    public func cancelPowerChange(token: Int) {
        let connection = state.withLock { $0.connection }
        if connection != 0 { IOCancelPowerChange(connection, token) }
    }

    public func deregister() {
        let old = state.withLock { state in
            let old = state
            state = Registration()
            return old
        }
        guard let port = old.port else { return }
        var notifier = old.notifier
        IODeregisterForSystemPower(&notifier)
        IOServiceClose(old.connection)
        IONotificationPortDestroy(port)
        // Balances `passRetained` in `register`.
        Unmanaged.passUnretained(self).release()
    }

    private func deliver(_ type: UInt32, token: Int) {
        let message: RootDomainMessage =
            switch type {
            case Self.canSystemSleep: .canSystemSleep
            case Self.systemWillSleep: .systemWillSleep
            case Self.systemWillNotSleep: .systemWillNotSleep
            case Self.systemWillPowerOn, Self.systemHasPoweredOn: .wake
            default: .other
            }
        guard let handler = state.withLock({ $0.handler }) else { return }
        handler(message, token)
    }
}

/// The `systemWillSleep` messages that wait out the warning grace and have not been acknowledged yet. A token leaves
/// the set exactly once, so the delayed answer and the one sent on deregister never both reach `IOAllowPowerChange`.
final class PendingPowerAcknowledgements: Sendable {
    private let tokens = Mutex<[Int]>([])

    func add(_ token: Int) { tokens.withLock { $0.append(token) } }

    /// True when `token` was still waiting (and now is not).
    func take(_ token: Int) -> Bool {
        tokens.withLock { tokens in
            guard let index = tokens.firstIndex(of: token) else { return false }
            tokens.remove(at: index)
            return true
        }
    }

    func takeAll() -> [Int] {
        tokens.withLock { tokens in
            let all = tokens
            tokens = []
            return all
        }
    }
}

/// `context.power` (Story 4.12, AD-19, AD-5).
///
/// Keep-awake: every `preventIdleSleep(reason:)` call is a request; while at least one request is open **and**
/// `[general] prevent_idle_sleep` is on, the service holds exactly one system activity
/// (`.idleSystemSleepDisabled`). With the setting off a request is accepted but inert: the returned token is
/// valid and cancelling it is harmless, and no activity is begun. The setting is re-read on every request and
/// release, and on ``settingChanged()`` (App assembly calls it when the key changes), so turning the setting on
/// while a request is open begins the activity, and turning it off ends it. Cancelling a token twice is a no-op.
/// The activity also ends when the service is deallocated.
///
/// Sleep/wake: `sleepWake` yields `.willSleep` and `.didWake` from `NSWorkspace.shared.notificationCenter`
/// (`willSleepNotification`, `didWakeNotification`). Each access returns a new stream with its own observers,
/// removed when the stream ends. The wake time is when the event is received; `SleepWakeEvent.didWake` carries
/// no date.
///
/// Root domain (Story 4.15): the service owns the process's one `IORegisterForSystemPower` registration, through a
/// ``RootDomainPort``. `kIOMessageCanSystemSleep` is vetoed (`IOCancelPowerChange`) only while `[modules."agents.sessions"]
/// hold_idle_sleep` is on and a request is open, and allowed otherwise; it backs up the activity for the moments it
/// is not yet in place. `kIOMessageSystemWillSleep` always ends in `IOAllowPowerChange`: at once, or, when a request
/// is open and warnings are on, after ``warningGrace`` (well under the 2 s bound and the 30 s system timeout) so the
/// module can post `.willSleepWarning(cause:)` first. The cause is `.idle` when the message follows an allowed
/// `CanSystemSleep`, else `.forced`. Wake and `WillNotSleep` messages are never answered.
///
/// One instance per launch; module contexts wrap it with their `RegistrationTracker` (``TrackedPowerService``)
/// so a module's requests end when it stops.
public final class CorePowerService: PowerService {
    /// The longest the service waits before `IOAllowPowerChange` for a warned sleep (Story 4.15: within 2 s).
    public static let warningGrace: Duration = .milliseconds(500)

    private struct State {
        var requests: [UUID: String] = [:]
        var activity: IdleSleepActivity?
        var warningStreams: [UUID: AsyncStream<SleepWakeEvent>.Continuation] = [:]
        /// The last `CanSystemSleep` was allowed and no `WillNotSleep` has followed.
        var idleSleepAllowed = false
        var rootDomainRegistered = false
    }

    private let state = Mutex(State())
    private let isEnabled: @Sendable () -> Bool
    private let activities: any IdleSleepActivities
    private let notificationCenter: NotificationCenter
    private let rootDomain: (any RootDomainPort)?
    private let warnsBeforeSleep: @Sendable () -> Bool
    private let wait: @Sendable (Duration) async -> Void
    private let pendingAcknowledgements = PendingPowerAcknowledgements()

    /// - Parameters:
    ///   - isEnabled: reads `[modules."agents.sessions"] hold_idle_sleep`.
    ///   - activities: the system activity seam.
    ///   - notificationCenter: where sleep and wake are observed; defaults to `NSWorkspace.shared.notificationCenter`.
    ///   - rootDomain: the root power domain registration; nil registers nothing (no veto, no warning).
    ///   - warnsBeforeSleep: reads `warn_before_sleep`.
    ///   - wait: the pause before a warned sleep is acknowledged; tests pass an instant one.
    public init(
        isEnabled: @escaping @Sendable () -> Bool,
        activities: any IdleSleepActivities = ProcessInfoIdleSleepActivities(),
        notificationCenter: NotificationCenter? = nil,
        rootDomain: (any RootDomainPort)? = nil,
        warnsBeforeSleep: @escaping @Sendable () -> Bool = { true },
        wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.isEnabled = isEnabled
        self.activities = activities
        self.notificationCenter = notificationCenter ?? NSWorkspace.shared.notificationCenter
        self.rootDomain = rootDomain
        self.warnsBeforeSleep = warnsBeforeSleep
        self.wait = wait
    }

    /// Registers with the root power domain (once). Returns whether it is registered; false without a port or when
    /// the system refused (the keep-awake activity still works, only the veto and the warning are lost).
    @discardableResult
    public func startRootDomain() -> Bool {
        guard let rootDomain else { return false }
        if state.withLock({ $0.rootDomainRegistered }) { return true }
        let registered = rootDomain.register { [weak self] message, token in
            self?.handle(message, token: token)
        }
        state.withLock { $0.rootDomainRegistered = registered }
        return registered
    }

    deinit {
        // Answer the sleeps that still wait out the grace while the connection is open: after it closes the
        // system would wait for its 30 s timeout.
        if let rootDomain {
            for token in pendingAcknowledgements.takeAll() { rootDomain.allowPowerChange(token: token) }
        }
        rootDomain?.deregister()
        if let activity = state.withLock({ $0.activity }) { activities.end(activity) }
    }

    public func preventIdleSleep(reason: String) -> RegistrationToken {
        let id = UUID()
        state.withLock { $0.requests[id] = reason }
        reconcile()
        return RegistrationToken(id: id) { [weak self] in
            guard let self else { return }
            let removed = self.state.withLock { $0.requests.removeValue(forKey: id) != nil }
            if removed { self.reconcile() }
        }
    }

    /// Re-reads the setting and begins or ends the activity to match.
    public func settingChanged() {
        reconcile()
    }

    /// True while the system activity is held.
    public var isPreventingIdleSleep: Bool { state.withLock { $0.activity != nil } }

    /// Open requests, whether or not the setting lets them hold the activity.
    public var openRequests: Int { state.withLock { $0.requests.count } }

    /// Answers one root domain message (see the type comment). Runs on the port's queue.
    func handle(_ message: RootDomainMessage, token: Int) {
        guard let rootDomain else { return }
        switch message {
        case .canSystemSleep:
            let veto = isEnabled() && state.withLock { !$0.requests.isEmpty }
            state.withLock { $0.idleSleepAllowed = !veto }
            if veto { rootDomain.cancelPowerChange(token: token) } else { rootDomain.allowPowerChange(token: token) }
        case .systemWillSleep:
            let (cause, working, streams) = state.withLock { state in
                let cause: SleepCause = state.idleSleepAllowed ? .idle : .forced
                state.idleSleepAllowed = false
                return (cause, !state.requests.isEmpty, Array(state.warningStreams.values))
            }
            guard working, !streams.isEmpty, warnsBeforeSleep() else {
                rootDomain.allowPowerChange(token: token)
                return
            }
            for stream in streams { stream.yield(.willSleepWarning(cause: cause)) }
            guard cause == .forced else {
                rootDomain.allowPowerChange(token: token)
                return
            }
            // Gives the module a moment to post the peek; the sleep is never held longer than `warningGrace`.
            let wait = wait
            let grace = Self.warningGrace
            let pending = pendingAcknowledgements
            pending.add(token)
            Task { [rootDomain] in
                await wait(grace)
                if pending.take(token) { rootDomain.allowPowerChange(token: token) }
            }
        case .systemWillNotSleep:
            state.withLock { $0.idleSleepAllowed = false }
        case .wake, .other:
            break
        }
    }

    public var sleepWake: AsyncStream<SleepWakeEvent> {
        let center = notificationCenter
        let (stream, continuation) = AsyncStream<SleepWakeEvent>.makeStream()
        let id = UUID()
        state.withLock { $0.warningStreams[id] = continuation }
        let sleep = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { _ in continuation.yield(.willSleep) }
        let wake = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { _ in continuation.yield(.didWake) }
        let pair = ObserverPair(sleep: sleep, wake: wake)
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.warningStreams.removeValue(forKey: id) }
            center.removeObserver(pair.sleep)
            center.removeObserver(pair.wake)
        }
        return stream
    }

    private func reconcile() {
        let wanted = isEnabled()
        // Decide and swap under the lock; call the system outside it.
        enum Step {
            case none
            case begin(String)
            case end(IdleSleepActivity)
        }
        let step: Step = state.withLock { state in
            let hold = wanted && !state.requests.isEmpty
            if hold, state.activity == nil {
                let reason = state.requests.values.sorted().first ?? ""
                return .begin(reason)
            }
            if !hold, let activity = state.activity {
                state.activity = nil
                return .end(activity)
            }
            return .none
        }
        switch step {
        case .none:
            break
        case .end(let activity):
            activities.end(activity)
        case .begin(let reason):
            let activity = activities.begin(reason: reason)
            let extra: IdleSleepActivity? = state.withLock { state in
                // A concurrent call may have begun one, or the last request may have gone meanwhile.
                guard state.activity == nil, !state.requests.isEmpty else { return activity }
                state.activity = activity
                return nil
            }
            if let extra { activities.end(extra) }
        }
    }
}

/// The two observer tokens of one `sleepWake` stream; only passed to `removeObserver(_:)`.
private final class ObserverPair: @unchecked Sendable {
    let sleep: any NSObjectProtocol
    let wake: any NSObjectProtocol

    init(sleep: any NSObjectProtocol, wake: any NSObjectProtocol) {
        self.sleep = sleep
        self.wake = wake
    }
}

/// A module's view of the launch's ``CorePowerService``: its requests are tracked, so they end when it stops.
struct TrackedPowerService: PowerService {
    let base: any PowerService
    let tracker: RegistrationTracker

    func preventIdleSleep(reason: String) -> RegistrationToken {
        tracker.track(base.preventIdleSleep(reason: reason))
    }

    var sleepWake: AsyncStream<SleepWakeEvent> { base.sleepWake }
}
