import Foundation

public enum LogTag: Sendable {
    case plain, folder, skip, err, warn, done
}

public struct SortStats: Sendable {
    public var moved = 0
    public var skipped = 0
    public var errors = 0

    public init() {}
}

/// Sorts media into `<root>/<year>/<MM - Month>/<Country>/yyyy-MM-dd-XXXXXXX.ext`.
/// Not tied to any actor, so it can run from a UI or a background indexer.
public final class Sorter: Sendable {

    public static let mediaExts: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "tiff", "tif",
        "cr2", "cr3", "nef", "arw", "dng", "rw2", "orf", "raf",
        "mp4", "mov", "m4v", "avi", "mkv", "3gp",
    ]
    public static let sidecarExts: Set<String> = ["aae", "xmp", "thm"]
    public static let monthNames = [
        "", "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]
    public static let unknownLocation = "Unknown Location"
    public static let unknownDate = "Unknown Date"

    /// Excludes 0/O/1/I/L, which look alike at a glance.
    private static let idAlphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
    private static let idLength = 7
    private static let generatedNamePattern = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}-[A-Z2-9]{\#(idLength)}$"#
    )

    private static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    public let geocodeCache: GeocodeCache

    public init(geocodeCache: GeocodeCache = GeocodeCache()) {
        self.geocodeCache = geocodeCache
    }

    // MARK: - Whole folder

    public func run(
        source: URL,
        log: @escaping @MainActor (String, LogTag) -> Void,
        progress: @escaping @MainActor (Int, Int, String) -> Void
    ) async -> SortStats {
        let fm = FileManager.default
        let (mediaFiles, sidecarFiles) = scanFiles(under: source)

        var stats = SortStats()
        var stemToDest: [String: (dir: URL, newStem: String)] = [:]
        let total = mediaFiles.count

        for (index, fileURL) in mediaFiles.enumerated() {
            await progress(index + 1, total, fileURL.lastPathComponent)

            let meta = await MetadataReader.read(fileURL)
            let target = await plannedTarget(for: fileURL, root: source, meta: meta)
            let destDir = target.deletingLastPathComponent()
            let originalName = fileURL.lastPathComponent
            stemToDest[fileURL.deletingPathExtension().lastPathComponent.lowercased()] =
                (destDir, target.deletingPathExtension().lastPathComponent)

            if fileURL.standardizedFileURL.path == target.standardizedFileURL.path {
                stats.skipped += 1
                continue
            }

            do {
                try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                try fm.moveItem(at: fileURL, to: target)
                stats.moved += 1
                let rel = destDir.path.replacingOccurrences(of: source.path + "/", with: "")
                await log("  \(pad(originalName, 40))  →  \(rel)/\(target.lastPathComponent)", .folder)
            } catch {
                stats.errors += 1
                await log("  ERROR \(originalName): \(error.localizedDescription)", .err)
            }
        }

        for sidecar in sidecarFiles {
            let stem = sidecar.deletingPathExtension().lastPathComponent.lowercased()
            guard let (destDir, newStem) = stemToDest[stem] else { continue }
            moveSidecar(sidecar, to: destDir, newStem: newStem)
        }

        cleanupEmptyDirs(under: source)
        return stats
    }

    // MARK: - Single file

    /// Moves one media file into its sorted place under `root` (sidecars next
    /// to it travel along) and returns where it ended up. Files that are
    /// already in the right place are left alone.
    @discardableResult
    public func sortFile(_ fileURL: URL, root: URL) async throws -> URL {
        let fm = FileManager.default
        let meta = await MetadataReader.read(fileURL)
        let target = await plannedTarget(for: fileURL, root: root, meta: meta)
        if fileURL.standardizedFileURL.path == target.standardizedFileURL.path {
            return fileURL
        }

        let destDir = target.deletingLastPathComponent()
        let stem = fileURL.deletingPathExtension().lastPathComponent.lowercased()
        let sidecars = (try? fm.contentsOfDirectory(
            at: fileURL.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ))?.filter {
            Self.sidecarExts.contains($0.pathExtension.lowercased())
                && $0.deletingPathExtension().lastPathComponent.lowercased() == stem
        } ?? []

        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        try fm.moveItem(at: fileURL, to: target)
        for sidecar in sidecars {
            moveSidecar(sidecar, to: destDir, newStem: target.deletingPathExtension().lastPathComponent)
        }
        return target
    }

    // MARK: - Helpers

    public func scanFiles(under source: URL) -> (media: [URL], sidecar: [URL]) {
        var mediaFiles: [URL] = []
        var sidecarFiles: [URL] = []

        if let enumerator = FileManager.default.enumerator(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                    continue
                }
                let ext = url.pathExtension.lowercased()
                if Self.mediaExts.contains(ext) {
                    mediaFiles.append(url)
                } else if Self.sidecarExts.contains(ext) {
                    sidecarFiles.append(url)
                }
            }
        }
        mediaFiles.sort { $0.path < $1.path }
        return (mediaFiles, sidecarFiles)
    }

    /// Where a file belongs, including its final (collision-free) name.
    private func plannedTarget(for fileURL: URL, root: URL, meta: MediaMetadata) async -> URL {
        let destDir = await destination(for: root, meta: meta)
        let originalName = fileURL.lastPathComponent
        let alreadySorted = fileURL.deletingLastPathComponent().standardizedFileURL.path == destDir.standardizedFileURL.path
            && (meta.date == nil || Self.isGeneratedName(originalName))
        let newName = alreadySorted
            ? originalName
            : meta.date.map { Self.generatedFilename(date: $0, ext: fileURL.pathExtension.lowercased()) } ?? originalName
        return uniqueDestination(destDir, filename: newName, excluding: fileURL)
    }

    private func destination(for source: URL, meta: MediaMetadata) async -> URL {
        guard let date = meta.date else {
            return source.appendingPathComponent(Self.unknownDate)
        }
        let cal = Calendar(identifier: .gregorian)
        let year = cal.component(.year, from: date)
        let month = cal.component(.month, from: date)
        let monthFolder = String(format: "%02d - %@", month, Self.monthNames[month])

        var location = Self.unknownLocation
        if let lat = meta.latitude, let lon = meta.longitude,
           let country = await geocodeCache.country(for: lat, lon) {
            location = Self.sanitize(country)
        }

        return source
            .appendingPathComponent(String(year))
            .appendingPathComponent(monthFolder)
            .appendingPathComponent(location)
    }

    private func moveSidecar(_ sidecar: URL, to destDir: URL, newStem: String) {
        let fm = FileManager.default
        let sidecarExt = sidecar.pathExtension
        let newSidecarName = sidecarExt.isEmpty ? newStem : "\(newStem).\(sidecarExt)"
        let target = uniqueDestination(destDir, filename: newSidecarName, excluding: sidecar)
        if sidecar.standardizedFileURL.path == target.standardizedFileURL.path { return }
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        try? fm.moveItem(at: sidecar, to: target)
    }

    /// Renames every sorted file to `yyyy-MM-dd-XXXXXXX.ext`, so that files
    /// from different cameras/phones (which love reusing names like
    /// IMG_0001.jpg) stay unique even if the whole library ends up flattened
    /// into one folder later.
    public static func generatedFilename(date: Date, ext: String) -> String {
        let datePart = filenameDateFormatter.string(from: date)
        let id = String((0..<idLength).map { _ in idAlphabet.randomElement()! })
        return ext.isEmpty ? "\(datePart)-\(id)" : "\(datePart)-\(id).\(ext)"
    }

    public static func isGeneratedName(_ filename: String) -> Bool {
        let stem = (filename as NSString).deletingPathExtension
        let range = NSRange(stem.startIndex..., in: stem)
        return generatedNamePattern.firstMatch(in: stem, range: range) != nil
    }

    public static func sanitize(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(
            of: #"[<>:"/\\|?*\x00-\x1f]"#, with: "-", options: .regularExpression
        )
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        return String(trimmed.prefix(60))
    }

    /// Picks a non-colliding destination filename. `source` is the file being
    /// moved: if it's already sitting at the naive target (already sorted on
    /// a previous run), that's not a collision, so it's excluded from the
    /// existence check — otherwise a second pass would rename it to `_1`.
    private func uniqueDestination(_ dir: URL, filename: String, excluding source: URL) -> URL {
        let fm = FileManager.default
        var target = dir.appendingPathComponent(filename)
        let sourcePath = source.standardizedFileURL.path
        guard target.standardizedFileURL.path != sourcePath, fm.fileExists(atPath: target.path) else {
            return target
        }

        let name = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var n = 1
        repeat {
            let candidate = ext.isEmpty ? "\(name)_\(n)" : "\(name)_\(n).\(ext)"
            target = dir.appendingPathComponent(candidate)
            n += 1
        } while target.standardizedFileURL.path != sourcePath && fm.fileExists(atPath: target.path)
        return target
    }

    public func cleanupEmptyDirs(under source: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var dirs: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                dirs.append(url)
            }
        }
        // Deepest paths first so parents empty out after their children are removed.
        for dir in dirs.sorted(by: { $0.path.count > $1.path.count }) {
            if let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
    }

    private func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }
}
