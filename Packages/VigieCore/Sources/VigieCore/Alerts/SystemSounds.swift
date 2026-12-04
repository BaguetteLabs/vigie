import Foundation
import UniformTypeIdentifiers
import Wire

/// The macOS alert sounds found on this Mac (`system:<name>` values).
///
/// Vigie reads this folder at runtime and never copies or ships its files: they belong to Apple and cannot be
/// redistributed under the GPL (`docs/decisions/sounds-picker.md`). The folder is injected so tests use a temp one.
public struct SystemSoundLibrary: Sendable {
    public let directory: URL

    public init(directory: URL = AppEnvironment.systemSoundsDirectory) {
        self.directory = directory
    }

    public static let macOS = SystemSoundLibrary()

    /// Display names (file name without extension) of the audio files in the folder, sorted; empty when the folder
    /// is missing or unreadable.
    public func names(fileManager: FileManager = .default) -> [String] {
        files(fileManager: fileManager).map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The file of the sound called `name`, or nil when the folder holds none.
    public func url(for name: String, fileManager: FileManager = .default) -> URL? {
        files(fileManager: fileManager).first { $0.deletingPathExtension().lastPathComponent == name }
    }

    private func files(fileManager: FileManager) -> [URL] {
        let urls =
            (try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return urls.filter { url in
            UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) ?? false
        }
    }
}
