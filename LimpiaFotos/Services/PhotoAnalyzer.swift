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

    // Cached feature prints so threshold slider adjustments are instantaneous without rescanning disk
    private var featurePrints: [String: VNFeaturePrintObservation] = [:]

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

    func startScan() async {
        guard !isScanning else { return }
        isScanning = true
        progress = 0.02
        errorMessage = nil
        statusMessage = "Leyendo catálogo de Fotos..."
        featurePrints.removeAll()

        let currentSettings = settings

        // Phase 1: Fetch PHAssets & real file sizes off main actor
        let fetchedItems: [MediaItem] = await Task.detached(priority: .userInitiated) {
            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: fetchOptions)

            var items: [MediaItem] = []
            items.reserveCapacity(result.count)

            result.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                let resources = PHAssetResource.assetResources(for: asset)
                let primary = resources.first(where: {
                    $0.type == .photo || $0.type == .video || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo
                }) ?? resources.first

                let size = (primary?.value(forKey: "fileSize") as? Int64) ?? 0
                let fname = primary?.originalFilename ?? (asset.mediaType == .video ? "Video.MOV" : "Foto.HEIC")
                let isShot = asset.mediaSubtypes.contains(.photoScreenshot)

                items.append(MediaItem(
                    id: asset.localIdentifier,
                    asset: asset,
                    filename: fname,
                    isVideo: asset.mediaType == .video,
                    sizeBytes: size,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    duration: asset.duration,
                    creationDate: asset.creationDate,
                    isScreenshot: isShot
                ))
            }
            return items
        }.value

        var workingItems = fetchedItems
        progress = 0.15

        // Phase 2: Exact duplicate detection (group by exact fileSize > 0, then stream SHA-256)
        statusMessage = "Buscando duplicados exactos..."
        let sizeBuckets = Dictionary(grouping: workingItems.indices.filter { workingItems[$0].sizeBytes > 0 }) {
            workingItems[$0].sizeBytes
        }
        let dupCandidateIndices = sizeBuckets.values.filter { $0.count >= 2 }.flatMap { $0 }

        if !dupCandidateIndices.isEmpty {
            let totalDupCands = dupCandidateIndices.count
            for (step, idx) in dupCandidateIndices.enumerated() {
                let asset = workingItems[idx].asset
                if let digest = await Self.computeSHA256(for: asset) {
                    workingItems[idx].sha256 = digest
                }
                if step % 5 == 0 || step == totalDupCands - 1 {
                    progress = 0.15 + 0.25 * (Double(step + 1) / Double(totalDupCands))
                }
            }
        }
        progress = 0.40

        // Phase 3: Analyze images (Apple Vision feature print + sharpness + brightness)
        let imageIndices = workingItems.indices.filter { !workingItems[$0].isVideo }
        let totalImages = max(1, imageIndices.count)
        var prints: [String: VNFeaturePrintObservation] = [:]
        prints.reserveCapacity(imageIndices.count)

        statusMessage = "Analizando nitidez, luz y similitud con Apple Vision..."
        for (step, idx) in imageIndices.enumerated() {
            let item = workingItems[idx]
            if let cgImage = await Self.requestAnalysisCGImage(for: item.asset) {
                let metrics = await Task.detached(priority: .userInitiated) { () -> (QualityMetrics, VNFeaturePrintObservation?) in
                    let q = ImageQualityMetrics.evaluate(cgImage: cgImage)
                    let fp = Self.computeFeaturePrint(cgImage: cgImage)
                    return (q, fp)
                }.value

                workingItems[idx].sharpness = metrics.0.sharpness
                workingItems[idx].brightness = metrics.0.brightness
                workingItems[idx].darkRatio = metrics.0.darkRatio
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
            if step % 8 == 0 || step == imageIndices.count - 1 {
                progress = 0.40 + 0.50 * (Double(step + 1) / Double(totalImages))
                statusMessage = "Analizando fotos (\(step + 1)/\(imageIndices.count))..."
            }
        }

        featurePrints = prints
        allItems = workingItems
        progress = 0.92
        statusMessage = "Agrupando resultados..."

        // Remove stale IDs from trashQueue if assets no longer exist
        let existingIds = Set(workingItems.map(\.id))
        trashQueue = trashQueue.intersection(existingIds)

        recomputeGroups(using: currentSettings)

        progress = 1.0
        hasCompletedScan = true
        isScanning = false
        statusMessage = "Análisis completado (\(workingItems.count) archivos)"
    }

    /// Recomputes duplicates, Vision similarity clusters, and quality flags immediately when user adjusts sliders.
    func recomputeGroups(using customSettings: AnalysisSettings? = nil) {
        let cfg = customSettings ?? settings
        var updated = allItems

        // 1. Flag blurry, dark, screenshots, heavy videos
        let minHeavyBytes = Int64(cfg.heavyVideoMinMB * 1_048_576.0)
        for i in updated.indices {
            updated[i].flags = []
            if updated[i].isVideo {
                if updated[i].sizeBytes >= minHeavyBytes {
                    updated[i].flags.insert(.heavyVideo)
                }
            } else {
                updated[i].isBlurry = !updated[i].isScreenshot && updated[i].sharpness > 0 && updated[i].sharpness < cfg.blurThreshold
                updated[i].isDark = updated[i].brightness < cfg.darkThreshold || updated[i].darkRatio > 0.80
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
            // Keep oldest creation date as original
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

        // Compare all pairs for <= 1200 photos; use chronological window ±150 for massive libraries
        let windowLimit = n <= 1200 ? n : 150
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

        // Publish updated collections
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
            // Remove deleted items from local state
            let deletedSet = Set(targetIds)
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
                targetSize: CGSize(width: 320, height: 320),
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
