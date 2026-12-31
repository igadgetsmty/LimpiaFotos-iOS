import CryptoKit
import Foundation
import Photos
import UIKit
import Vision

@MainActor
final class PhotoAnalyzer: ObservableObject {
    @Published var authorizationStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var isScanning: Bool = false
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

    /// Safe staging queue before asking iOS to delete assets
    @Published var trashQueue: Set<String> = []
    @Published var trashReasons: [String: String] = [:]
    @Published var settings = AnalysisSettings()
    @Published var hasCompletedScan: Bool = false
    @Published var lastFreedBytes: Int64 = 0

    private var featurePrints: [String: VNFeaturePrintObservation] = [:]
    private var deletedIds = Set<String>()
    private var scanCancelled: Bool = false

    var cloudOnlyCount: Int {
        allItems.filter { $0.isCloudOnly }.count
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
            await startScan()
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func stopScan() {
        scanCancelled = true
        statusMessage = "Análisis pausado (\(allItems.count) archivos)"
    }

    func startScan() async {
        guard !isScanning else { return }
        isScanning = true
        scanCancelled = false
        deletedIds.removeAll()
        progress = 0.01
        errorMessage = nil
        statusMessage = "Abriendo fototeca..."
        featurePrints.removeAll()
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            isScanning = false
        }

        let currentSettings = settings

        // Phase 1A: Instant PHAsset fetch (fast metadata only, ~0.2s even for 50,000 items)
        let fetchedAssets: [PHAsset] = await Task.detached(priority: .userInitiated) {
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
            return list
        }.value

        let totalAssets = fetchedAssets.count
        if totalAssets == 0 {
            allItems = []
            recomputeGroups(using: currentSettings)
            progress = 1.0
            hasCompletedScan = true
            statusMessage = "No se encontraron fotos ni videos"
            return
        }

        // Phase 1B: Read real file sizes in batches with LIVE progress (2% -> 25%)
        statusMessage = "Leyendo tamaños (0/\(totalAssets))..."
        var workingItems: [MediaItem] = []
        workingItems.reserveCapacity(totalAssets)

        let batchSize = 200
        var offset = 0
        while offset < totalAssets {
            if scanCancelled { break }
            let end = min(offset + batchSize, totalAssets)
            let slice = Array(fetchedAssets[offset..<end])

            let batchItems: [MediaItem] = await Task.detached(priority: .userInitiated) {
                var out: [MediaItem] = []
                out.reserveCapacity(slice.count)
                let sizeSel = NSSelectorFromString("fileSize")
                let localSel = NSSelectorFromString("locallyAvailable")
                autoreleasepool {
                    for asset in slice {
                        let resources = PHAssetResource.assetResources(for: asset)
                        let primary = resources.first(where: {
                            $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
                        }) ?? resources.first

                        let size: Int64 = {
                            guard let p = primary, p.responds(to: sizeSel) else { return 0 }
                            return (p.value(forKey: "fileSize") as? Int64) ?? 0
                        }()
                        let isCloudOnly: Bool = {
                            guard let p = primary, p.responds(to: localSel) else { return false }
                            return !((p.value(forKey: "locallyAvailable") as? Bool) ?? true)
                        }()
                        let fname = primary?.originalFilename ?? (asset.mediaType == .video ? "Video.MOV" : "Foto.HEIC")
                        let isShot = asset.mediaSubtypes.contains(.photoScreenshot)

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
                            isScreenshot: isShot,
                            isCloudOnly: isCloudOnly
                        ))
                    }
                }
                return out
            }.value

            workingItems.append(contentsOf: batchItems)
            offset = end
            progress = 0.02 + 0.23 * (Double(offset) / Double(totalAssets))
            statusMessage = "Leyendo tamaños (\(offset)/\(totalAssets))..."
        }

        // Unlock full UI IMMEDIATELY so the user can already review Heavy Videos, Screenshots & Swipe
        // while exact duplicates & Apple Vision run progressively in the background!
        let existingIds = Set(workingItems.map(\.id))
        trashQueue = trashQueue.intersection(existingIds)
        publishWorkingItems(workingItems, settings: currentSettings)
        hasCompletedScan = true

        if scanCancelled {
            progress = 1.0
            return
        }

        // Phase 2: Exact duplicate detection (group by exact fileSize > 0, then stream SHA-256)
        statusMessage = "Buscando duplicados exactos..."
        let sizeBuckets = Dictionary(grouping: workingItems.indices.filter { workingItems[$0].sizeBytes > 0 && !workingItems[$0].isCloudOnly }) {
            workingItems[$0].sizeBytes
        }
        let dupCandidateIndices = sizeBuckets.values.filter { $0.count >= 2 }.flatMap { $0 }

        if !dupCandidateIndices.isEmpty {
            let totalDupCands = dupCandidateIndices.count
            for (step, idx) in dupCandidateIndices.enumerated() {
                if scanCancelled { break }
                if deletedIds.contains(workingItems[idx].id) { continue }
                let asset = workingItems[idx].asset
                if let digest = await Self.computeSHA256(for: asset) {
                    workingItems[idx].sha256 = digest
                }
                if step % 3 == 0 || step == totalDupCands - 1 {
                    progress = 0.25 + 0.20 * (Double(step + 1) / Double(totalDupCands))
                    statusMessage = "Duplicados (\(step + 1)/\(totalDupCands))..."
                }
            }
            publishWorkingItems(workingItems, settings: currentSettings)
        }
        progress = 0.45

        if scanCancelled {
            progress = 1.0
            return
        }

        // Phase 3: Progressive image analysis (Apple Vision feature print + sharpness + brightness)
        let imageIndices = workingItems.indices.filter { !workingItems[$0].isVideo }
        let totalImages = max(1, imageIndices.count)
        var prints: [String: VNFeaturePrintObservation] = [:]
        prints.reserveCapacity(imageIndices.count)

        statusMessage = "Analizando nitidez y ráfagas (0/\(imageIndices.count))..."
        for (step, idx) in imageIndices.enumerated() {
            if scanCancelled { break }
            let item = workingItems[idx]
            if deletedIds.contains(item.id) { continue }
            if let cgImage = await Self.requestAnalysisCGImage(for: item.asset) {
                let metrics = await Task.detached(priority: .utility) { () -> (QualityMetrics, VNFeaturePrintObservation?) in
                    autoreleasepool {
                        let q = ImageQualityMetrics.evaluate(cgImage: cgImage)
                        let fp = Self.computeFeaturePrint(cgImage: cgImage)
                        return (q, fp)
                    }
                }.value

                workingItems[idx].sharpness = metrics.0.sharpness
                workingItems[idx].brightness = metrics.0.brightness
                workingItems[idx].darkRatio = metrics.0.darkRatio
                workingItems[idx].hasQualityAnalyzed = true
                workingItems[idx].qualityScore = ImageQualityMetrics.qualityScore(
                    sharpness: metrics.0.sharpness,
                    width: item.pixelWidth,
                    height: item.pixelHeight,
                    brightness: metrics.0.brightness
                )
                if let fp = metrics.1 {
                    prints[item.id] = fp
                }
            }

            if step % 15 == 0 || step == imageIndices.count - 1 {
                progress = 0.45 + 0.50 * (Double(step + 1) / Double(totalImages))
                statusMessage = "Analizando fotos (\(step + 1)/\(imageIndices.count))..."
            }

            // Publish intermediate results every 250 photos so Similares & Borrosas fill live
            if step > 0 && step % 250 == 0 {
                featurePrints = prints.filter { !deletedIds.contains($0.key) }
                publishWorkingItems(workingItems, settings: currentSettings)
            }
        }

        featurePrints = prints.filter { !deletedIds.contains($0.key) }
        progress = 0.96
        statusMessage = "Agrupando resultados..."
        publishWorkingItems(workingItems, settings: currentSettings)

        progress = 1.0
        statusMessage = scanCancelled
            ? "Análisis detenido (\(allItems.count) archivos)"
            : "Análisis completado (\(allItems.count) archivos)"
    }

    private func publishWorkingItems(_ items: [MediaItem], settings: AnalysisSettings) {
        allItems = items.filter { !deletedIds.contains($0.id) }
        recomputeGroups(using: settings)
    }

    /// Recomputes duplicates, Vision similarity clusters, and quality flags immediately when user adjusts sliders.
    func recomputeGroups(using customSettings: AnalysisSettings? = nil) {
        let cfg = customSettings ?? settings
        var updated = allItems.filter { !deletedIds.contains($0.id) }

        // 1. Flag blurry, dark, screenshots, heavy videos
        let minHeavyBytes = Int64(cfg.heavyVideoMinMB * 1_048_576.0)
        for i in updated.indices {
            updated[i].flags = []
            if updated[i].isVideo {
                if updated[i].sizeBytes >= minHeavyBytes {
                    updated[i].flags.insert(.heavyVideo)
                }
            } else {
                updated[i].isBlurry = updated[i].hasQualityAnalyzed && !updated[i].isScreenshot && updated[i].sharpness < cfg.blurThreshold
                updated[i].isDark = updated[i].hasQualityAnalyzed && (updated[i].brightness < cfg.darkThreshold || updated[i].darkRatio > 0.80)
                if updated[i].isScreenshot { updated[i].flags.insert(.screenshot) }
                if updated[i].isBlurry { updated[i].flags.insert(.blurry) }
                if updated[i].isDark { updated[i].flags.insert(.dark) }
            }
        }

        // 2. Exact duplicate groups by SHA-256
        var shaMap: [String: [Int]] = [:]
        for i in updated.indices {
            if let sha = updated[i].sha256 {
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

        // 3. Visually similar / burst photo clusters via Vision feature prints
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

        // Compare all pairs for <= 800 photos; use chronological window ±120 for massive libraries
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

        var sGroups: [SimilarGroup] = []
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
            sGroups.append(SimilarGroup(
                id: "sim_\(root)",
                bestItemId: bestId,
                reclaimableBytes: reclaim,
                itemIds: ranked.map { updated[$0].id }
            ))
        }
        sGroups.sort { $0.reclaimableBytes > $1.reclaimableBytes }

        allItems = updated
        itemsById = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        duplicateGroups = dGroups
        similarGroups = sGroups
        heavyVideos = updated.filter { $0.isVideo }.sorted { $0.sizeBytes > $1.sizeBytes }
        blurryItems = updated.filter { $0.isBlurry }
        darkItems = updated.filter { $0.isDark }
        screenshotItems = updated.filter { $0.isScreenshot }
    }

    // MARK: - Safe Trash Queue & Native PhotoKit Deletion

    func toggleTrash(_ id: String, reason: String) {
        if trashQueue.contains(id) {
            trashQueue.remove(id)
            trashReasons.removeValue(forKey: id)
        } else {
            trashQueue.insert(id)
            trashReasons[id] = reason
        }
    }

    func stageForTrash(_ ids: [String], reason: String) {
        for id in ids {
            trashQueue.insert(id)
            trashReasons[id] = reason
        }
    }

    func restoreFromTrash(_ ids: [String]) {
        for id in ids {
            trashQueue.remove(id)
            trashReasons.removeValue(forKey: id)
        }
    }

    func clearTrashQueue() {
        trashQueue.removeAll()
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
            }
            clearTrashQueue()
            lastFreedBytes += bytesToFree
            recomputeGroups()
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

    nonisolated private static func requestAnalysisCGImage(for asset: PHAsset) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false

            let lock = NSLock()
            var resumed = false

            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 256, height: 256),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: image?.cgImage)
            }
        }
    }

    nonisolated private static func computeFeaturePrint(cgImage: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision1
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            return request.results?.first as? VNFeaturePrintObservation
        } catch {
            return nil
        }
    }
}
