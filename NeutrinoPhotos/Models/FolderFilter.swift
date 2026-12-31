import Foundation

// MARK: - FolderFilter

/// Narrows the timeline to one of the account's Drive folders (issue #14).
struct FolderFilter: Equatable {

    /// Every folder in Drive, whether or not it has photographs in it.
    let folders: [DriveFolder]
    /// The chosen folder's id, or nil for all photos.
    let selected: String?
    let includesSubfolders: Bool

    /// A folder worth offering, named by its whole path: two "Trips" are only told apart by theirs.
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        let path: String
    }

    /// The timeline in the chosen folder, and the folders there are to choose from.
    ///
    /// Offers only folders with something in the timeline, and the chosen one. One that no longer
    /// exists is no choice, and nothing is filtered by it.
    func apply(to items: [MediaItem]) -> (items: [MediaItem], choices: [Choice], current: Choice?) {
        let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        /// The folder and those it is in, innermost first.
        var lines: [String: [DriveFolder]] = [:]
        for folder in folders {
            var line: [DriveFolder] = []
            var next: DriveFolder? = folder
            while let current = next, !line.contains(where: { $0.id == current.id }) {
                line.append(current)
                next = current.parentID.flatMap { byID[$0] }
            }
            lines[folder.id] = line
        }

        var offered = Set(items.compactMap(\.folderID))
        if includesSubfolders {
            offered = Set(offered.flatMap { lines[$0, default: []].map(\.id) })
        }
        if let selected { offered.insert(selected) }
        let choices = offered.compactMap { id in
            byID[id].map { folder in
                Choice(id: id, name: folder.name,
                       path: lines[id, default: []].reversed().map(\.name).joined(separator: " › "))
            }
        }
        .sorted { ($0.path.localizedLowercase, $0.id) < ($1.path.localizedLowercase, $1.id) }

        guard let current = choices.first(where: { $0.id == selected }) else { return (items, choices, nil) }
        let kept = items.filter { item in
            guard let folder = item.folderID else { return false }
            return folder == current.id
                || includesSubfolders && lines[folder, default: []].contains { $0.id == current.id }
        }
        return (kept, choices, current)
    }
}
