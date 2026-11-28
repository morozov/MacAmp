import AppKit

enum PlaylistFinderReveal {
    /// The locations of the selected entries, in playlist order. Entries
    /// outside `tracks` are ignored.
    static func selectedURLs(in tracks: [Track], indices: Set<Int>) -> [URL] {
        indices.sorted().compactMap { tracks.indices.contains($0) ? tracks[$0].url : nil }
    }

    /// The existing local files among `urls`, in order, each file once.
    @concurrent
    static func existingFiles(
        among urls: [URL],
        fileExists: @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) async -> [URL] {
        var seen: Set<URL> = []
        return urls.compactMap { url in
            guard url.isFileURL else { return nil }
            let file = url.standardizedFileURL
            guard seen.insert(file).inserted, fileExists(file) else { return nil }
            return file
        }
    }

    /// Opens a Finder window for each folder holding a selected entry's file,
    /// with those files selected. `activate` is not called when no selected
    /// entry has an existing local file.
    @MainActor
    @discardableResult
    static func reveal(
        in tracks: [Track],
        indices: Set<Int>,
        fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        activate: @escaping @MainActor ([URL]) -> Void = activateFileViewer
    ) -> Task<Void, Never> {
        let urls = selectedURLs(in: tracks, indices: indices)
        return Task {
            let files = await existingFiles(among: urls, fileExists: fileExists)
            if !files.isEmpty { activate(files) }
        }
    }

    @MainActor
    static func activateFileViewer(selecting files: [URL]) {
        guard !UnitTestSupport.isActive else { return }
        NSWorkspace.shared.activateFileViewerSelecting(files)
    }
}
