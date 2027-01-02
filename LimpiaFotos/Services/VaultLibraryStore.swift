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

    @Published var linkedTelegramTitle: String = UserDefaults.standard.string(forKey: "limpiafotos_vault_tg_title_v1") ?? ""
    @Published var linkedTelegramURL: String = UserDefaults.standard.string(forKey: "limpiafotos_vault_tg_url_v1") ?? ""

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

        let entry = VaultEntry(
            id: entryId,
            folderId: folderId,
            originalFilename: item.filename,
            mediaKind: item.isVideo ? "video" : "photo",
            originalSize: item.sizeBytes,
            createdAt: Date(),
            vaultFilename: finalFilename,
            thumbFilename: thumbFilename,
            backedUpToCloud: false
        )
        entries.insert(entry, at: 0)
        saveIndex()
        return entry
    }

    func addLocalDocument(
        sourceURL: URL,
        folderId: UUID,
        password: String,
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

        let entry = VaultEntry(
            id: entryId,
            folderId: folderId,
            originalFilename: origName,
            mediaKind: kind,
            originalSize: origSize,
            createdAt: Date(),
            vaultFilename: finalFilename,
            thumbFilename: thumbFilename,
            backedUpToCloud: false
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

    // MARK: - Linked Google Drive Folder (via iOS Files security-scoped bookmark, ZERO API!)

    func linkDriveFolder(url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: Self.driveBookmarkKey)
            UserDefaults.standard.set(url.lastPathComponent, forKey: Self.driveFolderNameKey)
            linkedDriveFolderName = url.lastPathComponent
            driveFolderError = nil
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
    }

    func refreshLinkedDriveFolder(at targetSubfolder: URL?) {
        guard let bookmark = UserDefaults.standard.data(forKey: Self.driveBookmarkKey) else {
            linkedDriveItems = []
            linkedDriveCurrentURL = nil
            linkedDriveRootURL = nil
            return
        }

        isLoadingDriveFolder = true
        driveFolderError = nil

        var isStale = false
        guard let resolvedRoot = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            isLoadingDriveFolder = false
            driveFolderError = "Vuelve a vincular tu carpeta de Google Drive (el permiso expiró)."
            return
        }

        if activeSecurityScopedRoot != resolvedRoot {
            stopSecurityScopedAccess()
            if resolvedRoot.startAccessingSecurityScopedResource() {
                activeSecurityScopedRoot = resolvedRoot
            }
        }

        linkedDriveRootURL = resolvedRoot
        let dirToList = targetSubfolder ?? resolvedRoot
        linkedDriveCurrentURL = dirToList

        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var built: [LinkedDriveItem] = []
            var listError: String?
            do {
                let children = try fm.contentsOfDirectory(
                    at: dirToList,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
                for url in children {
                    let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                    let isDir = vals?.isDirectory ?? false
                    let sz = Int64(vals?.fileSize ?? 0)
                    let mod = vals?.contentModificationDate
                    // Show folders and `.lfvault` files (or any media/docs in that private folder)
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

            await MainActor.run {
                self.linkedDriveItems = built
                self.driveFolderError = listError
                self.isLoadingDriveFolder = false
            }
        }
    }

    func createSubfolderInLinkedDrive(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let dir = linkedDriveCurrentURL ?? linkedDriveRootURL else { return false }
        let newDir = dir.appendingPathComponent(trimmed, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
            refreshLinkedDriveFolder(at: dir)
            return true
        } catch {
            driveFolderError = "No se pudo crear la carpeta en Drive: \(error.localizedDescription)"
            return false
        }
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
