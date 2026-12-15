import AgentKit
import Foundation

/// Groups usage records by project: a record's `cwd` becomes the folder of its repository, so a git worktree adds
/// up under its main repository (the same lookup as a session's project name, `ProjectFolder`). A value that is
/// not an absolute path (a Claude log folder name) stays as it is.
///
/// An actor, so the file reads run off the main actor. The result is cached per distinct `cwd`: a day of logs holds
/// thousands of records but few folders. The cache lives as long as the resolver, so a folder that becomes a
/// repository mid-session joins it after the next launch.
actor UsageProjectResolver {
    private let fileSystem: any ProjectFileSystem
    private var cache: [String: String] = [:]
    /// Lookups answered from the cache (tests).
    private(set) var cacheHits = 0
    /// Lookups that read the file system (tests).
    private(set) var resolutions = 0

    init(fileSystem: any ProjectFileSystem = DiskProjectFileSystem()) {
        self.fileSystem = fileSystem
    }

    /// The grouping key of each distinct project: the repository folder, or the value itself.
    func groups(for projects: some Sequence<String>) -> [String: String] {
        var result: [String: String] = [:]
        for project in projects where result[project] == nil {
            result[project] = group(for: project)
        }
        return result
    }

    private func group(for project: String) -> String {
        guard project.hasPrefix("/") else { return project }
        if let cached = cache[project] {
            cacheHits += 1
            return cached
        }
        resolutions += 1
        let root = ProjectFolder.repositoryRoot(
            containing: URL(fileURLWithPath: project, isDirectory: true), fileSystem: fileSystem
        ).path
        cache[project] = root
        return root
    }
}
