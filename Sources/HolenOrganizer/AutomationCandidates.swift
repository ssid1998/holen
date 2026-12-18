import Foundation

/// Files the opt-in post-sort automation pass should consider for a
/// watched root: everything the sorter just moved into it, the root's
/// top-level files, and the first level of each subfolder (Archives,
/// Installers, ...) so files that were already sorted still get
/// extracted or installed without needing another move.
public enum AutomationCandidates {

    public static func collect(root: URL, movedDestinations: [URL]) -> [URL] {
        let fm = FileManager.default
        var result = Set(movedDestinations)

        func addFiles(in directory: URL) {
            guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
                result.insert(item)
            }
        }

        addFiles(in: root)
        if let subfolders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for folder in subfolders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                addFiles(in: folder)
            }
        }
        return result.sorted { $0.path < $1.path }
    }
}
