import BackgroundTasks
import CryptoKit
import Foundation
import Network
import Photos
import SwiftUI
import UIKit
import Vision

private struct ImageAnalysisOutput {
    let quality: QualityMetrics
    let featurePrint: VNFeaturePrintObservation?
    let category: ImageCategory
    let faceCount: Int
}

@MainActor
final class PhotoAnalyzer: ObservableObject {
    static let shared = PhotoAnalyzer()
    static let bgProcessingTaskIdentifier = "com.limpiafotos.app.scan"
    private static let personNamesKey = "limpiafotos_person_names_v1"
    private static let mergedPersonsKey = "limpiafotos_merged_persons_v1"
    private static let icloudWiFiKey = "limpiafotos_icloud_wifi_v1"
    private static let backedUpKey = "limpiafotos_backed_up_drive_v1"

    @Published var authorizationStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var isScanning: Bool = false
    @Published var showScanningBanner: Bool = false
    @Published var progress: Double = 0
    @Published var statusMessage: String = "Listo para analizar tu fototeca"
    @Published var errorMessage: String?

    @Published var itemsById: [String: MediaItem] = [:]
    @Published var allItems: [MediaItem] = []
    @Published var duplicateGroups: [DuplicateGroup] = []
    @Published var similarGroups: [SimilarGroup] = []
    @Published var heavyVideos: [MediaItem] = []
    @Published var blurryItems: [MediaItem] = []
    @Published var darkItems: [MediaItem] = []
    @Published var screenshotItems: [MediaItem] = []
    @Published var itemsByCategory: [ImageCategory: [MediaItem]] = [:]
    @Published var whatsappItems: [MediaItem] = []
    @Published var cloudOnlyItems: [MediaItem] = []
    @Published var socialAlbums: [SocialAlbumGroup] = []
    @Published var personClusters: [PersonCluster] = []
    @Published var faceIndexedCount: Int = 0
    @Published var isClusteringFaces: Bool = false
    @Published var faceClusteringProgress: Double = 0
    @Published var isOnWiFi: Bool = false
    @Published var isAnalyzingICloud: Bool = false
    @Published var isRefreshingICloudSizes: Bool = false
    @Published var allowICloudThumbnailWiFi: Bool = UserDefaults.standard.bool(forKey: "limpiafotos_icloud_wifi_v1") {
        didSet {
            UserDefaults.standard.set(allowICloudThumbnailWiFi, forKey: Self.icloudWiFiKey)
        }
    }

    /// Video/photo IDs confirmed backed up to Google Drive
    @Published var backedUpIds: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "limpiafotos_backed_up_drive_v1") ?? [])
    /// Incoming `.lfvault` file opened from Telegram, Google Drive, or Files
    @Published var incomingVaultURL: URL?

    /// Strictly isolated Hidden album items (loaded ONLY after Face ID unlock, never mixed with allItems)
    @Published var hiddenItems: [MediaItem] = []
    @Published var isLoadingHidden: Bool = false
    @Published var hiddenLoadProgress: Double = 0
    @Published var hiddenLoadStatus: String = ""

    private struct HiddenCachedMeta: Codable {
        let filename: String
        let sizeBytes: Int64
        let isCloudOnly: Bool
    }
    private var hiddenMetaCache: [String: HiddenCachedMeta] = [:]
    private var hiddenMetaCacheLoaded: Bool = false

    /// Safe staging queue before asking iOS to delete assets
    @Published var trashQueue: Set<String> = []
    @Published var trashOrder: [String] = []
    @Published var trashReasons: [String: String] = [:]
    @Published var settings = AnalysisSettings()
    @Published var hasCompletedScan: Bool = false
    @Published var lastFreedBytes: Int64 = 0
    @Published var cachedCountLoaded: Int = 0

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.limpiafotos.wifi.monitor")
    private var featurePrints: [String: VNFeaturePrintObservation] = [:]
    private var faceDescriptors: [String: [CachedFaceDescriptor]] = [:]
    private var cachedSimilarGroupIds: [[String]] = []
    private var cachedPersonClusterIds: [[String]] = []
    private var customPersonNames: [String: String] = (UserDefaults.standard.dictionary(forKey: "limpiafotos_person_names_v1") as? [String: String]) ?? [:]
    private var mergedPersonTarget: [String: String] = (UserDefaults.standard.dictionary(forKey: "limpiafotos_merged_persons_v1") as? [String: String]) ?? [:]
    private var whatsappAssetIds = Set<String>()
    private var socialAlbumAssetMap: [String: Set<String>] = [:]
    private var deletedIds = Set<String>()
    private var scanCancelled: Bool = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var wasInterruptedBySystem: Bool = false

    init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = (path.status == .satisfied) && path.usesInterfaceType(.wifi)
            Task { @MainActor [weak self] in
                self?.isOnWiFi = wifi
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    var backedUpVideosCount: Int {
        heavyVideos.filter { backedUpIds.contains($0.id) }.count
    }

    var backedUpVideoBytes: Int64 {
        heavyVideos.filter { backedUpIds.contains($0.id) }.reduce(0) { $0 + $1.sizeBytes }
    }

    var whatsappTotalBytes: Int64 {
        whatsappItems.reduce(0) { $0 + $1.sizeBytes }
    }

    var whatsappVideoBytes: Int64 {
        whatsappItems.filter { $0.isVideo }.reduce(0) { $0 + $1.sizeBytes }
    }

    var whatsappVideosCount: Int {
        whatsappItems.filter { $0.isVideo }.count
    }

    var whatsappPhotosCount: Int {
        whatsappItems.filter { !$0.isVideo }.count
    }

    var hasPendingUnanalyzedPhotos: Bool {
        allItems.contains { !$0.isVideo && !$0.hasQualityAnalyzed }
    }

    var cloudOnlyCount: Int {
        cloudOnlyItems.count
    }

    var cloudOnlyTotalBytes: Int64 {
        cloudOnlyItems.reduce(0) { $0 + $1.sizeBytes }
    }

    var cloudOnlyVideoBytes: Int64 {
        cloudOnlyItems.filter { $0.isVideo }.reduce(0) { $0 + $1.sizeBytes }
    }

    var cloudOnlyPhotoBytes: Int64 {
        max(0, cloudOnlyTotalBytes - cloudOnlyVideoBytes)
    }

    var cloudOnlyVideosCount: Int {
        cloudOnlyItems.filter { $0.isVideo }.count
    }

    var cloudOnlyPhotosCount: Int {
        max(0, cloudOnlyItems.count - cloudOnlyVideosCount)
    }

    var cloudUnanalyzedPhotosCount: Int {
        cloudOnlyItems.filter { !$0.isVideo && (!$0.hasQualityAnalyzed || $0.sharpness < 0) }.count
    }

    var cloudAnalyzedPhotosCount: Int {
        max(0, cloudOnlyPhotosCount - cloudUnanalyzedPhotosCount)
    }

    var localOnlyTotalBytes: Int64 {
        max(0, totalBytes - cloudOnlyTotalBytes)
    }

    var localOnlyCount: Int {
        max(0, allItems.count - cloudOnlyCount)
    }

    var totalBytes: Int64 {
        allItems.reduce(0) { $0 + $1.sizeBytes }
    }

    var totalVideoBytes: Int64 {
        allItems.filter { $0.isVideo }.reduce(0) { $0 + $1.sizeBytes }
    }

    var totalImageBytes: Int64 {
        totalBytes - totalVideoBytes
    }

    var totalImagesCount: Int {
        allItems.filter { !$0.isVideo }.count
    }

    var totalVideosCount: Int {
        allItems.filter { $0.isVideo }.count
    }

    var trashQueueBytes: Int64 {
        trashQueue.reduce(0) { $0 + (itemsById[$1]?.sizeBytes ?? 0) }
    }

    var duplicateWastedBytes: Int64 {
        duplicateGroups.reduce(0) { $0 + $1.wastedBytes }
    }

    var duplicateExtraCount: Int {
        duplicateGroups.reduce(0) { $0 + max(0, $1.itemIds.count - 1) }
    }

    var similarReclaimableBytes: Int64 {
        similarGroups.reduce(0) { $0 + $1.reclaimableBytes }
    }

    var qualityIssueUniqueIds: Set<String> {
        Set(blurryItems.map(\.id))
            .union(darkItems.map(\.id))
            .union(screenshotItems.map(\.id))
    }

    var estimatedReclaimableBytes: Int64 {
        var ids = Set<String>()
        for g in duplicateGroups {
            for id in g.itemIds where id != g.recommendedKeepId { ids.insert(id) }
        }
        for g in similarGroups {
            for id in g.itemIds where id != g.bestItemId { ids.insert(id) }
        }
        ids.formUnion(qualityIssueUniqueIds)
        return ids.reduce(0) { $0 + (itemsById[$1]?.sizeBytes ?? 0) }
    }

    func requestPermissionAndScan() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorizationStatus = status
        if status == .authorized || status == .limited {
            await startScan(forceFullRescan: false)
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func stopScan() {
        scanCancelled = true
        wasInterruptedBySystem = false
        statusMessage = "Análisis pausado (\(allItems.count) archivos)"
        saveCacheCheckpoint()
        endExtendedBackgroundExecution()
    }

    func saveCacheCheckpoint() {
        guard !allItems.isEmpty else { return }
        AnalysisCache.save(
            items: allItems,
            similarGroups: similarGroups,
            personClusters: personClusters,
            faceDescriptors: faceDescriptors
        )
    }

    func renamePersonCluster(representativeId: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            customPersonNames.removeValue(forKey: representativeId)
        } else {
            customPersonNames[representativeId] = trimmed
        }
        UserDefaults.standard.set(customPersonNames, forKey: Self.personNamesKey)
        recomputeGroups()
    }

    func mergePersonClusters(sourceRepId: String, into targetRepId: String) {
        guard sourceRepId != targetRepId else { return }
        let rootTarget = resolveMergeTarget(targetRepId)
        guard sourceRepId != rootTarget else { return }
        mergedPersonTarget[sourceRepId] = rootTarget
        // Flatten any existing chains pointing to sourceRepId
        for (k, v) in mergedPersonTarget where v == sourceRepId {
            mergedPersonTarget[k] = rootTarget
        }
        UserDefaults.standard.set(mergedPersonTarget, forKey: Self.mergedPersonsKey)
        recomputeGroups()
        saveCacheCheckpoint()
    }

    func resetPersonMerges() {
        mergedPersonTarget.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.mergedPersonsKey)
        recomputeGroups()
        saveCacheCheckpoint()
    }

    private func resolveMergeTarget(_ repId: String) -> String {
        var cur = repId
        var hops = 0
        while let next = mergedPersonTarget[cur], next != cur, hops < 16 {
            cur = next
            hops += 1
        }
        return cur
    }

    func markAsBackedUp(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        backedUpIds.formUnion(ids)
        UserDefaults.standard.set(Array(backedUpIds), forKey: Self.backedUpKey)
    }

    func unmarkBackedUp(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        backedUpIds.subtract(ids)
        UserDefaults.standard.set(Array(backedUpIds), forKey: Self.backedUpKey)
    }

    private static var hiddenCacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("LimpiaFotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hidden_meta_cache.json")
    }

    private func loadHiddenMetaCacheIfNeeded() {
        guard !hiddenMetaCacheLoaded else { return }
        hiddenMetaCacheLoaded = true
        let url = Self.hiddenCacheFileURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: HiddenCachedMeta].self, from: data) else {
            return
        }
        hiddenMetaCache = decoded
    }

    private func saveHiddenMetaCache() {
        let snapshot = hiddenMetaCache
        let url = Self.hiddenCacheFileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Loads ONLY Hidden album photos & videos on demand (strictly isolated from `allItems`).
    /// Uses persistent size/filename cache keyed by asset ID so re-entering Hidden is instant
    /// and only new hidden items are inspected with `PHAssetResource`.
    func loadHiddenItems(forceRefresh: Bool = false) async {
        guard !isLoadingHidden else { return }
        loadHiddenMetaCacheIfNeeded()

        isLoadingHidden = true
        hiddenLoadProgress = 0.05
        hiddenLoadStatus = "Abriendo álbum Oculto..."
        defer {
            isLoadingHidden = false
            hiddenLoadProgress = 1.0
        }

        // Phase A: Fetch hidden PHAssets fast (no fragile NSPredicate on isHidden)
        let fetchedAssets: [PHAsset] = await Task.detached(priority: .userInitiated) {
            var assets: [PHAsset] = []
            var seenIds = Set<String>()

            let fetchOpts = PHFetchOptions()
            fetchOpts.includeHiddenAssets = true
            fetchOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

            let hiddenAlbums = PHAssetCollection.fetchAssetCollections(
                with: .smartAlbum,
                subtype: .smartAlbumAllHidden,
                options: nil
            )
            hiddenAlbums.enumerateObjects { collection, _, _ in
                let result = PHAsset.fetchAssets(in: collection, options: fetchOpts)
                result.enumerateObjects { asset, _, _ in
                    if (asset.mediaType == .image || asset.mediaType == .video),
                       seenIds.insert(asset.localIdentifier).inserted {
                        assets.append(asset)
                    }
                }
            }

            if assets.isEmpty {
                let allOpts = PHFetchOptions()
                allOpts.includeHiddenAssets = true
                allOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let allRes = PHAsset.fetchAssets(with: allOpts)
                allRes.enumerateObjects { asset, _, _ in
                    if asset.isHidden,
                       (asset.mediaType == .image || asset.mediaType == .video),
                       seenIds.insert(asset.localIdentifier).inserted {
                        assets.append(asset)
                    }
                }
            }
            return assets
        }.value

        if fetchedAssets.isEmpty {
            hiddenItems = []
            hiddenLoadStatus = "Sin elementos ocultos visibles"
            return
        }

        // Split into already-cached assets (instant!) vs brand-new assets
        var itemsById: [String: MediaItem] = [:]
        itemsById.reserveCapacity(fetchedAssets.count)
        var uncachedAssets: [PHAsset] = []

        if !forceRefresh {
            for asset in fetchedAssets {
                if let cached = hiddenMetaCache[asset.localIdentifier] {
                    itemsById[asset.localIdentifier] = MediaItem(
                        id: asset.localIdentifier,
                        asset: asset,
                        filename: cached.filename,
                        isVideo: asset.mediaType == .video,
                        sizeBytes: cached.sizeBytes,
                        pixelWidth: asset.pixelWidth,
                        pixelHeight: asset.pixelHeight,
                        duration: asset.duration,
                        creationDate: asset.creationDate,
                        isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
                        isCloudOnly: cached.isCloudOnly
                    )
                } else {
                    uncachedAssets.append(asset)
                }
            }
        } else {
            uncachedAssets = fetchedAssets
        }

        // Fast path: 100% cache hit -> instant display with zero PHAssetResource disk I/O!
        if uncachedAssets.isEmpty {
            hiddenItems = fetchedAssets.compactMap { itemsById[$0.localIdentifier] }
            hiddenLoadStatus = "\(hiddenItems.count) elementos cargados"
            return
        }

        // Phase B: Inspect ONLY new/uncached hidden assets in batches of 100
        let totalNew = uncachedAssets.count
        let batchSize = 100
        var offset = 0
        var cacheDirty = false

        while offset < totalNew {
            let end = min(offset + batchSize, totalNew)
            let slice = Array(uncachedAssets[offset..<end])
            let batch: [MediaItem] = await Task.detached(priority: .userInitiated) {
                var out: [MediaItem] = []
                out.reserveCapacity(slice.count)
                autoreleasepool {
                    for asset in slice {
                        let resources = PHAssetResource.assetResources(for: asset)
                        let primary = resources.first(where: {
                            $0.type == .fullSizeVideo || $0.type == .fullSizePhoto || $0.type == .video || $0.type == .photo
                        }) ?? resources.first
                        let size = Self.extractFileSize(from: resources)
                        let cloudOnly = Self.extractIsCloudOnly(from: resources)
                        let fname = primary?.originalFilename ?? (asset.mediaType == .video ? "Video.MOV" : "Foto.HEIC")
                        out.append(MediaItem(
                            id: asset.localIdentifier,
                            asset: asset,
                            filename: fname,
                            isVideo: asset.mediaType == .video,
                            sizeBytes: size,
                            pixelWidth: asset.pixelWidth,
                            pixelHeight: asset.pixelHeight,
                            duration: asset.duration,
                            creationDate: asset.creationDate,
                            isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
                            isCloudOnly: cloudOnly
                        ))
                    }
                }
                return out
            }.value

            for item in batch {
                itemsById[item.id] = item
                hiddenMetaCache[item.id] = HiddenCachedMeta(
                    filename: item.filename,
                    sizeBytes: item.sizeBytes,
                    isCloudOnly: item.isCloudOnly
                )
                cacheDirty = true
            }

            offset = end
            hiddenLoadProgress = max(0.05, Double(offset) / Double(totalNew))
            hiddenLoadStatus = "Leyendo ocultos nuevos (\(offset)/\(totalNew))..."
        }

        // Prune removed IDs from hidden metadata cache
        let currentIds = Set(fetchedAssets.map(\.localIdentifier))
        let staleCount = hiddenMetaCache.keys.filter { !currentIds.contains($0) }.count
        if staleCount > 0 {
            hiddenMetaCache = hiddenMetaCache.filter { currentIds.contains($0.key) }
            cacheDirty = true
        }
        if cacheDirty {
            saveHiddenMetaCache()
        }

        hiddenItems = fetchedAssets.compactMap { itemsById[$0.localIdentifier] }
        hiddenLoadStatus = "\(hiddenItems.count) elementos cargados"
    }

    func clearHiddenItemsFromMemory() {
        hiddenItems = []
    }

    /// Deletes ONLY selected Hidden assets via native PhotoKit dialog (never touches normal trashQueue).
    func deleteHiddenAssets(_ ids: [String]) async -> Bool {
        let idSet = Set(ids)
        let targets = hiddenItems.filter { idSet.contains($0.id) }
        guard !targets.isEmpty else { return false }

        let assetsToDelete = targets.map(\.asset)
        let bytesToFree = targets.reduce(Int64(0)) { $0 + $1.sizeBytes }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
            }
            hiddenItems.removeAll { idSet.contains($0.id) }
            for id in idSet {
                hiddenMetaCache.removeValue(forKey: id)
            }
            saveHiddenMetaCache()
            lastFreedBytes += bytesToFree
            return true
        } catch {
            errorMessage = "No se completó la eliminación de ocultos: \(error.localizedDescription)"
            return false
        }
    }

    /// Runs on-device FaceNet (InceptionResNetV1 Core ML) with eye-levelled Vision alignment
    /// on 640×640 images ONLY for `.people` photos not yet indexed in `faceDescriptors`.
    func clusterFacesOnDemand(forceReindex: Bool = false) async {
        guard !isClusteringFaces else { return }
        if forceReindex {
            faceDescriptors.removeAll()
            cachedPersonClusterIds.removeAll()
            faceIndexedCount = 0
        }

        let peopleItems = itemsByCategory[.people] ?? []
        let pending = peopleItems.filter { faceDescriptors[$0.id] == nil }
        guard !pending.isEmpty else {
            faceIndexedCount = faceDescriptors.count
            recomputeGroups()
            return
        }

        isClusteringFaces = true
        scanCancelled = false
        faceClusteringProgress = 0.01
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            isClusteringFaces = false
            faceClusteringProgress = 1.0
        }

        let allowNet = allowICloudThumbnailWiFi && isOnWiFi
        var localDescriptors = faceDescriptors
        let total = pending.count
        let chunkSize = 3
        var offset = 0

        while offset < total {
            if scanCancelled { break }
            let end = min(offset + chunkSize, total)
            let chunk = Array(pending[offset..<end]).filter { !deletedIds.contains($0.id) }

            let chunkResults: [(String, [CachedFaceDescriptor])] = await withTaskGroup(of: (String, [CachedFaceDescriptor]).self) { group in
                for item in chunk {
                    let asset = item.asset
                    let itemId = item.id
                    let netOK = allowNet && item.isCloudOnly
                    group.addTask(priority: .userInitiated) {
                        guard let cgImage = await Self.requestFaceAnalysisCGImage(for: asset, allowNetwork: netOK) else {
                            return (itemId, [])
                        }
                        let faces = autoreleasepool {
                            FaceRecognitionService.shared.extractFaces(from: cgImage, maxFaces: 5)
                        }
                        return (itemId, faces)
                    }
                }
                var out: [(String, [CachedFaceDescriptor])] = []
                out.reserveCapacity(chunk.count)
                for await pair in group {
                    out.append(pair)
                }
                return out
            }

            for (itemId, faces) in chunkResults {
                localDescriptors[itemId] = faces
            }

            offset = end
            faceClusteringProgress = Double(offset) / Double(total)
            faceIndexedCount = localDescriptors.count

            if offset % 45 == 0 && offset < total {
                faceDescriptors = localDescriptors.filter { !deletedIds.contains($0.key) }
                recomputeGroups()
                saveCacheCheckpoint()
            }
        }

        faceDescriptors = localDescriptors.filter { !deletedIds.contains($0.key) }
        faceIndexedCount = faceDescriptors.count
        recomputeGroups()
        saveCacheCheckpoint()
    }

    /// Refreshes exact original file sizes and local/iCloud status from Photos metadata (zero downloads).
    func refreshICloudMetadata() async {
        guard !isScanning, !isRefreshingICloudSizes, !allItems.isEmpty else { return }
        isRefreshingICloudSizes = true
        defer { isRefreshingICloudSizes = false }

        var working = allItems
        let total = working.count
        let batchSize = 250
        var offset = 0
        while offset < total {
            let end = min(offset + batchSize, total)
            let assetsSlice = working[offset..<end].map(\.asset)
            let updatedMeta: [(Int64, Bool)] = await Task.detached(priority: .userInitiated) {
                var out: [(Int64, Bool)] = []
                out.reserveCapacity(assetsSlice.count)
                autoreleasepool {
                    for asset in assetsSlice {
                        let resources = PHAssetResource.assetResources(for: asset)
                        let size = Self.extractFileSize(from: resources)
                        let cloudOnly = Self.extractIsCloudOnly(from: resources)
                        out.append((size, cloudOnly))
                    }
                }
                return out
            }.value

            for i in 0..<updatedMeta.count {
                let idx = offset + i
                if updatedMeta[i].0 > 0 {
                    working[idx].sizeBytes = updatedMeta[i].0
                }
                working[idx].isCloudOnly = updatedMeta[i].1
            }
            offset = end
        }

        publishWorkingItems(working, settings: settings)
        saveCacheCheckpoint()
    }

    /// Downloads ONLY tiny (~20 KB, 256×256 fastFormat) thumbnails over Wi-Fi for unanalyzed iCloud-only photos
    /// so they can be classified (Caras, Tickets, Productos, Borrosas, Similares) without downloading originals or videos.
    func analyzeICloudThumbnails() async {
        guard !isScanning else { return }
        guard isOnWiFi else {
            errorMessage = "Conéctate a una red Wi-Fi para analizar miniaturas de iCloud sin consumir datos móviles."
            return
        }

        let currentSettings = settings
        var workingItems = allItems
        let pendingIndices = workingItems.indices.filter { idx in
            let item = workingItems[idx]
            return !item.isVideo && item.isCloudOnly && (!item.hasQualityAnalyzed || item.sharpness < 0)
        }

        guard !pendingIndices.isEmpty else {
            statusMessage = "Todas las fotos en iCloud ya fueron analizadas"
            return
        }

        isScanning = true
        isAnalyzingICloud = true
        showScanningBanner = true
        scanCancelled = false
        progress = 0.01
        statusMessage = "Miniaturas iCloud por Wi-Fi (0/\(pendingIndices.count))..."
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            isAnalyzingICloud = false
            isScanning = false
            showScanningBanner = false
            endExtendedBackgroundExecution()
        }

        var prints = featurePrints
        let total = pendingIndices.count
        let chunkSize = 4
        var processed = 0
        var succeeded = 0
        var stoppedForWiFi = false

        var offset = 0
        while offset < total {
            if scanCancelled { break }
            if !isOnWiFi {
                stoppedForWiFi = true
                break
            }

            let end = min(offset + chunkSize, total)
            let chunk = Array(pendingIndices[offset..<end]).filter { !deletedIds.contains(workingItems[$0].id) }

            let batchResults: [(Int, ImageAnalysisOutput?)] = await withTaskGroup(of: (Int, ImageAnalysisOutput?).self) { group in
                for idx in chunk {
                    let asset = workingItems[idx].asset
                    let isShot = workingItems[idx].isScreenshot
                    group.addTask(priority: .utility) {
                        guard let cgImage = await Self.requestAnalysisCGImage(for: asset, allowNetwork: true) else {
                            return (idx, nil)
                        }
                        let output = autoreleasepool {
                            Self.analyzeSingleImage(cgImage: cgImage, isScreenshot: isShot)
                        }
                        return (idx, output)
                    }
                }
                var collected: [(Int, ImageAnalysisOutput?)] = []
                collected.reserveCapacity(chunk.count)
                for await res in group {
                    collected.append(res)
                }
                return collected
            }

            for (idx, maybeOutput) in batchResults {
                let item = workingItems[idx]
                if deletedIds.contains(item.id) { continue }
                if let analysis = maybeOutput {
                    workingItems[idx].sharpness = analysis.quality.sharpness
                    workingItems[idx].brightness = analysis.quality.brightness
                    workingItems[idx].darkRatio = analysis.quality.darkRatio
                    workingItems[idx].hasQualityAnalyzed = true
                    workingItems[idx].category = analysis.category
                    workingItems[idx].faceCount = analysis.faceCount
                    workingItems[idx].qualityScore = ImageQualityMetrics.qualityScore(
                        sharpness: analysis.quality.sharpness,
                        width: item.pixelWidth,
                        height: item.pixelHeight,
                        brightness: analysis.quality.brightness
                    )
                    if let fp = analysis.featurePrint {
                        prints[item.id] = fp
                    }
                    succeeded += 1
                }
            }

            processed = end
            progress = min(0.96, max(0.02, Double(processed) / Double(total)))
            statusMessage = "iCloud Wi-Fi (\(processed)/\(total))..."

            if processed % 120 == 0 && processed < total {
                featurePrints = prints.filter { !deletedIds.contains($0.key) }
                publishWorkingItems(workingItems, settings: currentSettings)
                saveCacheCheckpoint()
            }

            offset = end
        }

        featurePrints = prints.filter { !deletedIds.contains($0.key) }
        publishWorkingItems(workingItems, settings: currentSettings)
        saveCacheCheckpoint()

        progress = 1.0
        if stoppedForWiFi {
            statusMessage = "Pausado: sin Wi-Fi (\(succeeded) fotos iCloud analizadas)"
        } else if scanCancelled {
            statusMessage = "Pausado (\(succeeded) fotos iCloud analizadas)"
        } else {
            statusMessage = "Listo: \(succeeded) fotos de iCloud analizadas"
        }
    }

    /// Called when the user switches apps or locks the screen: requests extended iOS background time,
    /// saves progress to disk, and schedules a BGProcessingTask so iOS can continue while idle/charging.
    func handleDidEnterBackground() {
        saveCacheCheckpoint()
        if isScanning {
            beginExtendedBackgroundExecution()
            scheduleBackgroundProcessingTask()
        } else if hasPendingUnanalyzedPhotos && !scanCancelled {
            scheduleBackgroundProcessingTask()
        }
    }

    /// Called when the user returns to LimpiaFotos: cleans up background task and auto-resumes if iOS paused it.
    func handleDidBecomeActive() {
        endExtendedBackgroundExecution()
        if wasInterruptedBySystem && !isScanning && hasPendingUnanalyzedPhotos {
            wasInterruptedBySystem = false
            Task {
                await startScan(forceFullRescan: false)
            }
        }
    }

    private func beginExtendedBackgroundExecution() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "LimpiaFotosBackgroundScan") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isScanning {
                    self.wasInterruptedBySystem = true
                    self.scanCancelled = true
                    self.saveCacheCheckpoint()
                    self.scheduleBackgroundProcessingTask()
                }
                self.endExtendedBackgroundExecution()
            }
        }
    }

    private func endExtendedBackgroundExecution() {
        guard backgroundTaskID != .invalid else { return }
        let idToEnd = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(idToEnd)
    }

    func scheduleBackgroundProcessingTask() {
        let request = BGProcessingTaskRequest(identifier: Self.bgProcessingTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15)
        try? BGTaskScheduler.shared.submit(request)
    }

    func handleBackgroundProcessingTask(_ task: BGProcessingTask) {
        task.expirationHandler = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.wasInterruptedBySystem = true
                self.scanCancelled = true
                self.saveCacheCheckpoint()
                if self.hasPendingUnanalyzedPhotos {
                    self.scheduleBackgroundProcessingTask()
                }
                task.setTaskCompleted(success: false)
            }
        }

        Task { @MainActor in
            if !self.isScanning {
                await self.startScan(forceFullRescan: false)
            }
            let finishedAll = !self.hasPendingUnanalyzedPhotos
            if !finishedAll {
                self.scheduleBackgroundProcessingTask()
            }
            task.setTaskCompleted(success: finishedAll)
        }
    }

    func startScan(forceFullRescan: Bool = false) async {
        guard !isScanning else { return }
        isScanning = true
        scanCancelled = false
        deletedIds.removeAll()
        progress = 0.01
        errorMessage = nil
        statusMessage = forceFullRescan ? "Reiniciando análisis completo..." : "Cargando memoria caché..."
        if forceFullRescan {
            AnalysisCache.clear()
            featurePrints.removeAll()
            faceDescriptors.removeAll()
            faceIndexedCount = 0
            cachedSimilarGroupIds.removeAll()
            cachedPersonClusterIds.removeAll()
            cachedCountLoaded = 0
        }
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            isScanning = false
            showScanningBanner = false
            endExtendedBackgroundExecution()
        }

        let currentSettings = settings

        // Phase 0: Load disk cache (preserves prior scan across app restarts and IPA updates)
        let cachePayload: AnalysisCachePayload? = forceFullRescan ? nil : await Task.detached(priority: .userInitiated) {
            AnalysisCache.load()
        }.value

        let cachedRecords = cachePayload?.records ?? [:]
        if let savedGroups = cachePayload?.similarGroupIds {
            cachedSimilarGroupIds = savedGroups
        }
        if let savedPeople = cachePayload?.personClusterIds {
            cachedPersonClusterIds = savedPeople
        }
        if let savedFaces = cachePayload?.faceDescriptors {
            faceDescriptors = savedFaces
            faceIndexedCount = savedFaces.count
        }

        // Phase 1A: Instant PHAsset fetch + WhatsApp & social app album IDs (~0.2s even for 50,000 items)
        statusMessage = "Leyendo catálogo de Fotos..."
        let (fetchedAssets, fetchedWhatsAppIds, fetchedSocialMap): ([PHAsset], Set<String>, [String: Set<String>]) = await Task.detached(priority: .userInitiated) {
            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: fetchOptions)
            var list: [PHAsset] = []
            list.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, _ in
                if asset.mediaType == .image || asset.mediaType == .video {
                    list.append(asset)
                }
            }

            // Detect assets inside social / messaging / editor albums in Photos
            let knownSocialKeywords = [
                "whatsapp", "instagram", "tiktok", "facebook", "telegram",
                "snapchat", "capcut", "messenger", "pinterest", "twitter", "reddit"
            ]
            var waIds = Set<String>()
            var albumMap: [String: Set<String>] = [:]
            let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            albums.enumerateObjects { collection, _, _ in
                guard let rawTitle = collection.localizedTitle, !rawTitle.isEmpty else { return }
                let lower = rawTitle.lowercased()
                let isSocial = knownSocialKeywords.contains { lower.contains($0) }
                guard isSocial else { return }

                let assetsInAlbum = PHAsset.fetchAssets(in: collection, options: nil)
                guard assetsInAlbum.count > 0 else { return }
                var ids = albumMap[rawTitle] ?? Set<String>()
                assetsInAlbum.enumerateObjects { asset, _, _ in
                    ids.insert(asset.localIdentifier)
                    if lower.contains("whatsapp") {
                        waIds.insert(asset.localIdentifier)
                    }
                }
                albumMap[rawTitle] = ids
            }
            return (list, waIds, albumMap)
        }.value

        whatsappAssetIds = fetchedWhatsAppIds
        socialAlbumAssetMap = fetchedSocialMap

        let totalAssets = fetchedAssets.count
        if totalAssets == 0 {
            allItems = []
            recomputeGroups(using: currentSettings)
            progress = 1.0
            hasCompletedScan = true
            statusMessage = "No se encontraron fotos ni videos"
            return
        }

        // Phase 1B: Hydrate from cache instantly; only query PHAssetResource for brand-new assets
        var workingItems: [MediaItem] = []
        workingItems.reserveCapacity(totalAssets)
        var uncachedAssets: [PHAsset] = []
        uncachedAssets.reserveCapacity(totalAssets)
        var reusedCount = 0

        for asset in fetchedAssets {
            let id = asset.localIdentifier
            let isShot = asset.mediaSubtypes.contains(.photoScreenshot)
            if let rec = cachedRecords[id] {
                var item = MediaItem(
                    id: id,
                    asset: asset,
                    filename: rec.filename,
                    isVideo: asset.mediaType == .video,
                    sizeBytes: rec.sizeBytes,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    duration: asset.duration,
                    creationDate: asset.creationDate,
                    isScreenshot: isShot,
                    isCloudOnly: rec.isCloudOnly
                )
                item.sha256 = rec.sha256
                item.sharpness = rec.sharpness
                item.brightness = rec.brightness
                item.darkRatio = rec.darkRatio
                item.qualityScore = rec.qualityScore
                item.hasQualityAnalyzed = rec.hasQualityAnalyzed
                item.category = rec.category
                item.faceCount = rec.faceCount
                workingItems.append(item)
                reusedCount += 1
            } else {
                uncachedAssets.append(asset)
            }
        }

        cachedCountLoaded = reusedCount

        // If we already loaded cached items, unlock the UI IMMEDIATELY (< 0.5s!)
        if reusedCount > 0 {
            let existingIds = Set(fetchedAssets.map(\.localIdentifier))
            trashQueue = trashQueue.intersection(existingIds)
            trashOrder.removeAll { !trashQueue.contains($0) }
            publishWorkingItems(workingItems, settings: currentSettings)
            hasCompletedScan = true
        }

        // Fetch file sizes only for new uncached assets in batches
        if !uncachedAssets.isEmpty {
            showScanningBanner = true
            let totalNew = uncachedAssets.count
            statusMessage = reusedCount > 0
                ? "Leyendo \(totalNew) archivos nuevos..."
                : "Leyendo tamaños (0/\(totalNew))..."

            let batchSize = 200
            var offset = 0
            while offset < totalNew {
                if scanCancelled { break }
                let end = min(offset + batchSize, totalNew)
                let slice = Array(uncachedAssets[offset..<end])

                let batchItems: [MediaItem] = await Task.detached(priority: .userInitiated) {
                    var out: [MediaItem] = []
                    out.reserveCapacity(slice.count)
                    autoreleasepool {
                        for asset in slice {
                            let resources = PHAssetResource.assetResources(for: asset)
                            let primary = resources.first(where: {
                                $0.type == .fullSizeVideo || $0.type == .fullSizePhoto || $0.type == .video || $0.type == .photo
                            }) ?? resources.first

                            let size = Self.extractFileSize(from: resources)
                            let isCloudOnly = Self.extractIsCloudOnly(from: resources)
                            let fname = primary?.originalFilename ?? (asset.mediaType == .video ? "Video.MOV" : "Foto.HEIC")
                            let isShot = asset.mediaSubtypes.contains(.photoScreenshot)

                            var item = MediaItem(
                                id: asset.localIdentifier,
                                asset: asset,
                                filename: fname,
                                isVideo: asset.mediaType == .video,
                                sizeBytes: size,
                                pixelWidth: asset.pixelWidth,
                                pixelHeight: asset.pixelHeight,
                                duration: asset.duration,
                                creationDate: asset.creationDate,
                                isScreenshot: isShot,
                                isCloudOnly: isCloudOnly
                            )
                            if isShot {
                                item.category = .screenshots
                            }
                            out.append(item)
                        }
                    }
                    return out
                }.value

                workingItems.append(contentsOf: batchItems)
                offset = end
                progress = 0.02 + 0.23 * (Double(offset) / Double(totalNew))
                statusMessage = reusedCount > 0
                    ? "Archivos nuevos (\(offset)/\(totalNew))..."
                    : "Leyendo tamaños (\(offset)/\(totalNew))..."
            }
        }

        // Keep newest-first ordering
        workingItems.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }

        let existingIds = Set(workingItems.map(\.id))
        trashQueue = trashQueue.intersection(existingIds)
        trashOrder.removeAll { !trashQueue.contains($0) }
        publishWorkingItems(workingItems, settings: currentSettings)
        hasCompletedScan = true

        if scanCancelled {
            saveCacheCheckpoint()
            progress = 1.0
            return
        }

        // Phase 2: Exact duplicate detection (only hash candidates missing sha256)
        let sizeBuckets = Dictionary(grouping: workingItems.indices.filter { workingItems[$0].sizeBytes > 0 && !workingItems[$0].isCloudOnly }) {
            workingItems[$0].sizeBytes
        }
        let dupCandidateIndices = sizeBuckets.values
            .filter { $0.count >= 2 }
            .flatMap { $0 }
            .filter { workingItems[$0].sha256 == nil }

        // Phase 3 candidates: only images not yet analyzed!
        let pendingImageIndices = workingItems.indices.filter { !workingItems[$0].isVideo && !workingItems[$0].hasQualityAnalyzed }

        // Fast-path exit: everything is already cached and nothing new needs analysis!
        if uncachedAssets.isEmpty && dupCandidateIndices.isEmpty && pendingImageIndices.isEmpty {
            progress = 1.0
            statusMessage = "Listo (\(allItems.count) archivos en caché)"
            return
        }

        showScanningBanner = true

        if !dupCandidateIndices.isEmpty {
            statusMessage = "Buscando duplicados exactos..."
            let totalDupCands = dupCandidateIndices.count
            for (step, idx) in dupCandidateIndices.enumerated() {
                if scanCancelled { break }
                if deletedIds.contains(workingItems[idx].id) { continue }
                let asset = workingItems[idx].asset
                let digest = await Self.computeSHA256(for: asset)
                workingItems[idx].sha256 = digest ?? "unavailable"
                if step % 3 == 0 || step == totalDupCands - 1 {
                    progress = 0.25 + 0.20 * (Double(step + 1) / Double(totalDupCands))
                    statusMessage = "Duplicados (\(step + 1)/\(totalDupCands))..."
                }
            }
            publishWorkingItems(workingItems, settings: currentSettings)
            saveCacheCheckpoint()
        }
        progress = 0.45

        if scanCancelled {
            progress = 1.0
            return
        }

        if !pendingImageIndices.isEmpty {
            let totalPending = pendingImageIndices.count
            var prints = featurePrints
            prints.reserveCapacity(prints.count + totalPending)

            statusMessage = "Clasificando y analizando fotos (0/\(totalPending))..."
            for (step, idx) in pendingImageIndices.enumerated() {
                if scanCancelled { break }
                let item = workingItems[idx]
                if deletedIds.contains(item.id) { continue }

                let canFetchCloudThumb = allowICloudThumbnailWiFi && isOnWiFi && item.isCloudOnly
                if let cgImage = await Self.requestAnalysisCGImage(for: item.asset, allowNetwork: canFetchCloudThumb) {
                    let isShot = item.isScreenshot
                    let analysis = await Task.detached(priority: .utility) { () -> ImageAnalysisOutput in
                        autoreleasepool {
                            Self.analyzeSingleImage(cgImage: cgImage, isScreenshot: isShot)
                        }
                    }.value

                    workingItems[idx].sharpness = analysis.quality.sharpness
                    workingItems[idx].brightness = analysis.quality.brightness
                    workingItems[idx].darkRatio = analysis.quality.darkRatio
                    workingItems[idx].hasQualityAnalyzed = true
                    workingItems[idx].category = analysis.category
                    workingItems[idx].faceCount = analysis.faceCount
                    workingItems[idx].qualityScore = ImageQualityMetrics.qualityScore(
                        sharpness: analysis.quality.sharpness,
                        width: item.pixelWidth,
                        height: item.pixelHeight,
                        brightness: analysis.quality.brightness
                    )
                    if let fp = analysis.featurePrint {
                        prints[item.id] = fp
                    }
                } else {
                    // Unavailable locally (e.g. iCloud-only): mark as processed with sentinel sharpness = -1
                    // so we don't re-scan it on every app launch and don't flag it as blurry/dark.
                    workingItems[idx].sharpness = -1
                    workingItems[idx].hasQualityAnalyzed = true
                    workingItems[idx].category = item.isScreenshot ? .screenshots : .other
                }

                if step % 12 == 0 || step == totalPending - 1 {
                    progress = 0.45 + 0.50 * (Double(step + 1) / Double(totalPending))
                    statusMessage = "Analizando fotos (\(step + 1)/\(totalPending))..."
                }

                // Publish results & checkpoint cache every 250 photos so closing the app never loses progress
                if step > 0 && step % 250 == 0 {
                    featurePrints = prints.filter { !deletedIds.contains($0.key) }
                    publishWorkingItems(workingItems, settings: currentSettings)
                    saveCacheCheckpoint()
                }
            }

            featurePrints = prints.filter { !deletedIds.contains($0.key) }
        }

        progress = 0.96
        statusMessage = "Guardando resultados..."
        publishWorkingItems(workingItems, settings: currentSettings)
        saveCacheCheckpoint()

        progress = 1.0
        statusMessage = scanCancelled
            ? "Análisis pausado (\(allItems.count) archivos)"
            : "Listo (\(allItems.count) archivos analizados)"
    }

    private func publishWorkingItems(_ items: [MediaItem], settings: AnalysisSettings) {
        allItems = items.filter { !deletedIds.contains($0.id) }
        recomputeGroups(using: settings)
    }

    /// Recomputes duplicates, Vision similarity clusters, quality flags, and smart categories.
    func recomputeGroups(using customSettings: AnalysisSettings? = nil) {
        let cfg = customSettings ?? settings
        var updated = allItems.filter { !deletedIds.contains($0.id) }

        // 1. Flag blurry, dark, screenshots, heavy videos, and WhatsApp album membership
        let minHeavyBytes = Int64(cfg.heavyVideoMinMB * 1_048_576.0)
        for i in updated.indices {
            updated[i].flags = []
            updated[i].isFromWhatsApp = whatsappAssetIds.contains(updated[i].id)
            if updated[i].isVideo {
                if updated[i].sizeBytes >= minHeavyBytes {
                    updated[i].flags.insert(.heavyVideo)
                }
            } else {
                let hasRealMetrics = updated[i].hasQualityAnalyzed && updated[i].sharpness >= 0
                updated[i].isBlurry = hasRealMetrics && !updated[i].isScreenshot && updated[i].sharpness < cfg.blurThreshold
                updated[i].isDark = hasRealMetrics && (updated[i].brightness < cfg.darkThreshold || updated[i].darkRatio > 0.80)
                if updated[i].isScreenshot {
                    updated[i].flags.insert(.screenshot)
                    updated[i].category = .screenshots
                }
                if updated[i].isBlurry { updated[i].flags.insert(.blurry) }
                if updated[i].isDark { updated[i].flags.insert(.dark) }
            }
        }

        // 2. Exact duplicate groups by SHA-256
        var shaMap: [String: [Int]] = [:]
        for i in updated.indices {
            if let sha = updated[i].sha256, sha != "unavailable" {
                shaMap[sha, default: []].append(i)
            }
        }

        var dGroups: [DuplicateGroup] = []
        for (sha, indices) in shaMap where indices.count >= 2 {
            let sorted = indices.sorted { a, b in
                let da = updated[a].creationDate ?? Date.distantFuture
                let db = updated[b].creationDate ?? Date.distantFuture
                return da < db
            }
            let keepIdx = sorted[0]
            for idx in sorted.dropFirst() {
                updated[idx].flags.insert(.duplicate)
            }
            let sz = updated[keepIdx].sizeBytes
            dGroups.append(DuplicateGroup(
                id: "dup_\(sha.prefix(10))",
                sha256: sha,
                isVideo: updated[keepIdx].isVideo,
                sizeBytes: sz,
                wastedBytes: sz * Int64(sorted.count - 1),
                recommendedKeepId: updated[keepIdx].id,
                itemIds: sorted.map { updated[$0].id }
            ))
        }
        dGroups.sort { $0.wastedBytes > $1.wastedBytes }

        // 3. Visually similar / burst photo clusters (from live Vision prints + persisted cached groups)
        let indexById = Dictionary(uniqueKeysWithValues: updated.enumerated().map { ($0.element.id, $0.offset) })
        var sGroups: [SimilarGroup] = []
        var usedInNewClusters = Set<String>()

        var seenSha = Set<String>()
        var candIndices: [Int] = []
        for i in updated.indices {
            guard !updated[i].isVideo, featurePrints[updated[i].id] != nil else { continue }
            if let sha = updated[i].sha256 {
                if seenSha.contains(sha) { continue }
                seenSha.insert(sha)
            }
            candIndices.append(i)
        }

        let n = candIndices.count
        if n >= 2 {
            var parent = Array(0..<n)
            func find(_ x: Int) -> Int {
                var cur = x
                while parent[cur] != cur {
                    parent[cur] = parent[parent[cur]]
                    cur = parent[cur]
                }
                return cur
            }
            func union(_ a: Int, _ b: Int) {
                let ra = find(a), rb = find(b)
                if ra != rb { parent[rb] = ra }
            }

            let windowLimit = n <= 800 ? n : 120
            for i in 0..<n {
                guard let fpA = featurePrints[updated[candIndices[i]].id] else { continue }
                let upper = min(n, i + 1 + windowLimit)
                for j in (i + 1)..<upper {
                    guard let fpB = featurePrints[updated[candIndices[j]].id] else { continue }
                    var dist: Float = 999
                    if (try? fpA.computeDistance(&dist, to: fpB)) != nil, dist <= cfg.similarityThreshold {
                        union(i, j)
                    }
                }
            }

            var clusterBuckets: [Int: [Int]] = [:]
            for i in 0..<n {
                clusterBuckets[find(i), default: []].append(candIndices[i])
            }

            for (root, memberIndices) in clusterBuckets where memberIndices.count >= 2 {
                let ranked = memberIndices.sorted { a, b in
                    if updated[a].qualityScore != updated[b].qualityScore {
                        return updated[a].qualityScore > updated[b].qualityScore
                    }
                    return updated[a].sharpness > updated[b].sharpness
                }
                let bestId = updated[ranked[0]].id
                var reclaim: Int64 = 0
                for idx in ranked.dropFirst() {
                    updated[idx].flags.insert(.similar)
                    reclaim += updated[idx].sizeBytes
                }
                let ids = ranked.map { updated[$0].id }
                usedInNewClusters.formUnion(ids)
                sGroups.append(SimilarGroup(
                    id: "sim_\(root)",
                    bestItemId: bestId,
                    reclaimableBytes: reclaim,
                    itemIds: ids
                ))
            }
        }

        // Preserve cached similar groups for assets loaded from disk cache
        for (cIdx, rawIds) in cachedSimilarGroupIds.enumerated() {
            let validIndices = rawIds.compactMap { id -> Int? in
                guard !usedInNewClusters.contains(id), let idx = indexById[id] else { return nil }
                return idx
            }
            guard validIndices.count >= 2 else { continue }
            let ranked = validIndices.sorted { a, b in
                if updated[a].qualityScore != updated[b].qualityScore {
                    return updated[a].qualityScore > updated[b].qualityScore
                }
                return updated[a].sharpness > updated[b].sharpness
            }
            let bestId = updated[ranked[0]].id
            var reclaim: Int64 = 0
            for idx in ranked.dropFirst() {
                updated[idx].flags.insert(.similar)
                reclaim += updated[idx].sizeBytes
            }
            sGroups.append(SimilarGroup(
                id: "csim_\(cIdx)",
                bestItemId: bestId,
                reclaimableBytes: reclaim,
                itemIds: ranked.map { updated[$0].id }
            ))
        }

        sGroups.sort { $0.reclaimableBytes > $1.reclaimableBytes }

        // 4. Smart image categories map
        var catMap: [ImageCategory: [MediaItem]] = [:]
        for cat in ImageCategory.allCases {
            catMap[cat] = []
        }
        for item in updated where !item.isVideo {
            catMap[item.category, default: []].append(item)
        }

        allItems = updated
        itemsById = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        duplicateGroups = dGroups
        similarGroups = sGroups
        heavyVideos = updated.filter { $0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        blurryItems = updated.filter { $0.isBlurry }
        darkItems = updated.filter { $0.isDark }
        screenshotItems = updated.filter { $0.isScreenshot }
        itemsByCategory = catMap
        whatsappItems = updated.filter { $0.isFromWhatsApp }
        cloudOnlyItems = updated.filter { $0.isCloudOnly }.sorted { $0.sizeBytes > $1.sizeBytes }

        let byId = itemsById
        var builtSocial: [SocialAlbumGroup] = []
        for (title, rawIds) in socialAlbumAssetMap {
            let live = updated.filter { rawIds.contains($0.id) }
            guard !live.isEmpty else { continue }
            let totalB = live.reduce(Int64(0)) { $0 + $1.sizeBytes }
            let vids = live.filter { $0.isVideo }.count
            let photos = live.count - vids
            let meta = Self.socialAlbumAppearance(for: title)
            builtSocial.append(SocialAlbumGroup(
                id: title,
                title: title,
                itemIds: live.map(\.id),
                totalBytes: totalB,
                photosCount: photos,
                videosCount: vids,
                systemImage: meta.0,
                tintColor: meta.1
            ))
        }
        _ = byId
        builtSocial.sort { $0.totalBytes > $1.totalBytes }
        socialAlbums = builtSocial

        // 5. FaceNet 128-D Person Clusters (running centroid + second-pass merge + user merges)
        personClusters = buildPersonClusters(from: updated, indexById: indexById, threshold: cfg.faceDistanceThreshold)
    }

    private func buildPersonClusters(
        from updated: [MediaItem],
        indexById: [String: Int],
        threshold: Float
    ) -> [PersonCluster] {
        struct FaceOccurrence {
            let photoId: String
            let desc: CachedFaceDescriptor
            let rankScore: Double
        }

        struct MutableCluster {
            var repPhotoId: String
            var repFaceBox: CGRect
            var protoEmbedding: [Float]
            var centroid: [Float]
            var embeddings: [[Float]]
            var photoIds: [String]
            var photoIdSet: Set<String>
        }

        // Gather all FaceNet 128-D face occurrences from live photos
        var occurrences: [FaceOccurrence] = []
        for item in updated where !item.isVideo {
            guard let faces = faceDescriptors[item.id], !faces.isEmpty else { continue }
            for face in faces where face.embedding.count == 128 {
                let area = face.boxW * face.boxH
                let score = area * 100.0 + item.qualityScore * 0.25
                occurrences.append(FaceOccurrence(photoId: item.id, desc: face, rankScore: score))
            }
        }

        var builtGroups: [(repId: String, faceBox: CGRect?, memberIds: [String])] = []

        if !occurrences.isEmpty {
            // Sharpest, largest faces first so initial cluster centroids are high-quality faces
            occurrences.sort { $0.rankScore > $1.rankScore }

            var clusters: [MutableCluster] = []
            let protoLimit = threshold * 1.15

            // Pass 1: Running-centroid clustering
            for occ in occurrences {
                var bestIdx: Int?
                var bestDist: Float = threshold

                for cIdx in clusters.indices {
                    let dCentroid = FaceRecognitionService.l2Distance(occ.desc.embedding, clusters[cIdx].centroid)
                    if dCentroid < bestDist {
                        let dProto = FaceRecognitionService.l2Distance(occ.desc.embedding, clusters[cIdx].protoEmbedding)
                        if dProto <= protoLimit {
                            bestDist = dCentroid
                            bestIdx = cIdx
                        }
                    }
                }

                if let matched = bestIdx {
                    if clusters[matched].photoIdSet.insert(occ.photoId).inserted {
                        clusters[matched].photoIds.append(occ.photoId)
                    }
                    if clusters[matched].embeddings.count < 40 {
                        clusters[matched].embeddings.append(occ.desc.embedding)
                        if clusters[matched].embeddings.count <= 16 || clusters[matched].embeddings.count % 4 == 0 {
                            clusters[matched].centroid = FaceRecognitionService.normalizedMean(clusters[matched].embeddings)
                        }
                    }
                } else {
                    clusters.append(MutableCluster(
                        repPhotoId: occ.photoId,
                        repFaceBox: occ.desc.boxTopLeft,
                        protoEmbedding: occ.desc.embedding,
                        centroid: occ.desc.embedding,
                        embeddings: [occ.desc.embedding],
                        photoIds: [occ.photoId],
                        photoIdSet: [occ.photoId]
                    ))
                }
            }

            // Pass 2: Merge nearby centroids (captures same person across different angles/lighting)
            clusters.sort { $0.photoIds.count > $1.photoIds.count }
            let mergeThreshold = threshold * 0.94
            var merged: [MutableCluster] = []
            for cl in clusters {
                var bestTarget: Int?
                var bestDist: Float = mergeThreshold
                for mIdx in merged.indices {
                    let d = FaceRecognitionService.l2Distance(cl.centroid, merged[mIdx].centroid)
                    if d < bestDist {
                        bestDist = d
                        bestTarget = mIdx
                    }
                }
                if let targetIdx = bestTarget {
                    for pid in cl.photoIds where merged[targetIdx].photoIdSet.insert(pid).inserted {
                        merged[targetIdx].photoIds.append(pid)
                    }
                    if merged[targetIdx].embeddings.count < 40 {
                        merged[targetIdx].embeddings.append(contentsOf: cl.embeddings.prefix(10))
                        merged[targetIdx].centroid = FaceRecognitionService.normalizedMean(merged[targetIdx].embeddings)
                    }
                } else {
                    merged.append(cl)
                }
            }

            for cl in merged {
                builtGroups.append((repId: cl.repPhotoId, faceBox: cl.repFaceBox, memberIds: cl.photoIds))
            }
        } else {
            // Fallback to legacy cached clusters until user runs FaceNet indexing
            for rawGroup in cachedPersonClusterIds {
                let liveIds = rawGroup.filter { indexById[$0] != nil }
                guard let rep = liveIds.first else { continue }
                builtGroups.append((repId: rep, faceBox: nil, memberIds: liveIds))
            }
        }

        // Pass 3: Apply user manual merges ("Unir personas")
        var byResolvedRoot: [String: (repId: String, faceBox: CGRect?, memberIds: [String], memberSet: Set<String>)] = [:]
        var rootOrder: [String] = []

        for group in builtGroups {
            let root = resolveMergeTarget(group.repId)
            if var existing = byResolvedRoot[root] {
                for pid in group.memberIds where existing.memberSet.insert(pid).inserted {
                    existing.memberIds.append(pid)
                }
                if existing.faceBox == nil { existing.faceBox = group.faceBox }
                byResolvedRoot[root] = existing
            } else {
                var set = Set<String>()
                var dedup: [String] = []
                for pid in group.memberIds where set.insert(pid).inserted {
                    dedup.append(pid)
                }
                let effectiveRep = indexById[root] != nil ? root : group.repId
                byResolvedRoot[root] = (repId: effectiveRep, faceBox: group.faceBox, memberIds: dedup, memberSet: set)
                rootOrder.append(root)
            }
        }

        let finalGroups = rootOrder
            .compactMap { byResolvedRoot[$0] }
            .sorted { $0.memberIds.count > $1.memberIds.count }

        var built: [PersonCluster] = []
        built.reserveCapacity(finalGroups.count)
        for (idx, group) in finalGroups.enumerated() {
            let totalB = group.memberIds.reduce(Int64(0)) { acc, id in
                guard let pos = indexById[id] else { return acc }
                return acc + updated[pos].sizeBytes
            }
            let customName = customPersonNames[group.repId]
            let label = customName ?? "Persona \(idx + 1)"
            built.append(PersonCluster(
                id: "person_\(group.repId)",
                representativeItemId: group.repId,
                representativeFaceBox: group.faceBox,
                displayName: label,
                itemIds: group.memberIds,
                totalBytes: totalB
            ))
        }
        return built
    }

    private static func socialAlbumAppearance(for title: String) -> (String, Color) {
        let l = title.lowercased()
        if l.contains("whatsapp") { return ("message.fill", .green) }
        if l.contains("instagram") { return ("camera.fill", .pink) }
        if l.contains("tiktok") { return ("music.note", Color(red: 0.12, green: 0.12, blue: 0.15)) }
        if l.contains("facebook") || l.contains("messenger") { return ("person.2.fill", .blue) }
        if l.contains("telegram") { return ("paperplane.fill", .cyan) }
        if l.contains("snapchat") { return ("bolt.fill", .yellow) }
        if l.contains("capcut") { return ("scissors", .indigo) }
        return ("folder.fill", .teal)
    }

    // MARK: - Safe Trash Queue & Native PhotoKit Deletion

    func toggleTrash(_ id: String, reason: String) {
        if trashQueue.contains(id) {
            trashQueue.remove(id)
            trashOrder.removeAll { $0 == id }
            trashReasons.removeValue(forKey: id)
        } else {
            trashQueue.insert(id)
            trashOrder.removeAll { $0 == id }
            trashOrder.insert(id, at: 0)
            trashReasons[id] = reason
        }
    }

    func stageForTrash(_ ids: [String], reason: String) {
        for id in ids.reversed() {
            trashQueue.insert(id)
            trashOrder.removeAll { $0 == id }
            trashOrder.insert(id, at: 0)
            trashReasons[id] = reason
        }
    }

    func restoreFromTrash(_ ids: [String]) {
        let removeSet = Set(ids)
        for id in ids {
            trashQueue.remove(id)
            trashReasons.removeValue(forKey: id)
        }
        trashOrder.removeAll { removeSet.contains($0) }
    }

    func clearTrashQueue() {
        trashQueue.removeAll()
        trashOrder.removeAll()
        trashReasons.removeAll()
    }

    /// Invokes official iOS PhotoKit deletion dialog. Assets move to Apple Photos "Eliminados".
    func commitNativeDeletion() async -> Bool {
        let targetIds = Array(trashQueue)
        let assetsToDelete = targetIds.compactMap { itemsById[$0]?.asset }
        guard !assetsToDelete.isEmpty else { return false }

        let bytesToFree = trashQueueBytes
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
            }
            let deletedSet = Set(targetIds)
            deletedIds.formUnion(deletedSet)
            allItems.removeAll { deletedSet.contains($0.id) }
            for id in targetIds {
                featurePrints.removeValue(forKey: id)
                faceDescriptors.removeValue(forKey: id)
            }
            faceIndexedCount = faceDescriptors.count
            cachedSimilarGroupIds = cachedSimilarGroupIds.map { group in
                group.filter { !deletedSet.contains($0) }
            }.filter { $0.count >= 2 }
            cachedPersonClusterIds = cachedPersonClusterIds.map { group in
                group.filter { !deletedSet.contains($0) }
            }.filter { !$0.isEmpty }

            clearTrashQueue()
            lastFreedBytes += bytesToFree
            recomputeGroups()
            saveCacheCheckpoint()
            return true
        } catch {
            errorMessage = "No se completó la eliminación: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Non-Isolated Worker Helpers

    nonisolated private static func computeSHA256(for asset: PHAsset) async -> String? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = resources.first(where: {
            $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
        }) ?? resources.first else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            var hasher = SHA256()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false

            let lock = NSLock()
            var resumed = false

            PHAssetResourceManager.default().requestData(
                for: primary,
                options: options,
                dataReceivedHandler: { chunk in
                    hasher.update(data: chunk)
                },
                completionHandler: { error in
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    if error != nil {
                        continuation.resume(returning: nil)
                    } else {
                        let digest = hasher.finalize()
                        let hex = digest.map { String(format: "%02x", $0) }.joined()
                        continuation.resume(returning: hex)
                    }
                }
            )
        }
    }

    nonisolated private static func extractFileSize(from resources: [PHAssetResource]) -> Int64 {
        let sizeSel = NSSelectorFromString("fileSize")
        let preferredOrder: [PHAssetResourceType] = [
            .fullSizeVideo, .fullSizePhoto, .video, .photo
        ]
        for resType in preferredOrder {
            if let res = resources.first(where: { $0.type == resType }),
               res.responds(to: sizeSel),
               let num = res.value(forKey: "fileSize") as? NSNumber,
               num.int64Value > 0 {
                return num.int64Value
            }
        }
        var largest: Int64 = 0
        for res in resources where res.responds(to: sizeSel) {
            if let num = res.value(forKey: "fileSize") as? NSNumber, num.int64Value > largest {
                largest = num.int64Value
            }
        }
        return largest
    }

    nonisolated private static func extractIsCloudOnly(from resources: [PHAssetResource]) -> Bool {
        let localSel = NSSelectorFromString("locallyAvailable")
        let primary = resources.first(where: {
            $0.type == .fullSizeVideo || $0.type == .fullSizePhoto || $0.type == .video || $0.type == .photo
        }) ?? resources.first
        guard let p = primary, p.responds(to: localSel) else { return false }
        if let available = p.value(forKey: "locallyAvailable") as? Bool {
            return !available
        }
        if let num = p.value(forKey: "locallyAvailable") as? NSNumber {
            return !num.boolValue
        }
        return false
    }

    nonisolated private static func requestAnalysisCGImage(for asset: PHAsset, allowNetwork: Bool = false) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = allowNetwork
            options.isSynchronous = false

            let lock = NSLock()
            var resumed = false

            func finish(_ cgImage: CGImage?) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                lock.unlock()
                continuation.resume(returning: cgImage)
            }

            let requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 256, height: 256),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                finish(image?.cgImage)
            }

            if allowNetwork {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0) {
                    lock.lock()
                    let alreadyResumed = resumed
                    lock.unlock()
                    if !alreadyResumed {
                        if requestID != PHInvalidImageRequestID {
                            PHImageManager.default().cancelImageRequest(requestID)
                        }
                        finish(nil)
                    }
                }
            }
        }
    }

    /// Requests a crisp upright 640×640 CGImage for accurate FaceNet landmark alignment & 128-D embeddings.
    nonisolated private static func requestFaceAnalysisCGImage(for asset: PHAsset, allowNetwork: Bool = false) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = allowNetwork
            options.isSynchronous = false

            let lock = NSLock()
            var resumed = false

            func finish(_ cgImage: CGImage?) {
                lock.lock()
                guard !resumed else {
                    lock.unlock()
                    return
                }
                resumed = true
                lock.unlock()
                continuation.resume(returning: cgImage)
            }

            let requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 640, height: 640),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                finish(image.flatMap { Self.uprightCGImage(from: $0) })
            }

            if allowNetwork {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0) {
                    lock.lock()
                    let alreadyResumed = resumed
                    lock.unlock()
                    if !alreadyResumed {
                        if requestID != PHInvalidImageRequestID {
                            PHImageManager.default().cancelImageRequest(requestID)
                        }
                        finish(nil)
                    }
                }
            }
        }
    }

    nonisolated private static func uprightCGImage(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up {
            return image.cgImage
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return normalized.cgImage
    }

    nonisolated private static func analyzeSingleImage(cgImage: CGImage, isScreenshot: Bool) -> ImageAnalysisOutput {
        let quality = ImageQualityMetrics.evaluate(cgImage: cgImage)

        let fpRequest = VNGenerateImageFeaturePrintRequest()
        fpRequest.revision = VNGenerateImageFeaturePrintRequestRevision1
        let faceRequest = VNDetectFaceRectanglesRequest()
        let classifyRequest = VNClassifyImageRequest()
        let barcodeRequest = VNDetectBarcodesRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([fpRequest, faceRequest, classifyRequest, barcodeRequest])

        let fp = fpRequest.results?.first as? VNFeaturePrintObservation
        let faceObservations = (faceRequest.results as? [VNFaceObservation]) ?? []
        let faces = faceObservations.count
        let hasBarcode = !((barcodeRequest.results as? [VNBarcodeObservation]) ?? []).isEmpty

        if isScreenshot {
            return ImageAnalysisOutput(
                quality: quality,
                featurePrint: fp,
                category: .screenshots,
                faceCount: faces
            )
        }

        if faces > 0 {
            return ImageAnalysisOutput(
                quality: quality,
                featurePrint: fp,
                category: .people,
                faceCount: faces
            )
        }

        let observations = (classifyRequest.results as? [VNClassificationObservation])?
            .filter { $0.confidence >= 0.25 }
            .prefix(12) ?? []
        let labels = observations.map { $0.identifier.lowercased() }

        let category = mapVisionLabelsToCategory(labels: labels, hasBarcode: hasBarcode, cgImage: cgImage)
        return ImageAnalysisOutput(
            quality: quality,
            featurePrint: fp,
            category: category,
            faceCount: faces
        )
    }

    nonisolated private static func mapVisionLabelsToCategory(
        labels: [String],
        hasBarcode: Bool,
        cgImage: CGImage
    ) -> ImageCategory {
        let docHints = [
            "document", "receipt", "paper", "printed_page", "handwriting", "text",
            "diagram", "envelope", "card", "menu", "invoice", "whiteboard",
            "book_page", "newspaper", "magazine", "letter", "sign", "bill", "ticket"
        ]
        let productHints = [
            "product", "package", "packaging", "box", "carton", "bottle", "cosmetics",
            "perfume", "electronics", "gadget", "laptop", "computer", "phone", "tablet",
            "headphones", "watch", "shoe", "sneaker", "footwear", "clothing", "apparel",
            "shirt", "jacket", "bag", "handbag", "backpack", "toy", "appliance",
            "furniture", "tool", "merchandise", "retail", "shopping", "container",
            "jar", "can", "sunglasses", "jewelry", "camera", "speaker", "keyboard",
            "mouse", "controller", "hardware", "accessories", "luggage", "shelf"
        ]
        let petHints = ["dog", "cat", "pet", "animal", "puppy", "kitten", "bird", "horse", "rabbit", "mammal", "wildlife", "canine", "feline"]
        let foodHints = ["food", "meal", "dish", "drink", "beverage", "coffee", "dessert", "fruit", "restaurant", "pizza", "burger", "cake", "cocktail", "wine", "beer", "breakfast", "bread", "meat", "seafood", "salad", "pasta", "taco", "sushi"]
        let sportHints = ["sport", "ball", "tennis", "soccer", "football", "basketball", "golf", "gym", "fitness", "stadium", "court", "vehicle", "car", "automobile", "motorcycle", "bicycle", "airplane", "boat", "train", "truck", "racing"]
        let natureHints = ["landscape", "nature", "beach", "ocean", "sea", "mountain", "forest", "sky", "sunset", "sunrise", "outdoor", "architecture", "cityscape", "building", "park", "garden", "lake", "river", "desert", "flower", "tree", "cloud", "water"]
        let peopleHints = ["people", "person", "portrait", "crowd", "child", "baby", "adult", "human", "selfie", "wedding"]

        func matches(_ hints: [String]) -> Bool {
            labels.contains { lbl in hints.contains { lbl.contains($0) } }
        }

        // 1. Check Tickets & Receipts first (also check when barcode is present since receipts have barcodes!)
        if matches(docHints) || hasBarcode {
            if looksLikeReceiptOrDocument(cgImage: cgImage) {
                return .receipts
            }
            if labels.contains(where: { $0.contains("document") || $0.contains("receipt") || $0.contains("printed_page") || $0.contains("handwriting") || $0.contains("invoice") }) {
                return .receipts
            }
        }

        // 2. Check Products (barcodes on packaging or retail product Vision labels)
        if hasBarcode || matches(productHints) {
            return .products
        }

        if matches(petHints) { return .pets }
        if matches(foodHints) { return .food }
        if matches(sportHints) { return .sports }
        if matches(natureHints) { return .nature }
        if matches(peopleHints) { return .people }
        return .other
    }

    nonisolated private static func looksLikeReceiptOrDocument(cgImage: CGImage) -> Bool {
        let ocr = VNRecognizeTextRequest()
        ocr.recognitionLevel = .fast
        ocr.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([ocr])

        guard let results = ocr.results, !results.isEmpty else { return false }
        if results.count >= 5 { return true }

        let receiptKeywords = [
            "total", "subtotal", "iva", "rfc", "cfdi", "factura", "recibo", "ticket",
            "importe", "pago", "banco", "transferencia", "folio", "cuenta", "sucursal",
            "mxn", "usd", "$", "cambio", "efectivo", "tarjeta", "comprobante",
            "autorizacion", "cajero", "oxxo", "walmart", "costco", "soriana", "heb"
        ]
        let combined = results
            .compactMap { $0.topCandidates(1).first?.string.lowercased() }
            .joined(separator: " ")

        return receiptKeywords.contains { combined.contains($0) }
    }
}
