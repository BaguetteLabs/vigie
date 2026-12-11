import AppKit

/// Whether an app is installed, by bundle id. The seam over `NSWorkspace` so tests never look at the machine.
public protocol InstalledAppChecking: Sendable {
    func isInstalled(bundleID: String) -> Bool
}

/// The production `InstalledAppChecking`, backed by Launch Services.
public struct WorkspaceInstalledApps: InstalledAppChecking {
    public init() {}

    public func isInstalled(bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }
}
