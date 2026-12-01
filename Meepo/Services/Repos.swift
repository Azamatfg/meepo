import Foundation

/// The git repositories a session works in. A project folder is usually one repo; some are a plain folder
/// holding several (a platform split into services), and a session may also reach into another project
/// (`claude --add-dir`). Source Control and CI show each of them.
struct Repo: Hashable, Identifiable {
    /// The folder's name, e.g. "ocpi".
    let name: String
    let path: String
    /// Reached through "Also work in" (another project), not the session's own folder.
    var isLinked = false
    var id: String { path }
}

enum Repos {
    /// `folder` itself when it's in git; else the repos directly inside it (hidden folders and dependency
    /// folders skipped); else `folder` again — so a plain folder still offers `git init`. Blocking (git).
    static func find(in folder: String) -> [Repo] {
        let url = URL(filePath: folder)
        let own = [Repo(name: url.lastPathComponent, path: folder)]
        if GitService.isRepository(folder) { return own }
        let skip: Set = ["node_modules", "Pods", "vendor", "build", "dist", "DerivedData"]
        let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                                     options: [.skipsHiddenFiles])) ?? []
        let nested = children
            .filter { !skip.contains($0.lastPathComponent) }
            .filter { FileManager.default.fileExists(atPath: $0.appending(path: ".git").path) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            // Built from `folder` as given: the listing resolves symlinks (/var → /private/var), paths must match the project's.
            .map { Repo(name: $0.lastPathComponent, path: url.appending(path: $0.lastPathComponent).path) }
        return nested.isEmpty ? own : nested
    }

    /// The repository a task's text names, by whole words in a row: "smart bridge taxi kolesa" → "taxi-kolesa".
    /// The longest name wins ("taxi-kolesa" over "taxi"); two different ones named — nil.
    static func named(in text: String, among repos: [Repo]) -> Repo? {
        func words(_ string: String) -> [String] { string.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let text = words(text)
        let hits = repos.compactMap { repo -> (repo: Repo, range: Range<Int>)? in
            let name = words(repo.name)
            guard !name.isEmpty, text.count >= name.count,
                  let start = (0...text.count - name.count).first(where: { Array(text[$0..<$0 + name.count]) == name }) else { return nil }
            return (repo, start..<start + name.count)
        }
        // A name inside a longer one that also matched is the same mention, not a second repository.
        let outer = hits.filter { hit in !hits.contains { $0.range != hit.range && $0.range.clamped(to: hit.range) == hit.range } }
        return outer.count == 1 ? outer[0].repo : nil
    }
}
