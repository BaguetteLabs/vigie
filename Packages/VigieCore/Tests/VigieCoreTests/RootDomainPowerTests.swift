import Foundation
import ModuleKit
import Synchronization
import Testing

@testable import VigieCore

/// A root power domain port that delivers messages by hand and records the answers.
final class FakeRootDomainPort: RootDomainPort {
    private struct State {
        var handler: (@Sendable (RootDomainMessage, Int) -> Void)?
        var allowed: [Int] = []
        var cancelled: [Int] = []
        var registrations = 0
        var deregistrations = 0
    }

    private let state = Mutex(State())
    private let accepts: Bool

    init(accepts: Bool = true) { self.accepts = accepts }

    var allowed: [Int] { state.withLock { $0.allowed } }
    var cancelled: [Int] { state.withLock { $0.cancelled } }
    var registrations: Int { state.withLock { $0.registrations } }
    var deregistrations: Int { state.withLock { $0.deregistrations } }

    func register(_ handler: @escaping @Sendable (RootDomainMessage, Int) -> Void) -> Bool {
        state.withLock {
            $0.registrations += 1
            if accepts { $0.handler = handler }
        }
        return accepts
    }

    func allowPowerChange(token: Int) { state.withLock { $0.allowed.append(token) } }
    func cancelPowerChange(token: Int) { state.withLock { $0.cancelled.append(token) } }
    func deregister() { state.withLock { $0.deregistrations += 1 } }

    func deliver(_ message: RootDomainMessage, token: Int) {
        let handler = state.withLock { $0.handler }
        handler?(message, token)
    }
}

/// A pause the test releases by hand, so the 2 s bound is checked without a real clock.
final class GatedWait: Sendable {
    private let state = Mutex((waits: [Duration](), continuations: [CheckedContinuation<Void, Never>]()))

    var waits: [Duration] { state.withLock { $0.waits } }

    func wait(_ duration: Duration) async {
        await withCheckedContinuation { continuation in
            state.withLock {
                $0.waits.append(duration)
                $0.continuations.append(continuation)
            }
        }
    }

    func releaseAll() {
        let all = state.withLock { state in
            let all = state.continuations
            state.continuations = []
            return all
        }
        for continuation in all { continuation.resume() }
    }
}

@Suite struct RootDomainPowerTests {
    struct Setup {
        let power: CorePowerService
        let port: FakeRootDomainPort
        let hold: Flag
        let warn: Flag
        let gate: GatedWait
    }

    static func setup(hold: Bool = true, warn: Bool = true, accepts: Bool = true) -> Setup {
        let port = FakeRootDomainPort(accepts: accepts)
        let holdFlag = Flag(hold)
        let warnFlag = Flag(warn)
        let gate = GatedWait()
        let power = CorePowerService(
            isEnabled: { holdFlag.isOn }, activities: FakeIdleSleepActivities(),
            notificationCenter: NotificationCenter(), rootDomain: port,
            warnsBeforeSleep: { warnFlag.isOn }, wait: { await gate.wait($0) })
        power.startRootDomain()
        return Setup(power: power, port: port, hold: holdFlag, warn: warnFlag, gate: gate)
    }

    static func firstEvents(_ stream: AsyncStream<SleepWakeEvent>, count: Int) async -> [SleepWakeEvent] {
        var events: [SleepWakeEvent] = []
        for await event in stream {
            events.append(event)
            if events.count == count { break }
        }
        return events
    }

    @Test func registersOnceAndDeregistersOnDeinit() {
        var s: Setup? = Self.setup()
        _ = s?.power.startRootDomain()
        #expect(s?.port.registrations == 1)
        let port = s?.port
        s = nil
        #expect(port?.deregistrations == 1)
    }

    @Test func aRefusedRegistrationLeavesTheActivityWorking() {
        let s = Self.setup(accepts: false)
        #expect(!s.power.startRootDomain())
        let token = s.power.preventIdleSleep(reason: "r")
        #expect(s.power.isPreventingIdleSleep)
        token.cancel()
    }

    @Test func canSystemSleepIsVetoedWhileHoldingAndWorking() {
        let s = Self.setup()
        let token = s.power.preventIdleSleep(reason: "r")
        s.port.deliver(.canSystemSleep, token: 11)
        #expect(s.port.cancelled == [11])
        #expect(s.port.allowed.isEmpty)
        token.cancel()
    }

    @Test func canSystemSleepIsAllowedWithoutAWorkingSession() {
        let s = Self.setup()
        s.port.deliver(.canSystemSleep, token: 12)
        #expect(s.port.allowed == [12])
        #expect(s.port.cancelled.isEmpty)
    }

    @Test func canSystemSleepIsAllowedWhenTheSettingIsOff() {
        let s = Self.setup(hold: false)
        let token = s.power.preventIdleSleep(reason: "r")
        s.port.deliver(.canSystemSleep, token: 13)
        #expect(s.port.allowed == [13])
        #expect(s.port.cancelled.isEmpty)
        token.cancel()
    }

    @Test func deregisteringDuringTheGraceWindowStillAcknowledgesOnce() async throws {
        var s: Setup? = Self.setup()
        let token = s?.power.preventIdleSleep(reason: "r")
        let port = try #require(s?.port)
        let gate = try #require(s?.gate)
        let stream = try #require(s?.power.sleepWake)
        s?.port.deliver(.systemWillSleep, token: 33)
        _ = await Self.firstEvents(stream, count: 1)
        for _ in 0..<200 where gate.waits.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(port.allowed.isEmpty)

        token?.cancel()
        s = nil  // the service goes away inside the window: deregisters
        #expect(port.allowed == [33])
        #expect(port.deregistrations == 1)

        gate.releaseAll()
        try await Task.sleep(for: .milliseconds(50))
        #expect(port.allowed == [33])  // exactly one answer per message
    }

    @Test func willNotSleepAndWakeMessagesAreNotAnswered() {
        let s = Self.setup()
        let token = s.power.preventIdleSleep(reason: "r")
        for message in [RootDomainMessage.systemWillNotSleep, .wake, .other] { s.port.deliver(message, token: 1) }
        #expect(s.port.allowed.isEmpty)
        #expect(s.port.cancelled.isEmpty)
        token.cancel()
    }

    @Test func aForcedSleepWithAWorkingSessionWarnsThenAllowsWithinTheBound() async throws {
        let s = Self.setup()
        let token = s.power.preventIdleSleep(reason: "r")
        let stream = s.power.sleepWake
        s.port.deliver(.systemWillSleep, token: 21)
        // The warning is out before the answer; the answer waits for the grace only.
        #expect(s.port.allowed.isEmpty)
        let events = await Self.firstEvents(stream, count: 1)
        #expect(events == [.willSleepWarning(cause: .forced)])
        for _ in 0..<200 where s.gate.waits.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let grace = try #require(s.gate.waits.first)
        #expect(grace <= .seconds(2))
        s.gate.releaseAll()
        for _ in 0..<200 where s.port.allowed.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(s.port.allowed == [21])
        #expect(s.port.cancelled.isEmpty)
        token.cancel()
    }

    @Test func willSleepAfterAnAllowedCanSleepIsIdleAndAnsweredAtOnce() async {
        let s = Self.setup(hold: false)
        let token = s.power.preventIdleSleep(reason: "r")
        let stream = s.power.sleepWake
        s.port.deliver(.canSystemSleep, token: 30)
        s.port.deliver(.systemWillSleep, token: 31)
        #expect(s.port.allowed == [30, 31])
        let events = await Self.firstEvents(stream, count: 1)
        #expect(events == [.willSleepWarning(cause: .idle)])
        token.cancel()
    }

    @Test func willSleepAfterAVetoIsForcedAgain() async {
        let s = Self.setup()
        let token = s.power.preventIdleSleep(reason: "r")
        let stream = s.power.sleepWake
        s.port.deliver(.canSystemSleep, token: 40)
        s.port.deliver(.systemWillNotSleep, token: 0)
        s.port.deliver(.systemWillSleep, token: 41)
        let events = await Self.firstEvents(stream, count: 1)
        #expect(events == [.willSleepWarning(cause: .forced)])
        s.gate.releaseAll()
        token.cancel()
    }

    @Test func noWorkingSessionAcknowledgesAtOnceWithoutAWarning() {
        let s = Self.setup()
        _ = s.power.sleepWake
        s.port.deliver(.systemWillSleep, token: 50)
        #expect(s.port.allowed == [50])
        #expect(s.gate.waits.isEmpty)
    }

    @Test func warningsOffAcknowledgesAtOnce() {
        let s = Self.setup(warn: false)
        let token = s.power.preventIdleSleep(reason: "r")
        _ = s.power.sleepWake
        s.port.deliver(.systemWillSleep, token: 51)
        #expect(s.port.allowed == [51])
        #expect(s.gate.waits.isEmpty)
        token.cancel()
    }

    @Test func noSubscriberAcknowledgesAtOnce() {
        let s = Self.setup()
        let token = s.power.preventIdleSleep(reason: "r")
        s.port.deliver(.systemWillSleep, token: 52)
        #expect(s.port.allowed == [52])
        token.cancel()
    }
}
