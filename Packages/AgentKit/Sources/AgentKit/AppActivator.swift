import AppKit

/// How an activation is requested (the app-level fallback and the post-script raise).
public struct AppActivationOptions: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Also bring every window of the app forward (`NSApplication.ActivationOptions.activateAllWindows`). Leave it
    /// out after a script that already raised one window, so the raise is not reordered.
    public static let raiseAllWindows = AppActivationOptions(rawValue: 1 << 0)
    /// macOS 14+ cooperative activation: this app yields its activation to the target first
    /// (`NSApplication.yieldActivation(to:)`), the supported way to hand focus to another app.
    public static let cooperative = AppActivationOptions(rawValue: 1 << 1)
}

/// Brings an app to the front without Apple Events, so the app-level focus fallback (SPEC §14.1) works even
/// when Automation is denied. Injected so tests never activate an app.
public protocol AppActivating: Sendable {
    /// Activates the first running app among `bundleIDs`, or launches the first installed one. Returns false
    /// when none is running or installed.
    @discardableResult
    func activate(bundleIDs: [String]) async -> Bool

    /// Like ``activate(bundleIDs:)`` with explicit options. The default ignores them.
    @discardableResult
    func activate(bundleIDs: [String], options: AppActivationOptions) async -> Bool
}

extension AppActivating {
    @discardableResult
    public func activate(bundleIDs: [String], options: AppActivationOptions) async -> Bool {
        await activate(bundleIDs: bundleIDs)
    }
}

/// The production `AppActivating`, backed by `NSRunningApplication` / `NSWorkspace`.
public struct WorkspaceAppActivator: AppActivating {
    public init() {}

    @discardableResult
    public func activate(bundleIDs: [String]) async -> Bool {
        await activate(bundleIDs: bundleIDs, options: [])
    }

    @discardableResult
    public func activate(bundleIDs: [String], options: AppActivationOptions) async -> Bool {
        let running: Bool = await MainActor.run {
            for bundleID in bundleIDs {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    if options.contains(.cooperative) { NSApplication.shared.yieldActivation(to: app) }
                    guard options.contains(.raiseAllWindows) else { return app.activate() }
                    return app.activate(options: [.activateAllWindows])
                }
            }
            return false
        }
        if running { return true }
        let url: URL? = await MainActor.run {
            bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        }
        guard let url else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return true
        } catch {
            return false
        }
    }
}
