import CryptoKit
import Foundation
import Photos
import Security
import SwiftUI
import UIKit

struct VaultFolder: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var iconName: String
    let createdAt: Date
}

struct VaultEntry: Codable, Identifiable, Hashable {
    let id: UUID
    var folderId: UUID
    let originalFilename: String
    let mediaKind: String // "photo", "video", "document"
    let originalSize: Int64
    let createdAt: Date
    let vaultFilename: String // stored inside Vault/Files/<vaultFilename>
    let thumbFilename: String? // stored inside Vault/Thumbs/<thumbFilename>
    var backedUpToCloud: Bool
}

struct VaultIndexPayload: Codable {
    let version: Int
    var folders: [VaultFolder]
    var entries: [VaultEntry]
}

struct LinkedDriveItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let name: String
    let isFolder: Bool
    let sizeBytes: Int64
    let modifiedAt: Date?

    var isVaultFile: Bool {
        !isFolder && url.pathExtension.lowercased() == VaultCryptoService.fileExtension
    }
}

/// Manages the encrypted local Vault Gallery (folders, AES-256 encrypted index, AES-256 encrypted thumbnails
/// decrypted only in RAM while unlocked), plus a security-scoped linked Google Drive folder and Telegram group link.
@MainActor
final class VaultLibraryStore: ObservableObject {
    static let shared = VaultLibraryStore()

    private static let driveBookmarkKey = "limpiafotos_vault_drive_bookmark_v1"
    private static let driveFolderNameKey = "limpiafotos_vault_drive_name_v1"
    private static let autoSyncDriveKey = "limpiafotos_vault_autosync_drive_v1"
    private static let telegramTitleKey = "limpiafotos_vault_tg_title_v1"
    private static let telegramURLKey = "limpiafotos_vault_tg_url_v1"

    @Published var folders: [VaultFolder] = []
    @Published var entries: [VaultEntry] = []
    @Published var linkedDriveFolderName: String? = UserDefaults.standard.string(forKey: "limpiafotos_vault_drive_name_v1")
    @Published var linkedDriveItems: [LinkedDriveItem] = []
    @Published var linkedDriveCurrentURL: URL?
    @Published var linkedDriveRootURL: URL?
    @Published var isLoadingDriveFolder: Bool = false
    @Published var driveFolderError: String?
    @Published var lastDriveSyncError: String?

    @Published var autoSyncToDrive: Bool = {
        if UserDefaults.standard.object(forKey: "limpiafotos_vault_autosync_drive_v1") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "limpiafotos_vault_autosync_drive_v1")
    }() {
        didSet {
            UserDefaults.standard.set(autoSyncToDrive, forKey: Self.autoSyncDriveKey)
        }
    }

    @Published var linkedTelegramTitle: String = UserDefaults.standard.string(forKey: "limpiafotos_vault_tg_title_v1") ?? ""
    @Published var linkedTelegramURL: String = UserDefaults.standard.string(forKey: "limpiafotos_vault_tg_url_v1") ?? ""

    var hasLinkedDriveFolder: Bool {
        linkedDriveFolderName != nil && UserDefaults.standard.data(forKey: Self.driveBookmarkKey) != nil
    }

    private var sessionKey: SymmetricKey?
    private var ramThumbCache: [UUID: UIImage] = [:]
    private var activeSecurityScopedRoot: URL?

    private init() {}

    // MARK: - Vault Directories (Application Support/LimpiaFotos/Vault — survives IPA updates!)

    private var vaultRootDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LimpiaFotos/Vault", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var filesDir: URL {
        let dir = vaultRootDir.appendingPathComponent("Files", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var thumbsDir: URL {
        let dir = vaultRootDir.appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL {
        vaultRootDir.appendingPathComponent("vault_index.lfidx")
    }

    private var saltURL: URL {
        vaultRootDir.appendingPathComponent("vault_salt.bin")
    }

    // MARK: - Lifecycle (Unlock / Lock)

    func unlockSession(password: String) {
        let salt = loadOrCreateSalt()
        guard let key = try? VaultCryptoService.deriveKey(password: password, salt: salt, iterations: 100_000) else {
            return
        }
        sessionKey = key
        loadIndex()
        if folders.isEmpty {
            let general = VaultFolder(id: UUID(), name: "General", iconName: "folder.fill", createdAt: Date())
            folders = [general]
            saveIndex()
        }
        refreshLinkedDriveFolder(at: nil)
    }

    func lockSession() {
        sessionKey = nil
        ramThumbCache.removeAll()
        folders = []
        entries = []
        linkedDriveItems = []
        linkedDriveCurrentURL = nil
        linkedDriveRootURL = nil
        stopSecurityScopedAccess()
        VaultCryptoService.cleanupDecryptedViewing()
    }

    // MARK: - Folder Management

    func createFolder(name: String, iconName: String = "folder.fill") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let folder = VaultFolder(id: UUID(), name: trimmed, iconName: iconName, createdAt: Date())
        folders.append(folder)
        saveIndex()
    }

    func renameFolder(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[idx].name = trimmed
        saveIndex()
    }

    func deleteFolder(id: UUID) {
        // Delete all files inside this folder too
        let victims = entries.filter { $0.folderId == id }
        deleteEntries(victims.map(\.id))
        folders.removeAll { $0.id == id }
        if folders.isEmpty {
            folders = [VaultFolder(id: UUID(), name: "General", iconName: "folder.fill", createdAt: Date())]
        }
        saveIndex()
    }

    func entries(in folderId: UUID) -> [VaultEntry] {
        entries.filter { $0.folderId == folderId }.sorted { $0.createdAt > $1.createdAt }
    }

    func totalBytes(in folderId: UUID) -> Int64 {
        entries.filter { $0.folderId == folderId }.reduce(0) { $0 + $1.originalSize }
    }

    var totalVaultBytes: Int64 {
        entries.reduce(0) { $0 + $1.originalSize }
    }

    // MARK: - Entry CRUD & Encryption

    func fileURL(for entry: VaultEntry) -> URL {
        filesDir.appendingPathComponent(entry.vaultFilename)
    }

    func addPhotoAsset(
        item: MediaItem,
        folderId: UUID,
        password: String,
        syncToDrive: Bool? = nil,
        onProgress: @escaping (Double) -> Void
    ) async throws -> VaultEntry {
        // 1. Encrypt asset to standalone .lfvault in staging, then move into permanent Vault/Files
        let stagedURL = try await VaultCryptoService.encryptPhotoAsset(
            item: item,
            password: password,
            onProgress: onProgress
        )
        let entryId = UUID()
        let finalFilename = "\(entryId.uuidString.prefix(12))_\(stagedURL.lastPathComponent)"
        let finalURL = filesDir.appendingPathComponent(finalFilename)
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: stagedURL, to: finalURL)

        // 2. Generate & AES-256 encrypt small gallery thumbnail (~15 KB)
        var thumbFilename: String? = nil
        if let thumbData = await Self.generateThumbnailJPEG(for: item.asset),
           let encThumb = encryptSmallBlob(thumbData) {
            let tName = "\(entryId.uuidString.prefix(12)).lfthumb"
            let tURL = thumbsDir.appendingPathComponent(tName)
            if (try? encThumb.write(to: tURL, options: .atomic)) != nil {
                thumbFilename = tName
                if let ui = UIImage(data: thumbData) {
                    ramThumbCache[entryId] = ui
                }
            }
        }

        // 3. Auto-sync encrypted .lfvault directly into the user's linked Google Drive folder
        var syncedToDrive = false
        let shouldSync = syncToDrive ?? autoSyncToDrive
        if shouldSync && hasLinkedDriveFolder {
            let folderName = folders.first(where: { $0.id == folderId })?.name
            let cleanName = Self.cleanVaultExportFilename(originalFilename: item.filename)
            do {
                _ = try await copyFileToLinkedDrive(
                    sourceURL: finalURL,
                    subfolderName: folderName,
                    preferredFilename: cleanName
                )
                syncedToDrive = true
                lastDriveSyncError = nil
            } catch {
                lastDriveSyncError = error.localizedDescription
            }
        }

        let entry = VaultEntry(
            id: entryId,
            folderId: folderId,
            originalFilename: item.filename,
            mediaKind: item.isVideo ? "video" : "photo",
            originalSize: item.sizeBytes,
            createdAt: Date(),
            vaultFilename: finalFilename,
            thumbFilename: thumbFilename,
            backedUpToCloud: syncedToDrive
        )
        entries.insert(entry, at: 0)
        saveIndex()
        return entry
    }

    func addLocalDocument(
        sourceURL: URL,
        folderId: UUID,
        password: String,
        syncToDrive: Bool? = nil,
        onProgress: @escaping (Double) -> Void
    ) async throws -> VaultEntry {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let origSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let origName = sourceURL.lastPathComponent.isEmpty ? "Documento.bin" : sourceURL.lastPathComponent
        let ext = sourceURL.pathExtension.lowercased()
        let kind: String
        if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif"].contains(ext) {
            kind = "photo"
        } else if ["mov", "mp4", "m4v", "avi", "mkv"].contains(ext) {
            kind = "video"
        } else {
            kind = "document"
        }

        let stagedURL = try await VaultCryptoService.encryptLocalFile(
            sourceURL: sourceURL,
            password: password,
            mediaKind: kind,
            onProgress: onProgress
        )
        let entryId = UUID()
        let finalFilename = "\(entryId.uuidString.prefix(12))_\(stagedURL.lastPathComponent)"
        let finalURL = filesDir.appendingPathComponent(finalFilename)
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: stagedURL, to: finalURL)

        var thumbFilename: String? = nil
        if kind == "photo",
           let rawImg = UIImage(contentsOfFile: sourceURL.path),
           let thumbData = Self.resizeJPEG(rawImg, maxSide: 320),
           let encThumb = encryptSmallBlob(thumbData) {
            let tName = "\(entryId.uuidString.prefix(12)).lfthumb"
            let tURL = thumbsDir.appendingPathComponent(tName)
            if (try? encThumb.write(to: tURL, options: .atomic)) != nil {
                thumbFilename = tName
                if let ui = UIImage(data: thumbData) {
                    ramThumbCache[entryId] = ui
                }
            }
        }

        var syncedToDrive = false
        let shouldSync = syncToDrive ?? autoSyncToDrive
        if shouldSync && hasLinkedDriveFolder {
            let folderName = folders.first(where: { $0.id == folderId })?.name
            let cleanName = Self.cleanVaultExportFilename(originalFilename: origName)
            do {
                _ = try await copyFileToLinkedDrive(
                    sourceURL: finalURL,
                    subfolderName: folderName,
                    preferredFilename: cleanName
                )
                syncedToDrive = true
                lastDriveSyncError = nil
            } catch {
                lastDriveSyncError = error.localizedDescription
            }
        }

        let entry = VaultEntry(
            id: entryId,
            folderId: folderId,
            originalFilename: origName,
            mediaKind: kind,
            originalSize: origSize,
            createdAt: Date(),
            vaultFilename: finalFilename,
            thumbFilename: thumbFilename,
            backedUpToCloud: syncedToDrive
        )
        entries.insert(entry, at: 0)
        saveIndex()
        return entry
    }

    /// Imports an already-encrypted `.lfvault` file (from Google Drive / Telegram) into a Vault folder,
    /// reading its encrypted metadata header with `password` so it displays nicely in the gallery.
    func importExistingVaultFile(
        vaultURL: URL,
        folderId: UUID,
        password: String
    ) async throws -> VaultEntry {
        // Decrypt temporarily to verify password, read metadata, and build encrypted thumbnail
        let decrypted = try await VaultCryptoService.decryptFile(vaultURL: vaultURL, password: password) { _ in }
        defer { VaultCryptoService.cleanupDecryptedViewing() }

        let entryId = UUID()
        let finalFilename = "\(entryId.uuidString.prefix(12))_\(vaultURL.lastPathComponent)"
        let finalURL = filesDir.appendingPathComponent(finalFilename)
        let accessed = vaultURL.startAccessingSecurityScopedResource()
        defer { if accessed { vaultURL.stopAccessingSecurityScopedResource() } }
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.copyItem(at: vaultURL, to: finalURL)

        var thumbFilename: String? = nil
        if decrypted.metadata.mediaKind == "photo",
           let rawImg = UIImage(contentsOfFile: decrypted.fileURL.path),
           let thumbData = Self.resizeJPEG(rawImg, maxSide: 320),
           let encThumb = encryptSmallBlob(thumbData) {
            let tName = "\(entryId.uuidString.prefix(12)).lfthumb"
            let tURL = thumbsDir.appendingPathComponent(tName)
            if (try? encThumb.write(to: tURL, options: .atomic)) != nil {
                thumbFilename = tName
                if let ui = UIImage(data: thumbData) {
                    ramThumbCache[entryId] = ui
                }
            }
        }

        let entry = VaultEntry(
            id: entryId,
            folderId: folderId,
            originalFilename: decrypted.metadata.originalFilename,
            mediaKind: decrypted.metadata.mediaKind,
            originalSize: decrypted.metadata.originalSize,
            createdAt: decrypted.metadata.createdAt,
            vaultFilename: finalFilename,
            thumbFilename: thumbFilename,
            backedUpToCloud: true
        )
        entries.insert(entry, at: 0)
        saveIndex()
        return entry
    }

    func moveEntries(_ ids: [UUID], to folderId: UUID) {
        let idSet = Set(ids)
        for i in entries.indices where idSet.contains(entries[i].id) {
            entries[i].folderId = folderId
        }
        saveIndex()
    }

    func markEntriesBackedUp(_ ids: [UUID]) {
        let idSet = Set(ids)
        for i in entries.indices where idSet.contains(entries[i].id) {
            entries[i].backedUpToCloud = true
        }
        saveIndex()
    }

    func deleteEntries(_ ids: [UUID]) {
        let idSet = Set(ids)
        for entry in entries where idSet.contains(entry.id) {
            try? FileManager.default.removeItem(at: fileURL(for: entry))
            if let tName = entry.thumbFilename {
                try? FileManager.default.removeItem(at: thumbsDir.appendingPathComponent(tName))
            }
            ramThumbCache.removeValue(forKey: entry.id)
        }
        entries.removeAll { idSet.contains($0.id) }
        saveIndex()
    }

    /// Decrypts a gallery thumbnail into RAM (0.05 ms via sessionKey; wiped on lock).
    func thumbnail(for entry: VaultEntry) -> UIImage? {
        if let cached = ramThumbCache[entry.id] {
            return cached
        }
        guard let tName = entry.thumbFilename else { return nil }
        let tURL = thumbsDir.appendingPathComponent(tName)
        guard let encData = try? Data(contentsOf: tURL),
              let plainData = decryptSmallBlob(encData),
              let img = UIImage(data: plainData) else {
            return nil
        }
        ramThumbCache[entry.id] = img
        return img
    }

    // MARK: - Linked Google Drive Folder (via iOS Files security-scoped bookmark + NSFileCoordinator, ZERO API!)

    static func cleanVaultExportFilename(originalFilename: String) -> String {
        let base = URL(fileURLWithPath: originalFilename).deletingPathExtension().lastPathComponent
        let sanitized = base.isEmpty ? "Archivo" : base
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return "\(sanitized).\(VaultCryptoService.fileExtension)"
    }

    func linkDriveFolder(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: Self.driveBookmarkKey)
            UserDefaults.standard.set(url.lastPathComponent, forKey: Self.driveFolderNameKey)
            linkedDriveFolderName = url.lastPathComponent
            driveFolderError = nil
            lastDriveSyncError = nil
            refreshLinkedDriveFolder(at: nil)
        } catch {
            driveFolderError = "No se pudo vincular la carpeta: \(error.localizedDescription)"
        }
    }

    func unlinkDriveFolder() {
        stopSecurityScopedAccess()
        UserDefaults.standard.removeObject(forKey: Self.driveBookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.driveFolderNameKey)
        linkedDriveFolderName = nil
        linkedDriveItems = []
        linkedDriveCurrentURL = nil
        linkedDriveRootURL = nil
        driveFolderError = nil
        lastDriveSyncError = nil
    }

    /// Resolves and activates security-scoped access to the user's linked Google Drive folder.
    func resolveLinkedDriveRoot() throws -> URL {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.driveBookmarkKey) else {
            throw NSError(
                domain: "LimpiaFotos",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No hay ninguna carpeta de Google Drive vinculada."]
            )
        }

        var isStale = false
        let resolvedRoot = try URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )

        if activeSecurityScopedRoot != resolvedRoot {
            stopSecurityScopedAccess()
            if resolvedRoot.startAccessingSecurityScopedResource() {
                activeSecurityScopedRoot = resolvedRoot
            }
        }

        if isStale, let fresh = try? resolvedRoot.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.driveBookmarkKey)
        }

        linkedDriveRootURL = resolvedRoot
        if linkedDriveCurrentURL == nil {
            linkedDriveCurrentURL = resolvedRoot
        }
        return resolvedRoot
    }

    func refreshLinkedDriveFolder(at targetSubfolder: URL?) {
        guard UserDefaults.standard.data(forKey: Self.driveBookmarkKey) != nil else {
            linkedDriveItems = []
            linkedDriveCurrentURL = nil
            linkedDriveRootURL = nil
            return
        }

        isLoadingDriveFolder = true
        driveFolderError = nil

        let resolvedRoot: URL
        do {
            resolvedRoot = try resolveLinkedDriveRoot()
        } catch {
            isLoadingDriveFolder = false
            driveFolderError = "Vuelve a vincular tu carpeta de Google Drive (el permiso expiró)."
            return
        }

        let dirToList = targetSubfolder ?? resolvedRoot
        linkedDriveCurrentURL = dirToList

        Task.detached(priority: .userInitiated) {
            var built: [LinkedDriveItem] = []
            var listError: String?

            var coordError: NSError?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(readingItemAt: dirToList, options: [], error: &coordError) { readableDir in
                let fm = FileManager.default
                do {
                    let children = try fm.contentsOfDirectory(
                        at: readableDir,
                        includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    )
                    for url in children {
                        let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                        let isDir = vals?.isDirectory ?? false
                        let sz = Int64(vals?.fileSize ?? 0)
                        let mod = vals?.contentModificationDate
                        built.append(LinkedDriveItem(
                            id: url.path,
                            url: url,
                            name: url.lastPathComponent,
                            isFolder: isDir,
                            sizeBytes: sz,
                            modifiedAt: mod
                        ))
                    }
                    built.sort { a, b in
                        if a.isFolder != b.isFolder { return a.isFolder }
                        return (a.modifiedAt ?? .distantPast) > (b.modifiedAt ?? .distantPast)
                    }
                } catch {
                    listError = "No se pudo leer la carpeta de Drive: \(error.localizedDescription)"
                }
            }

            if let coordError, listError == nil {
                listError = "No se pudo coordinar lectura con Drive: \(coordError.localizedDescription)"
            }

            await MainActor.run {
                self.linkedDriveItems = built
                self.driveFolderError = listError
                self.isLoadingDriveFolder = false
            }
        }
    }

    func createSubfolderInLinkedDrive(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !trimmed.isEmpty, let dir = linkedDriveCurrentURL ?? linkedDriveRootURL else { return false }
        let newDir = dir.appendingPathComponent(trimmed, isDirectory: true)
        var coordError: NSError?
        var createError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: newDir, options: [], error: &coordError) { targetURL in
            do {
                try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } catch {
                createError = error
            }
        }
        if let err = createError ?? coordError {
            driveFolderError = "No se pudo crear la carpeta en Drive: \(err.localizedDescription)"
            return false
        }
        refreshLinkedDriveFolder(at: dir)
        return true
    }

    /// Copies ANY local file (e.g. `.lfvault` or `.MOV`) directly into the user's linked Google Drive folder
    /// using `NSFileCoordinator` so Google Drive's iOS FileProvider triggers an automatic cloud upload.
    func copyFileToLinkedDrive(
        sourceURL: URL,
        subfolderName: String? = nil,
        preferredFilename: String? = nil,
        explicitTargetDir: URL? = nil
    ) async throws -> URL {
        let root = try resolveLinkedDriveRoot()
        let baseDir: URL
        if let explicitTargetDir {
            baseDir = explicitTargetDir
        } else if let sub = subfolderName?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            let safeSub = sub.replacingOccurrences(of: "/", with: "-")
            baseDir = root.appendingPathComponent(safeSub, isDirectory: true)
        } else {
            baseDir = root
        }

        let targetName = (preferredFilename?.isEmpty == false ? preferredFilename! : sourceURL.lastPathComponent)
            .replacingOccurrences(of: "/", with: "_")

        let copiedURL: URL = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let coordinator = NSFileCoordinator(filePresenter: nil)

            // 1. Ensure destination subfolder exists via NSFileCoordinator
            if baseDir != root {
                var dirCoordErr: NSError?
                var dirCreateErr: Error?
                coordinator.coordinate(writingItemAt: baseDir, options: [], error: &dirCoordErr) { coordDir in
                    if !fm.fileExists(atPath: coordDir.path) {
                        do {
                            try fm.createDirectory(at: coordDir, withIntermediateDirectories: true)
                        } catch {
                            dirCreateErr = error
                        }
                    }
                }
                if let err = dirCreateErr ?? dirCoordErr {
                    throw NSError(
                        domain: "LimpiaFotos",
                        code: 501,
                        userInfo: [NSLocalizedDescriptionKey: "No se pudo crear la subcarpeta en Drive: \(err.localizedDescription)"]
                    )
                }
            }

            // 2. Choose non-colliding filename
            var destURL = baseDir.appendingPathComponent(targetName)
            if fm.fileExists(atPath: destURL.path) {
                let stem = destURL.deletingPathExtension().lastPathComponent
                let ext = destURL.pathExtension
                let suffix = String(Int(Date().timeIntervalSince1970) % 100_000)
                destURL = baseDir.appendingPathComponent(ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)")
            }

            // 3. Coordinated write so Google Drive FileProvider uploads the file to the cloud!
            var writeCoordErr: NSError?
            var writeErr: Error?
            coordinator.coordinate(writingItemAt: destURL, options: .forReplacing, error: &writeCoordErr) { writableURL in
                do {
                    if fm.fileExists(atPath: writableURL.path) {
                        try fm.removeItem(at: writableURL)
                    }
                    try fm.copyItem(at: sourceURL, to: writableURL)
                } catch {
                    writeErr = error
                }
            }

            if let err = writeErr ?? writeCoordErr {
                throw NSError(
                    domain: "LimpiaFotos",
                    code: 502,
                    userInfo: [NSLocalizedDescriptionKey: "Google Drive rechazó la escritura directa (\(err.localizedDescription)). Usa \"Subir con app Drive\"."]
                )
            }

            return destURL
        }.value

        // Refresh linked Drive view if we're browsing it
        if linkedDriveCurrentURL != nil {
            refreshLinkedDriveFolder(at: linkedDriveCurrentURL)
        }
        return copiedURL
    }

    /// Pushes all not-yet-backed-up encrypted entries inside a Vault folder into `<LinkedDrive>/<FolderName>/`.
    func syncFolderToLinkedDrive(
        folderId: UUID,
        onProgress: @escaping (Double, String) -> Void
    ) async -> (synced: Int, failed: Int, lastError: String?) {
        let pending = entries(in: folderId).filter { !$0.backedUpToCloud }
        guard !pending.isEmpty else { return (0, 0, nil) }

        let folderName = folders.first(where: { $0.id == folderId })?.name
        var synced = 0
        var failed = 0
        var lastErr: String?
        var syncedIds: [UUID] = []

        for (idx, entry) in pending.enumerated() {
            onProgress(
                Double(idx) / Double(pending.count),
                "Subiendo a Drive (\(idx + 1)/\(pending.count)): \(entry.originalFilename)..."
            )
            let localFile = fileURL(for: entry)
            let cleanName = Self.cleanVaultExportFilename(originalFilename: entry.originalFilename)
            do {
                _ = try await copyFileToLinkedDrive(
                    sourceURL: localFile,
                    subfolderName: folderName,
                    preferredFilename: cleanName
                )
                synced += 1
                syncedIds.append(entry.id)
            } catch {
                failed += 1
                lastErr = error.localizedDescription
            }
        }

        if !syncedIds.isEmpty {
            markEntriesBackedUp(syncedIds)
        }
        lastDriveSyncError = lastErr
        onProgress(1.0, synced > 0 ? "Listo: \(synced) enviado(s) a Drive" : "No se pudo subir")
        return (synced, failed, lastErr)
    }

    private func stopSecurityScopedAccess() {
        if let root = activeSecurityScopedRoot {
            root.stopAccessingSecurityScopedResource()
            activeSecurityScopedRoot = nil
        }
    }

    // MARK: - Linked Telegram Group / Channel Shortcut

    func saveLinkedTelegramGroup(title: String, urlString: String) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        linkedTelegramTitle = cleanTitle.isEmpty ? "Mi grupo privado de Telegram" : cleanTitle
        linkedTelegramURL = cleanURL
        UserDefaults.standard.set(linkedTelegramTitle, forKey: Self.telegramTitleKey)
        UserDefaults.standard.set(linkedTelegramURL, forKey: Self.telegramURLKey)
    }

    func clearLinkedTelegramGroup() {
        linkedTelegramTitle = ""
        linkedTelegramURL = ""
        UserDefaults.standard.removeObject(forKey: Self.telegramTitleKey)
        UserDefaults.standard.removeObject(forKey: Self.telegramURLKey)
    }

    // MARK: - Encrypted Index & Small Blob Helpers

    private func loadOrCreateSalt() -> Data {
        if let existing = try? Data(contentsOf: saltURL), existing.count == 32 {
            return existing
        }
        var data = Data(count: 32)
        _ = data.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, 32, buf.baseAddress!)
        }
        try? data.write(to: saltURL, options: .atomic)
        return data
    }

    private func encryptSmallBlob(_ plaintext: Data) -> Data? {
        guard let key = sessionKey else { return nil }
        guard let sealed = try? AES.GCM.seal(plaintext, using: key) else { return nil }
        return sealed.combined
    }

    private func decryptSmallBlob(_ combined: Data) -> Data? {
        guard let key = sessionKey,
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        return plain
    }

    private func loadIndex() {
        guard let encData = try? Data(contentsOf: indexURL),
              let plain = decryptSmallBlob(encData) else {
            folders = []
            entries = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let payload = try? decoder.decode(VaultIndexPayload.self, from: plain) {
            folders = payload.folders
            entries = payload.entries
        }
    }

    private func saveIndex() {
        let payload = VaultIndexPayload(version: 1, folders: folders, entries: entries)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let plain = try? encoder.encode(payload),
              let enc = encryptSmallBlob(plain) else {
            return
        }
        try? enc.write(to: indexURL, options: .atomic)
    }

    // MARK: - Thumbnail Generation Helpers

    private static func generateThumbnailJPEG(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = true
            opts.isSynchronous = false

            let lock = NSLock()
            var resumed = false

            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 320, height: 320),
                contentMode: .aspectFill,
                options: opts
            ) { image, _ in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                let data = image.flatMap { resizeJPEG($0, maxSide: 320) }
                continuation.resume(returning: data)
            }
        }
    }

    private static func resizeJPEG(_ image: UIImage, maxSide: CGFloat) -> Data? {
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return image.jpegData(compressionQuality: 0.72) }
        let scale = min(1.0, maxSide / max(w, h))
        let target = CGSize(width: w * scale, height: h * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.72)
    }
}
