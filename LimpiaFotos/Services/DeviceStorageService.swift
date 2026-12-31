import Foundation

struct DeviceStorageMetrics {
    let totalBytes: Int64
    let availableBytes: Int64

    var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }
}

struct ScannedLocalFile: Identifiable, Hashable {
    let id: String
    let url: URL
    let name: String
    let ext: String
    let sizeBytes: Int64
    let modifiedAt: Date?
    let isTempOrArchive: Bool

    static func == (lhs: ScannedLocalFile, rhs: ScannedLocalFile) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

enum DeviceStorageService {
    private static let tempArchiveExts: Set<String> = [
        "tmp", "temp", "log", "bak", "cache", "zip", "rar", "7z", "tar", "gz", "ipa", "apk", "dmg", "part", "crdownload"
    ]

    static func currentMetrics() -> DeviceStorageMetrics {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        do {
            let values = try homeURL.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ])
            let total = Int64(values.volumeTotalCapacity ?? 0)
            let availImportant = values.volumeAvailableCapacityForImportantUsage
            let availFallback = Int64(values.volumeAvailableCapacity ?? 0)
            let available = (availImportant ?? availFallback)
            return DeviceStorageMetrics(totalBytes: total, availableBytes: max(0, available))
        } catch {
            return DeviceStorageMetrics(totalBytes: 0, availableBytes: 0)
        }
    }

    static func appTemporaryBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        let dirs: [URL] = [
            fm.temporaryDirectory,
            fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        ].compactMap { $0 }

        for dir in dirs {
            if let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let fileURL as URL in enumerator {
                    if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                       vals.isRegularFile == true {
                        total += Int64(vals.fileSize ?? 0)
                    }
                }
            }
        }
        return total
    }

    /// Cleans temporary and cache files belonging to LimpiaFotos itself (preserving AnalysisCache in Application Support).
    static func clearOwnAppTempFiles() -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        URLCache.shared.removeAllCachedResponses()

        let dirs: [URL] = [
            fm.temporaryDirectory,
            fm.urls(for: .cachesDirectory, in: .userDomainMask).first
        ].compactMap { $0 }

        for dir in dirs {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                continue
            }
            for child in children {
                let sz = directoryOrFileSize(child)
                if (try? fm.removeItem(at: child)) != nil {
                    freed += sz
                }
            }
        }
        return freed
    }

    /// Scans a user-authorized folder from the iOS Files app (e.g. Downloads) for large, archive, and temp files.
    static func scanUserFolder(at folderURL: URL) -> [ScannedLocalFile] {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        var results: [ScannedLocalFile] = []

        if let enumerator = fm.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true else {
                    continue
                }
                let size = Int64(vals.fileSize ?? 0)
                let ext = fileURL.pathExtension.lowercased()
                let isTemp = tempArchiveExts.contains(ext)
                results.append(ScannedLocalFile(
                    id: fileURL.path,
                    url: fileURL,
                    name: fileURL.lastPathComponent,
                    ext: ext,
                    sizeBytes: size,
                    modifiedAt: vals.contentModificationDate,
                    isTempOrArchive: isTemp
                ))
            }
        }

        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    /// Permanently deletes user-selected files inside a security-scoped folder.
    static func deleteUserFiles(_ files: [ScannedLocalFile], inside folderURL: URL) -> (deletedCount: Int, freedBytes: Int64) {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { folderURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        var count = 0
        var freed: Int64 = 0
        for file in files {
            do {
                try fm.removeItem(at: file.url)
                count += 1
                freed += file.sizeBytes
            } catch {
                // Skip files that cannot be deleted
            }
        }
        return (count, freed)
    }

    private static func directoryOrFileSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           vals.isRegularFile == true {
            return Int64(vals.fileSize ?? 0)
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let child as URL in enumerator {
                if let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   vals.isRegularFile == true {
                    total += Int64(vals.fileSize ?? 0)
                }
            }
        }
        return total
    }
}
